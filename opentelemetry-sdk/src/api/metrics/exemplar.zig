// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

const std = @import("std");

const attribute_types = @import("../../attributes.zig");
const Attribute = attribute_types.Attribute;
const Attributes = attribute_types.Attributes;
const trace = @import("../trace.zig");
const context = @import("../context.zig");

/// Filter applied when capturing exemplars for a measurement.
pub const ExemplarFilter = enum {
    trace_based,
    always_on,
    always_off,

    pub fn fromString(s: []const u8) ?ExemplarFilter {
        if (std.ascii.eqlIgnoreCase(s, "trace_based")) return .trace_based;
        if (std.ascii.eqlIgnoreCase(s, "always_on")) return .always_on;
        if (std.ascii.eqlIgnoreCase(s, "always_off")) return .always_off;
        return null;
    }
};

/// An owned snapshot of a measurement. Raw candidates contain all attributes;
/// collected exemplars contain only attributes absent from their metric point.
pub const Exemplar = struct {
    value: union(enum) { int: i64, double: f64 },
    time_ns: u64,
    trace_id: ?[16]u8 = null,
    span_id: ?[8]u8 = null,
    filtered_attributes: []Attribute = &.{},

    pub fn capture(comptime T: type, allocator: std.mem.Allocator, io: std.Io, value: T, attributes: ?[]const Attribute, filter: ExemplarFilter) !?Exemplar {
        if (filter == .always_off) return null;
        var ids: ?struct { trace_id: [16]u8, span_id: [8]u8, sampled: bool } = null;
        if (trace.extractSpanContext(context.getCurrentContext())) |sc| {
            var state = sc.trace_state;
            defer state.deinit();
            if (sc.isValid()) ids = .{
                .trace_id = sc.trace_id.value,
                .span_id = sc.span_id.value,
                .sampled = sc.trace_flags.isSampled(),
            };
        }
        if (filter == .trace_based and (ids == null or !ids.?.sampled)) return null;
        const time_ns: u64 = @intCast(std.Io.Clock.real.now(io).nanoseconds);
        return .{
            .value = switch (@typeInfo(T)) {
                .int => .{ .int = @intCast(value) },
                .float => .{ .double = @floatCast(value) },
                else => @compileError("Exemplars require an integer or floating-point measurement"),
            },
            .time_ns = time_ns,
            .trace_id = if (ids) |id| id.trace_id else null,
            .span_id = if (ids) |id| id.span_id else null,
            .filtered_attributes = try copyAttributes(allocator, attributes orelse &.{}),
        };
    }

    pub fn deepCopy(self: Exemplar, allocator: std.mem.Allocator) !Exemplar {
        var copy = self;
        copy.filtered_attributes = try copyAttributes(allocator, self.filtered_attributes);
        return copy;
    }

    pub fn deinit(self: *Exemplar, allocator: std.mem.Allocator) void {
        for (self.filtered_attributes) |attr| freeAttribute(allocator, attr);
        allocator.free(self.filtered_attributes);
        self.filtered_attributes = &.{};
    }

    pub fn deinitList(allocator: std.mem.Allocator, samples: []Exemplar) void {
        for (samples) |*sample| sample.deinit(allocator);
        allocator.free(samples);
    }

    pub fn copyAttributes(allocator: std.mem.Allocator, attributes: []const Attribute) ![]Attribute {
        const copy = try allocator.alloc(Attribute, attributes.len);
        var initialized: usize = 0;
        errdefer {
            for (copy[0..initialized]) |attr| freeAttribute(allocator, attr);
            allocator.free(copy);
        }
        for (attributes, 0..) |attr, i| {
            copy[i] = try Attribute.dupe(allocator, attr);
            initialized += 1;
        }
        return copy;
    }

    /// Remove attributes already carried by the associated timeseries.
    pub fn retainFilteredAttributes(self: *Exemplar, allocator: std.mem.Allocator, point_attributes: ?[]const Attribute) !void {
        const retained = point_attributes orelse return;
        var count: usize = 0;
        for (self.filtered_attributes) |attr| {
            if (!containsKey(retained, attr.key)) count += 1;
        }
        const filtered = try allocator.alloc(Attribute, count);
        var index: usize = 0;
        for (self.filtered_attributes) |attr| {
            if (containsKey(retained, attr.key)) {
                freeAttribute(allocator, attr);
            } else {
                filtered[index] = attr;
                index += 1;
            }
        }
        allocator.free(self.filtered_attributes);
        self.filtered_attributes = filtered;
    }
};

fn freeAttribute(allocator: std.mem.Allocator, attr: Attribute) void {
    allocator.free(attr.key);
    if (attr.value == .string) allocator.free(attr.value.string);
}

fn containsKey(attributes: []const Attribute, key: []const u8) bool {
    for (attributes) |attr| if (std.mem.eql(u8, attr.key, key)) return true;
    return false;
}

/// Implementations own their sampled payloads and allocate collected slices with
/// the factory allocator. Methods must be safe for concurrent calls. A successful
/// collect transfers ownership and resets the collection; reset discards pending
/// samples without allocating, including after a failed collection.
pub const ExemplarReservoir = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        offer: *const fn (*anyopaque, *const Exemplar) anyerror!void,
        collect: *const fn (*anyopaque) anyerror![]Exemplar,
        reset: *const fn (*anyopaque) void,
        deinit: *const fn (*anyopaque) void,
    };

    pub fn offer(self: ExemplarReservoir, sample: *const Exemplar) !void {
        return self.vtable.offer(self.context, sample);
    }
    pub fn collect(self: ExemplarReservoir) ![]Exemplar {
        return self.vtable.collect(self.context);
    }
    pub fn reset(self: ExemplarReservoir) void {
        self.vtable.reset(self.context);
    }
    pub fn deinit(self: ExemplarReservoir) void {
        self.vtable.deinit(self.context);
    }
};

pub const ReservoirOptions = union(enum) {
    fixed_size: usize,
    aligned: []const f64,
};

pub const ReservoirFactory = *const fn (std.mem.Allocator, std.Io, ReservoirOptions) anyerror!ExemplarReservoir;

pub fn copyList(allocator: std.mem.Allocator, samples: []const Exemplar) ![]Exemplar {
    const copied = try allocator.alloc(Exemplar, samples.len);
    var initialized: usize = 0;
    errdefer {
        for (copied[0..initialized]) |*sample| sample.deinit(allocator);
        allocator.free(copied);
    }
    for (samples, 0..) |sample, i| {
        copied[i] = try sample.deepCopy(allocator);
        initialized += 1;
    }
    return copied;
}
