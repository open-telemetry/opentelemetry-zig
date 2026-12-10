//! Conversion between the SDK `AttributeValue` and the OTLP protobuf `AnyValue`.
//!
//! The OpenTelemetry `AnyValue` is recursive (arrays of values, string-keyed
//! maps), so building and freeing a proto value recurses over the whole tree.
//! The same code serves the three signal exporters, which differ only in who
//! owns the scalar payloads:
//!
//! - Metrics owns its copies: it builds with `own_scalars = true` (strings and
//!   bytes are duplicated) and frees through the generated protobuf `deinit`,
//!   which recursively releases nested lists and the duplicated scalars.
//! - Traces and logs borrow scalars from the source attribute: they build with
//!   `own_scalars = false` and free only the `ArrayList`s allocated for the
//!   composite values, with `deinitKeyValue` / `deinitKeyValueList`.
const std = @import("std");

const attribute = @import("../attributes.zig");
const AttributeValue = attribute.AttributeValue;
const pbcommon = @import("opentelemetry-proto").common_v1;

/// Builds a proto `KeyValue`. The key is duplicated only when `own_scalars` is
/// true; otherwise it is borrowed from `key`.
pub fn keyValue(
    allocator: std.mem.Allocator,
    key: []const u8,
    value: AttributeValue,
    comptime own_scalars: bool,
) std.mem.Allocator.Error!pbcommon.KeyValue {
    const owned_key = if (own_scalars) try allocator.dupe(u8, key) else key;
    errdefer if (own_scalars) allocator.free(owned_key);
    return .{ .key = owned_key, .value = try anyValue(allocator, value, own_scalars) };
}

/// Builds a proto `AnyValue` from an `AttributeValue`, recursing into arrays and
/// maps. Composite values always allocate `ArrayList`s with `allocator`; scalar
/// string/bytes payloads are duplicated only when `own_scalars` is true.
pub fn anyValue(
    allocator: std.mem.Allocator,
    value: AttributeValue,
    comptime own_scalars: bool,
) std.mem.Allocator.Error!pbcommon.AnyValue {
    const inner: ?pbcommon.AnyValue.value_union = switch (value) {
        .empty => null,
        .bool => |b| .{ .bool_value = b },
        .int => |i| .{ .int_value = i },
        .double => |d| .{ .double_value = d },
        .string => |s| .{ .string_value = if (own_scalars) try allocator.dupe(u8, s) else s },
        .bytes => |b| .{ .bytes_value = if (own_scalars) try allocator.dupe(u8, b) else b },
        .array => |arr| .{ .array_value = try arrayValue(allocator, arr, own_scalars) },
        .primitive_array => |pa| .{ .array_value = try primitiveArrayValue(allocator, pa, own_scalars) },
        .map => |m| .{ .kvlist_value = try kvlistValue(allocator, m, own_scalars) },
    };
    return .{ .value = inner };
}

fn arrayValue(
    allocator: std.mem.Allocator,
    arr: []const AttributeValue,
    comptime own_scalars: bool,
) std.mem.Allocator.Error!pbcommon.ArrayValue {
    var values: std.ArrayList(pbcommon.AnyValue) = .empty;
    errdefer deinitAnyValueList(allocator, &values, own_scalars);
    try values.ensureTotalCapacityPrecise(allocator, arr.len);
    for (arr) |elem| {
        values.appendAssumeCapacity(try anyValue(allocator, elem, own_scalars));
    }
    return .{ .values = values };
}

fn primitiveArrayValue(
    allocator: std.mem.Allocator,
    pa: attribute.PrimitiveArray,
    comptime own_scalars: bool,
) std.mem.Allocator.Error!pbcommon.ArrayValue {
    var values: std.ArrayList(pbcommon.AnyValue) = .empty;
    errdefer deinitAnyValueList(allocator, &values, own_scalars);
    switch (pa) {
        .bool => |s| {
            try values.ensureTotalCapacityPrecise(allocator, s.len);
            for (s) |x| values.appendAssumeCapacity(.{ .value = .{ .bool_value = x } });
        },
        .int => |s| {
            try values.ensureTotalCapacityPrecise(allocator, s.len);
            for (s) |x| values.appendAssumeCapacity(.{ .value = .{ .int_value = x } });
        },
        .double => |s| {
            try values.ensureTotalCapacityPrecise(allocator, s.len);
            for (s) |x| values.appendAssumeCapacity(.{ .value = .{ .double_value = x } });
        },
        .string => |s| {
            try values.ensureTotalCapacityPrecise(allocator, s.len);
            for (s) |x| values.appendAssumeCapacity(.{
                .value = .{ .string_value = if (own_scalars) try allocator.dupe(u8, x) else x },
            });
        },
    }
    return .{ .values = values };
}

fn kvlistValue(
    allocator: std.mem.Allocator,
    m: AttributeValue.Map,
    comptime own_scalars: bool,
) std.mem.Allocator.Error!pbcommon.KeyValueList {
    var values: std.ArrayList(pbcommon.KeyValue) = .empty;
    errdefer deinitKeyValueList(allocator, &values, own_scalars);
    try values.ensureTotalCapacityPrecise(allocator, m.count());
    var it = m.iterator();
    while (it.next()) |entry| {
        values.appendAssumeCapacity(try keyValue(allocator, entry.key_ptr.*, entry.value_ptr.*, own_scalars));
    }
    return .{ .values = values };
}

/// Frees an `AnyValue` built by `anyValue` with the same `own_scalars`. Scalar
/// payloads are freed only when they were owned; composite `ArrayList`s are
/// always freed, recursively.
pub fn deinitAnyValue(
    allocator: std.mem.Allocator,
    value: *pbcommon.AnyValue,
    comptime own_scalars: bool,
) void {
    const inner = &(value.value orelse return);
    switch (inner.*) {
        .string_value => |s| if (own_scalars) allocator.free(s),
        .bytes_value => |s| if (own_scalars) allocator.free(s),
        .array_value => |*av| deinitAnyValueList(allocator, &av.values, own_scalars),
        .kvlist_value => |*kv| deinitKeyValueList(allocator, &kv.values, own_scalars),
        else => {},
    }
}

pub fn deinitAnyValueList(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(pbcommon.AnyValue),
    comptime own_scalars: bool,
) void {
    for (list.items) |*item| deinitAnyValue(allocator, item, own_scalars);
    list.deinit(allocator);
}

pub fn deinitKeyValue(
    allocator: std.mem.Allocator,
    kv: *pbcommon.KeyValue,
    comptime own_scalars: bool,
) void {
    if (own_scalars) allocator.free(kv.key);
    if (kv.value) |*v| deinitAnyValue(allocator, v, own_scalars);
}

pub fn deinitKeyValueList(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(pbcommon.KeyValue),
    comptime own_scalars: bool,
) void {
    for (list.items) |*item| deinitKeyValue(allocator, item, own_scalars);
    list.deinit(allocator);
}

// Builds a source map whose keys and nested payloads are static literals (as a
// borrowed attribute's would be). Only the map's own backing store is allocated,
// so free it with a shallow `map.deinit`, never the recursive `AttributeValue.deinit`.
fn nestedSourceMap(allocator: std.mem.Allocator) !AttributeValue.Map {
    var map: AttributeValue.Map = .{};
    errdefer map.deinit(allocator);
    try map.put(allocator, "list", .{ .array = &[_]AttributeValue{ .{ .int = 1 }, .{ .string = "two" } } });
    try map.put(allocator, "names", .{ .primitive_array = .{ .string = &[_][]const u8{ "a", "b" } } });
    try map.put(allocator, "nothing", .empty);
    return map;
}

test "owned conversion builds and frees a nested AnyValue without leaking" {
    const allocator = std.testing.allocator;
    var map = try nestedSourceMap(allocator);
    defer map.deinit(allocator);
    const value: AttributeValue = .{ .map = map };

    var kv = try keyValue(allocator, "attr", value, true);
    defer deinitKeyValue(allocator, &kv, true);

    try std.testing.expectEqualStrings("attr", kv.key);
    const list = kv.value.?.value.?.kvlist_value.values;
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expectEqual(@as(i64, 1), list.items[0].value.?.value.?.array_value.values.items[0].value.?.int_value);
}

test "borrowed conversion only frees allocated lists" {
    const allocator = std.testing.allocator;
    var map = try nestedSourceMap(allocator);
    defer map.deinit(allocator);
    const value: AttributeValue = .{ .map = map };

    var kv = try keyValue(allocator, "attr", value, false);
    defer deinitKeyValue(allocator, &kv, false);

    const list = kv.value.?.value.?.kvlist_value.values;
    try std.testing.expectEqualStrings("two", list.items[0].value.?.value.?.array_value.values.items[1].value.?.string_value);
}

test "empty value converts to an unset AnyValue" {
    const allocator = std.testing.allocator;
    var kv = try keyValue(allocator, "attr", .empty, false);
    defer deinitKeyValue(allocator, &kv, false);
    try std.testing.expect(kv.value.?.value == null);
}
