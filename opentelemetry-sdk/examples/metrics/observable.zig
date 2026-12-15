const std = @import("std");
const sdk = @import("opentelemetry-sdk");
const metrics_sdk = sdk.metrics;
const MeterProvider = metrics_sdk.MeterProvider;

var observed_temperature: f64 = 21.5;

// An observable instrument reads its value through a callback each time the metrics are collected.
// The callback type and its parameter and return types are all reachable from `sdk.metrics`.
fn observeTemperature(
    context: metrics_sdk.ObservedContext,
    allocator: std.mem.Allocator,
) metrics_sdk.MetricObserveError!metrics_sdk.MeasurementsData {
    const reading = context.into(f64) orelse return error.CallbackExecutionFailed;
    const points = try allocator.alloc(metrics_sdk.DataPoint(f64), 1);
    errdefer allocator.free(points);
    points[0] = try metrics_sdk.DataPoint(f64).new(allocator, reading.*, .{ "room", @as([]const u8, "kitchen") });
    return .{ .double = points };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const mp = try MeterProvider.init(allocator, io, null);
    defer mp.deinit();
    const meter: *metrics_sdk.Meter = try mp.getMeter(.{
        .name = "test.company.org/sample",
    });

    const buf = try allocator.alloc(u8, 4 << 20);
    defer allocator.free(buf);
    var fba = std.heap.FixedBufferAllocator.init(buf);

    const me = try metrics_sdk.MetricExporter.InMemory(fba.allocator(), io, null, null);
    defer me.in_memory.deinit();

    const mr = try metrics_sdk.MetricReader.init(fba.allocator(), io, me.exporter);
    defer mr.deinit();
    try mp.addReader(mr);

    const gauge = try meter.createObservableGauge(.{
        .name = "room_temperature",
        .description = "temperature read from a sensor",
        .unit = "Cel",
    }, metrics_sdk.ObservedContext.from(&observed_temperature), null);
    try gauge.registerCallback(observeTemperature);

    try mr.collect();

    const stored_metrics = try me.in_memory.fetch(fba.allocator());
    defer fba.allocator().free(stored_metrics);

    try std.testing.expectEqual(1, stored_metrics.len);
    try std.testing.expectEqual(1, stored_metrics[0].data.double.len);
    try std.testing.expectEqual(21.5, stored_metrics[0].data.double[0].value);
}
