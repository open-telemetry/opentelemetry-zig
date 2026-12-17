const std = @import("std");

const Kind = @import("instrument.zig").Kind;
const MeasurementsData = @import("measurement.zig").MeasurementsData;
const ExemplarFilter = @import("../../sdk/metrics/exemplar.zig").ExemplarFilter;

const DataPoint = @import("measurement.zig").DataPoint;

const Attributes = @import("../../attributes.zig").Attributes;

/// An asynchronous instrument is a metric that reports measurements
/// when the metere is observed thourhg a callback.
pub const AsyncInstrument = @This();

/// Errors that can occur while observing measurements,
pub const MetricObserveError = error{
    /// The callback failed to observe the measurements.
    CallbackExecutionFailed,
    /// Both integer and floating-point values were observed for the same instrument.
    NonUniformMeasurementsDataType,
} || std.mem.Allocator.Error;

/// The context in which the measurements were observed.
/// This struct is used to pass additional data to the callback that observes the measurements.
pub const ObservedContext = struct {
    /// The context in which the measurements were observed.
    /// This can be used to pass additional data to the callback.
    context: ?*anyopaque = null,

    /// Returns a new ObservedContext with the given context.
    /// The context is expected to be a pointer to any type that the callback can use.
    pub fn from(inner: anytype) ObservedContext {
        return ObservedContext{ .context = @ptrCast(inner) };
    }

    pub fn into(self: ObservedContext, comptime T: type) ?*T {
        if (self.context) |c| {
            const o: *T = @ptrCast(@alignCast(c));
            return o;
        }
        return null;
    }
};

test ObservedContext {
    var reading: i64 = 42;
    try std.testing.expectEqual(&reading, ObservedContext.from(&reading).into(i64).?);
    try std.testing.expectEqual(null, (ObservedContext{}).into(i64));
}

/// Receives the values that a callback observes for an asynchronous instrument.
/// It is only valid for the duration of the callback it is passed to.
pub const Observer = struct {
    allocator: std.mem.Allocator,
    int: std.ArrayList(DataPoint(i64)) = .empty,
    double: std.ArrayList(DataPoint(f64)) = .empty,

    /// Records one measurement. `value` is an integer or a float, and all the
    /// values observed for an instrument must be of the same one of the two.
    /// `attributes` is a tuple of key/value pairs, as in `Counter.add`.
    /// Attribute keys and string values are copied.
    pub fn observe(self: *Observer, value: anytype, attributes: anytype) MetricObserveError!void {
        switch (@typeInfo(@TypeOf(value))) {
            .int, .comptime_int => {
                if (self.double.items.len > 0) return MetricObserveError.NonUniformMeasurementsDataType;
                try self.append(i64, &self.int, value, attributes);
            },
            .float, .comptime_float => {
                if (self.int.items.len > 0) return MetricObserveError.NonUniformMeasurementsDataType;
                try self.append(f64, &self.double, value, attributes);
            },
            else => @compileError("Observed values must be integers or floats, found " ++ @typeName(@TypeOf(value))),
        }
    }

    fn append(self: *Observer, comptime T: type, list: *std.ArrayList(DataPoint(T)), value: T, attributes: anytype) !void {
        var point = try DataPoint(T).new(self.allocator, value, attributes);
        errdefer point.deinit(self.allocator);
        try point.ownAttributes(self.allocator);
        try list.append(self.allocator, point);
    }

    fn len(self: Observer) usize {
        return self.int.items.len + self.double.items.len;
    }

    /// Captures exemplars for the points observed since `start`. A callback
    /// observes all its values at one logical instant.
    fn captureExemplars(self: *Observer, start: usize, io: std.Io, filter: ExemplarFilter) !void {
        var observed_at: ?u64 = null;
        inline for (.{ self.int.items, self.double.items }) |points| {
            for (points[@min(start, points.len)..]) |*point| {
                try point.captureExemplar(self.allocator, io, filter);
                if (point.exemplar_candidate) |*sample| {
                    if (observed_at == null) observed_at = sample.time_ns;
                    sample.time_ns = observed_at.?;
                }
            }
        }
    }

    /// Moves the observed points out. The caller owns the returned data.
    fn toOwnedData(self: *Observer) !MeasurementsData {
        if (self.double.items.len > 0) return .{ .double = try self.double.toOwnedSlice(self.allocator) };
        return .{ .int = try self.int.toOwnedSlice(self.allocator) };
    }

    fn deinit(self: *Observer) void {
        inline for (.{ &self.int, &self.double }) |list| {
            for (list.items) |*point| point.deinit(self.allocator);
            list.deinit(self.allocator);
        }
    }
};

/// Defines the callback that observes the measurements of an Asynchronous Instrument.
/// The "context" parameter is used to pass any additional data needed for the observation.
/// The callback reports each value by calling `observer.observe`.
pub const ObserveMeasures = *const fn (context: ObservedContext, observer: *Observer) MetricObserveError!void;

/// Returns an instance of an asynchronous instrument by Kind.
/// The type parameter determines the type of the counter: unsigned integers produce an instrument of Kind .ObservableCounter,
/// signed integers produce an instrument of Kind .ObservableUpDownCounter.
pub fn ObservableInstrument(K: Kind) type {
    switch (K) {
        .ObservableCounter, .ObservableGauge, .ObservableUpDownCounter => {
            return struct {
                const Self = @This();

                allocator: std.mem.Allocator,
                io: std.Io,
                lock: std.Io.Mutex = .init,
                /// List of functions that will produce data points when called.
                /// Functions are called by the Meter when it observes the instrument (e.g. when Metricreader collects metrics).
                callbacks: std.ArrayList(ObserveMeasures) = .empty,
                context: ObservedContext,
                exemplar_filter: ExemplarFilter = .trace_based,
                created_ns: u64 = 0,
                collection_start_ns: u64 = 0,

                pub fn init(allocator: std.mem.Allocator, io: std.Io, ctx: ?ObservedContext) Self {
                    const now_ns: u64 = @intCast(std.Io.Clock.real.now(io).nanoseconds);
                    return Self{
                        .allocator = allocator,
                        .io = io,
                        .callbacks = .empty,
                        .context = ctx orelse .{},
                        .created_ns = now_ns,
                        .collection_start_ns = now_ns,
                    };
                }

                pub fn deinit(self: *Self) void {
                    self.callbacks.deinit(self.allocator);
                }

                /// Attaches a callback to the instrument.
                /// If separate callbacks observe equal attributes, only the last observation
                /// is kept, using the order of registration.
                /// All callbacks of an instrument must observe the same type of value,
                /// integer or floating-point.
                pub fn registerCallback(self: *Self, callback: ObserveMeasures) !void {
                    self.lock.lockUncancelable(self.io);
                    defer self.lock.unlock(self.io);

                    try self.callbacks.append(self.allocator, callback);
                }

                /// Removes a previously registered callback from the instrument.
                /// If the callback was not found, this is a no-op and returns false.
                /// Returns true if the callback was found and successfully removed.
                pub fn unregisterCallback(self: *Self, callback: ObserveMeasures) bool {
                    self.lock.lockUncancelable(self.io);
                    defer self.lock.unlock(self.io);

                    for (self.callbacks.items, 0..) |cb, idx| {
                        if (cb == callback) {
                            _ = self.callbacks.orderedRemove(idx);
                            return true;
                        }
                    }
                    return false;
                }

                fn observe(self: *Self, allocator: std.mem.Allocator) MetricObserveError!?MeasurementsData {
                    self.lock.lockUncancelable(self.io);
                    defer self.lock.unlock(self.io);

                    // No callbacks registered, nothing to observe.
                    if (self.callbacks.items.len == 0) return null;

                    var observer: Observer = .{ .allocator = allocator };
                    defer observer.deinit();
                    for (self.callbacks.items) |callback| {
                        const start = observer.len();
                        try callback(self.context, &observer);
                        try observer.captureExemplars(start, self.io, self.exemplar_filter);
                    }

                    var uniqueData = try observer.toOwnedData();
                    errdefer uniqueData.deinit(allocator);
                    try uniqueData.dedupByAttributes(allocator);
                    // Observation and its collection cut share the same lock.
                    const collection_time: u64 = @intCast(std.Io.Clock.real.now(self.io).nanoseconds);
                    switch (uniqueData) {
                        inline else => |points| for (points) |*point| {
                            point.timestamps = .{ .start_time_ns = self.collection_start_ns, .time_ns = collection_time };
                        },
                    }
                    self.collection_start_ns = collection_time;
                    return uniqueData;
                }

                /// Observes the instrument and returns the measurements collected by the callbacks.
                /// Data points with the same attributes are de-duplicated keeping only the last one,
                /// by the order of callbacks registration.
                pub fn measurementsData(self: *Self, allocator: std.mem.Allocator) !MeasurementsData {
                    return try self.observe(allocator) orelse MeasurementsData{ .int = &.{} };
                }
            };
        },
        else => @compileError("Unsupported Kind for ObservableInstrument."),
    }
}

fn testCallback(_: ObservedContext, observer: *Observer) MetricObserveError!void {
    try observer.observe(42, .{});
}

test ObservableInstrument {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const instrument = try allocator.create(ObservableInstrument(.ObservableUpDownCounter));
    defer allocator.destroy(instrument);

    instrument.* = ObservableInstrument(.ObservableUpDownCounter).init(allocator, io, null);
    defer instrument.deinit();

    try instrument.registerCallback(testCallback);
    try std.testing.expect(instrument.callbacks.items[0] == testCallback);
}

test "observable instrument with multiple callbacks" {
    const anotherCallback: ObserveMeasures = testCallback;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const instrument = try allocator.create(ObservableInstrument(.ObservableGauge));
    defer allocator.destroy(instrument);

    instrument.* = ObservableInstrument(.ObservableGauge).init(allocator, io, null);
    defer instrument.deinit();

    try instrument.registerCallback(testCallback);
    try instrument.registerCallback(anotherCallback);

    try std.testing.expect(instrument.callbacks.items[0] == testCallback);
    try std.testing.expect(instrument.callbacks.items[1] == anotherCallback);
}

fn testCallbackWithAttrs(_: ObservedContext, observer: *Observer) MetricObserveError!void {
    try observer.observe(3.14, .{ "pi", true });
}

test "observable instrument collects data" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const instrument = try allocator.create(ObservableInstrument(.ObservableCounter));
    defer allocator.destroy(instrument);

    instrument.* = ObservableInstrument(.ObservableCounter).init(allocator, io, null);
    defer instrument.deinit();

    try instrument.registerCallback(testCallbackWithAttrs);
    try instrument.registerCallback(testCallbackWithAttrs);

    // We expect the data to be de-duplicated, so we should only have one data point.
    const data = try instrument.observe(allocator);
    defer {
        for (data.?.double) |*dp| dp.deinit(allocator);
        allocator.free(data.?.double);
    }
    // Only one data point should be returned, as both callbacks return the same data.
    try std.testing.expectEqual(1, data.?.double.len);
}

test "observable instrument fails to observe callbacks with different data types" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const instrument = try allocator.create(ObservableInstrument(.ObservableCounter));
    defer allocator.destroy(instrument);

    instrument.* = ObservableInstrument(.ObservableCounter).init(allocator, io, null);
    defer instrument.deinit();
    try instrument.registerCallback(testCallback);
    try instrument.registerCallback(testCallbackWithAttrs);

    const result = instrument.observe(allocator);
    try std.testing.expectError(MetricObserveError.NonUniformMeasurementsDataType, result);
}

// The specification says:
// "Callback functions SHOULD NOT make duplicate observations (more than one Measurement with the same attributes) across all registered callbacks."
// Hence, we need to ensure that the observable instrument does not fetch duplicate data from multiple callbacks.
test "observable instrument de-duplicate datapoints when fetching" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const instrument = try allocator.create(ObservableInstrument(.ObservableGauge));
    defer allocator.destroy(instrument);

    instrument.* = ObservableInstrument(.ObservableGauge).init(allocator, io, null);
    defer instrument.deinit();

    try instrument.registerCallback(testCallbackWithAttrs);
    try instrument.registerCallback(testCallbackWithAttrs);

    // We expect the data to be de-duplicated, so we should only have one data point.
    const data = try instrument.measurementsData(allocator);
    defer allocator.free(data.double);
    defer for (data.double) |*dp| dp.deinit(allocator);

    try std.testing.expectEqual(1, data.double.len);
}

test "observable instrument e2e measurements with context" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const request = struct {
        const Self = @This();

        user: []const u8,
        counter: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

        fn incr(self: *Self) void {
            _ = self.counter.fetchAdd(1, .acq_rel);
        }

        fn testCallbackWithRequest(ctx: ObservedContext, observer: *Observer) MetricObserveError!void {
            const r = ctx.into(Self) orelse return MetricObserveError.CallbackExecutionFailed;
            r.incr();
            try observer.observe(r.counter.load(.monotonic), .{ "user", r.user });
        }
    };

    const instrument = try allocator.create(ObservableInstrument(.ObservableUpDownCounter));
    defer allocator.destroy(instrument);

    var monitor = request{ .user = "test-user" };
    instrument.* = ObservableInstrument(.ObservableUpDownCounter).init(allocator, io, ObservedContext.from(&monitor));
    defer instrument.deinit();

    try instrument.registerCallback(request.testCallbackWithRequest);

    var data = try instrument.measurementsData(allocator);
    defer data.deinit(allocator);

    try std.testing.expectEqual(1, data.int.len);
}

test "observable instrument unregisterCallback" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const instrument = try allocator.create(ObservableInstrument(.ObservableCounter));
    defer allocator.destroy(instrument);

    instrument.* = ObservableInstrument(.ObservableCounter).init(allocator, io, null);
    defer instrument.deinit();

    // Unregistering when no callbacks exist returns false
    try std.testing.expect(!instrument.unregisterCallback(testCallback));

    // Register a callback
    try instrument.registerCallback(testCallback);
    try std.testing.expectEqual(@as(usize, 1), instrument.callbacks.items.len);

    // Unregister the callback
    try std.testing.expect(instrument.unregisterCallback(testCallback));
    try std.testing.expectEqual(@as(usize, 0), instrument.callbacks.items.len);

    // Unregistering again returns false
    try std.testing.expect(!instrument.unregisterCallback(testCallback));

    // Test with multiple callbacks: register 3 callbacks and remove the middle one
    const dummyCallback: ObserveMeasures = testCallbackWithAttrs;
    try instrument.registerCallback(testCallback);
    try instrument.registerCallback(dummyCallback);
    try instrument.registerCallback(testCallback);

    try std.testing.expectEqual(@as(usize, 3), instrument.callbacks.items.len);

    // Remove dummyCallback
    try std.testing.expect(instrument.unregisterCallback(dummyCallback));
    try std.testing.expectEqual(@as(usize, 2), instrument.callbacks.items.len);
    try std.testing.expect(instrument.callbacks.items[0] == testCallback);
    try std.testing.expect(instrument.callbacks.items[1] == testCallback);

    // Unregistering a non-present callback returns false and leaves list intact
    try std.testing.expect(!instrument.unregisterCallback(dummyCallback));
    try std.testing.expectEqual(@as(usize, 2), instrument.callbacks.items.len);
}

test "observable instrument unregisterCallback with failing allocator cleanup" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = failing.allocator();
    const io = std.testing.io;

    const instrument = try allocator.create(ObservableInstrument(.ObservableCounter));
    defer allocator.destroy(instrument);

    instrument.* = ObservableInstrument(.ObservableCounter).init(allocator, io, null);
    defer instrument.deinit();

    try instrument.registerCallback(testCallback);
    const dummyCallback: ObserveMeasures = testCallbackWithAttrs;
    try instrument.registerCallback(dummyCallback);

    // Disallow any further allocations
    failing.fail_index = failing.alloc_index;

    // Unregistering should not require allocation and should preserve capacity
    try std.testing.expect(instrument.unregisterCallback(testCallback));
    try std.testing.expectEqual(@as(usize, 1), instrument.callbacks.items.len);
    try std.testing.expect(instrument.callbacks.items[0] == dummyCallback);

    // Registering within remaining capacity should succeed without allocating
    try instrument.registerCallback(testCallback);
    try std.testing.expectEqual(@as(usize, 2), instrument.callbacks.items.len);

    // Unregister back to 1 callback
    try std.testing.expect(instrument.unregisterCallback(dummyCallback));
    try std.testing.expectEqual(@as(usize, 1), instrument.callbacks.items.len);
}

test "observable instrument unregisterCallback to empty with failing allocator" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = failing.allocator();
    const io = std.testing.io;

    const instrument = try allocator.create(ObservableInstrument(.ObservableCounter));
    defer allocator.destroy(instrument);

    instrument.* = ObservableInstrument(.ObservableCounter).init(allocator, io, null);
    defer instrument.deinit();

    try instrument.registerCallback(testCallback);
    try instrument.registerCallback(testCallbackWithAttrs);

    // Disallow any further allocations
    failing.fail_index = failing.alloc_index;

    // Unregister first callback
    try std.testing.expect(instrument.unregisterCallback(testCallback));
    // Unregister last callback without allocating
    try std.testing.expect(instrument.unregisterCallback(testCallbackWithAttrs));
    try std.testing.expectEqual(@as(usize, 0), instrument.callbacks.items.len);
}

test "exemplar/observable instruments capture a single callback instant" {
    inline for (.{ Kind.ObservableCounter, Kind.ObservableUpDownCounter, Kind.ObservableGauge }) |kind| {
        var instrument = ObservableInstrument(kind).init(std.testing.allocator, std.testing.io, null);
        defer instrument.deinit();
        instrument.exemplar_filter = .always_on;
        try instrument.registerCallback(exemplarCallback);
        var data = try instrument.measurementsData(std.testing.allocator);
        defer data.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 2), data.int.len);
        const first = data.int[0].exemplar_candidate.?;
        const second = data.int[1].exemplar_candidate.?;
        try std.testing.expectEqual(first.time_ns, second.time_ns);
        try std.testing.expectEqual(data.int[0].value, first.value.int);
        try std.testing.expectEqual(data.int[1].value, second.value.int);
    }
}

test "exemplar/observable duplicate callbacks and allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exemplarObservableAllocationFailure, .{});
}

fn exemplarObservableAllocationFailure(allocator: std.mem.Allocator) !void {
    var instrument = ObservableInstrument(.ObservableCounter).init(allocator, std.testing.io, null);
    defer instrument.deinit();
    instrument.exemplar_filter = .always_on;
    for (0..3) |_| try instrument.registerCallback(exemplarCallback);
    var data = try instrument.measurementsData(allocator);
    defer data.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), data.int.len);
    for (data.int) |point| try std.testing.expect(point.exemplar_candidate != null);
}

fn exemplarCallback(_: ObservedContext, observer: *Observer) MetricObserveError!void {
    try observer.observe(7, .{ "sensor", @as([]const u8, "one") });
    try observer.observe(9, .{ "sensor", @as([]const u8, "two") });
}

test "exemplar observable collection timestamps precede the next observation" {
    inline for (.{ Kind.ObservableCounter, Kind.ObservableUpDownCounter, Kind.ObservableGauge }) |kind| {
        var instrument = ObservableInstrument(kind).init(std.testing.allocator, std.testing.io, null);
        defer instrument.deinit();
        instrument.exemplar_filter = .always_on;
        try instrument.registerCallback(exemplarCallback);
        var first = try instrument.measurementsData(std.testing.allocator);
        defer first.deinit(std.testing.allocator);
        var second = try instrument.measurementsData(std.testing.allocator);
        defer second.deinit(std.testing.allocator);
        try std.testing.expect(first.int[0].timestamps != null);
        const end = first.int[0].timestamps.?.time_ns;
        for (first.int) |point| {
            try std.testing.expectEqual(end, point.timestamps.?.time_ns);
            try std.testing.expect(point.timestamps.?.start_time_ns != null);
            try std.testing.expect(point.timestamps.?.start_time_ns.? <= point.exemplar_candidate.?.time_ns);
            try std.testing.expect(point.exemplar_candidate.?.time_ns <= end);
        }
        for (second.int) |point| try std.testing.expect(end <= point.exemplar_candidate.?.time_ns);
    }
}

test "observer copies attribute strings that do not outlive the callback" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var instrument = ObservableInstrument(.ObservableGauge).init(allocator, io, null);
    defer instrument.deinit();

    try instrument.registerCallback(struct {
        fn observe(_: ObservedContext, observer: *Observer) MetricObserveError!void {
            var room = [_]u8{ 'h', 'a', 'l', 'l' };
            try observer.observe(1, .{ "room", @as([]const u8, &room) });
            @memcpy(&room, "gone");
        }
    }.observe);

    var data = try instrument.measurementsData(allocator);
    defer data.deinit(allocator);
    try std.testing.expectEqualStrings("hall", data.int[0].attributes.?[0].value.string);
}

test "observer rejects a mix of integer and floating-point values" {
    var observer: Observer = .{ .allocator = std.testing.allocator };
    defer observer.deinit();

    try observer.observe(1, .{});
    try std.testing.expectError(MetricObserveError.NonUniformMeasurementsDataType, observer.observe(1.5, .{}));
}

test "observable instrument whose callbacks observe nothing returns no data points" {
    const allocator = std.testing.allocator;
    var instrument = ObservableInstrument(.ObservableGauge).init(allocator, std.testing.io, null);
    defer instrument.deinit();

    try instrument.registerCallback(struct {
        fn observe(_: ObservedContext, _: *Observer) MetricObserveError!void {}
    }.observe);

    var data = try instrument.measurementsData(allocator);
    defer data.deinit(allocator);
    try std.testing.expect(data.isEmpty());
}

fn observeTwice(allocator: std.mem.Allocator) !void {
    var instrument = ObservableInstrument(.ObservableGauge).init(allocator, std.testing.io, null);
    defer instrument.deinit();
    try instrument.registerCallback(testCallbackWithAttrs);
    try instrument.registerCallback(testCallbackWithAttrs);

    var data = try instrument.measurementsData(allocator);
    data.deinit(allocator);
}

test "observable instrument does not leak when allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, observeTwice, .{});
}
