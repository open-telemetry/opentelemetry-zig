const std = @import("std");

// Converts a key-value pair into a pbcommon.KeyValue.
// It only supports a subset of the possible value types available in attributes.
fn keyValue(comptime T: type) type {
    return struct {
        key: []const u8,
        value: T,

        fn resolve(self: keyValue(T)) Attribute {
            return Attribute{
                .key = self.key,
                .value = switch (@TypeOf(self.value)) {
                    bool => .{ .bool = self.value },
                    []const u8, [:0]const u8, *[:0]const u8 => .{ .string = self.value },
                    []u8, [:0]u8, *const [:0]u8 => .{ .string = self.value },
                    isize, usize, i16, i32, i64, u16, u32, u64 => .{ .int = @intCast(self.value) },
                    f32, f64 => .{ .double = @floatCast(self.value) },
                    else => @compileError("unsupported value type for attribute " ++ @typeName(@TypeOf(self.value))),
                },
            };
        }
    };
}

/// Hashes a double so that `+0.0` and `-0.0` hash alike, keeping the hash
/// consistent with `eqlDouble` (which treats them as equal).
fn hashDouble(hasher: *std.hash.Wyhash, value: f64) void {
    const normalized: f64 = if (value == 0) 0 else value;
    hasher.update(std.mem.asBytes(&normalized));
}

/// Equality for doubles that treats `+0.0 == -0.0` and an identical NaN bit
/// pattern as equal, so that attribute-set keys keep their identity.
fn eqlDouble(a: f64, b: f64) bool {
    return a == b or @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
}

/// A homogeneous array of primitive values. Per the OpenTelemetry AnyValue
/// specification a homogeneous array MUST NOT contain values of different types.
pub const PrimitiveArray = union(enum) {
    bool: []const bool,
    string: []const []const u8,
    int: []const i64,
    double: []const f64,

    pub fn eql(a: PrimitiveArray, b: PrimitiveArray) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .bool => std.mem.eql(bool, a.bool, b.bool),
            .int => std.mem.eql(i64, a.int, b.int),
            .double => blk: {
                if (a.double.len != b.double.len) break :blk false;
                for (a.double, b.double) |x, y| if (!eqlDouble(x, y)) break :blk false;
                break :blk true;
            },
            .string => blk: {
                if (a.string.len != b.string.len) break :blk false;
                for (a.string, b.string) |x, y| if (!std.mem.eql(u8, x, y)) break :blk false;
                break :blk true;
            },
        };
    }
};

/// Represents a value that can be stored in an Attribute.
///
/// Mirrors the OpenTelemetry AnyValue type: a primitive (bool, string, int,
/// double), a byte array, a homogeneous array of primitives, a heterogeneous
/// array of values, a string-keyed map of values, or an empty value.
/// See https://opentelemetry.io/docs/specs/otel/common/#anyvalue
pub const AttributeValue = union(enum) {
    empty,
    bool: bool,
    string: []const u8,
    int: i64,
    double: f64,
    bytes: []const u8,
    array: []const AttributeValue,
    map: Map,
    primitive_array: PrimitiveArray,

    /// A string-keyed map of values. `std.array_hash_map.String` enforces key
    /// uniqueness on `put`, as the specification requires.
    pub const Map = std.array_hash_map.String(AttributeValue);

    /// Recursively frees any memory owned by this value. Only call it on values
    /// that own their payload (e.g. produced by `dupe`); borrowed values, such as
    /// those held by spans and log records, must not be freed.
    pub fn deinit(self: AttributeValue, allocator: std.mem.Allocator) void {
        switch (self) {
            .empty, .bool, .int, .double => {},
            .string => |s| allocator.free(s),
            .bytes => |b| allocator.free(b),
            .array => |arr| {
                for (arr) |elem| elem.deinit(allocator);
                allocator.free(arr);
            },
            .map => |m| {
                var map = m;
                for (map.keys()) |k| allocator.free(k);
                for (map.values()) |v| v.deinit(allocator);
                map.deinit(allocator);
            },
            .primitive_array => |pa| switch (pa) {
                .string => |ss| {
                    for (ss) |s| allocator.free(s);
                    allocator.free(ss);
                },
                inline .bool, .int, .double => |slice| allocator.free(slice),
            },
        }
    }

    /// Recursively copies this value using `allocator`. The returned value owns
    /// its payload and must be released with `deinit`.
    pub fn dupe(self: AttributeValue, allocator: std.mem.Allocator) std.mem.Allocator.Error!AttributeValue {
        switch (self) {
            .empty, .bool, .int, .double => return self,
            .string => |s| return .{ .string = try allocator.dupe(u8, s) },
            .bytes => |b| return .{ .bytes = try allocator.dupe(u8, b) },
            .array => |arr| {
                const copy = try allocator.alloc(AttributeValue, arr.len);
                var initialized: usize = 0;
                errdefer {
                    for (copy[0..initialized]) |elem| elem.deinit(allocator);
                    allocator.free(copy);
                }
                for (arr, 0..) |elem, i| {
                    copy[i] = try elem.dupe(allocator);
                    initialized += 1;
                }
                return .{ .array = copy };
            },
            .map => |m| {
                var src = m;
                var copy: Map = .{};
                errdefer {
                    for (copy.keys()) |k| allocator.free(k);
                    for (copy.values()) |v| v.deinit(allocator);
                    copy.deinit(allocator);
                }
                try copy.ensureTotalCapacity(allocator, src.count());
                var it = src.iterator();
                while (it.next()) |entry| {
                    const key = try allocator.dupe(u8, entry.key_ptr.*);
                    errdefer allocator.free(key);
                    const val = try entry.value_ptr.*.dupe(allocator);
                    errdefer val.deinit(allocator);
                    try copy.put(allocator, key, val);
                }
                return .{ .map = copy };
            },
            .primitive_array => |pa| switch (pa) {
                .bool => |s| return .{ .primitive_array = .{ .bool = try allocator.dupe(bool, s) } },
                .int => |s| return .{ .primitive_array = .{ .int = try allocator.dupe(i64, s) } },
                .double => |s| return .{ .primitive_array = .{ .double = try allocator.dupe(f64, s) } },
                .string => |ss| {
                    const copy = try allocator.alloc([]const u8, ss.len);
                    var initialized: usize = 0;
                    errdefer {
                        for (copy[0..initialized]) |s| allocator.free(s);
                        allocator.free(copy);
                    }
                    for (ss, 0..) |s, i| {
                        copy[i] = try allocator.dupe(u8, s);
                        initialized += 1;
                    }
                    return .{ .primitive_array = .{ .string = copy } };
                },
            },
        }
    }

    /// Recursively hashes this value into `hasher`. Map entries are combined in an
    /// order-insensitive way so that equal maps hash equally.
    pub fn hash(self: AttributeValue, hasher: *std.hash.Wyhash) void {
        hasher.update(&[_]u8{@backingInt(self)});
        switch (self) {
            .empty => {},
            .bool => |b| hasher.update(&[_]u8{@intFromBool(b)}),
            .string => |s| hasher.update(s),
            .bytes => |b| hasher.update(b),
            .int => |i| hasher.update(std.mem.asBytes(&i)),
            .double => |d| hashDouble(hasher, d),
            .array => |arr| for (arr) |elem| elem.hash(hasher),
            .map => |m| {
                var acc: u64 = 0;
                for (m.entries.items(.hash), m.values()) |key_hash, value| {
                    var eh = std.hash.Wyhash.init(key_hash);
                    value.hash(&eh);
                    acc ^= eh.final();
                }
                hasher.update(std.mem.asBytes(&acc));
            },
            .primitive_array => |pa| switch (pa) {
                .bool => |s| for (s) |b| hasher.update(&[_]u8{@intFromBool(b)}),
                .string => |s| for (s) |x| hasher.update(x),
                .int => |s| hasher.update(std.mem.sliceAsBytes(s)),
                .double => |s| for (s) |x| hashDouble(hasher, x),
            },
        }
    }

    /// Deep structural equality. Maps compare order-insensitively.
    pub fn eql(a: AttributeValue, b: AttributeValue) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .empty => true,
            .bool => a.bool == b.bool,
            .int => a.int == b.int,
            .double => eqlDouble(a.double, b.double),
            .string => std.mem.eql(u8, a.string, b.string),
            .bytes => std.mem.eql(u8, a.bytes, b.bytes),
            .array => blk: {
                if (a.array.len != b.array.len) break :blk false;
                for (a.array, b.array) |x, y| if (!x.eql(y)) break :blk false;
                break :blk true;
            },
            .map => blk: {
                if (a.map.count() != b.map.count()) break :blk false;
                var it = a.map.iterator();
                while (it.next()) |entry| {
                    const other = b.map.get(entry.key_ptr.*) orelse break :blk false;
                    if (!entry.value_ptr.*.eql(other)) break :blk false;
                }
                break :blk true;
            },
            .primitive_array => a.primitive_array.eql(b.primitive_array),
        };
    }

    fn toString(self: AttributeValue, allocator: std.mem.Allocator) ![]const u8 {
        switch (self) {
            .empty => return allocator.dupe(u8, ""),
            .bool => {
                const ret: []const u8 = if (self.bool) "0" else "1";
                return allocator.dupe(u8, ret);
            },
            .string => return allocator.dupe(u8, self.string),
            .bytes => return allocator.dupe(u8, self.bytes),
            .int => return allocator.print("{d}", .{self.int}),
            .double => return allocator.print("{d}", .{self.double}),
            .array => return allocator.dupe(u8, "<array>"),
            .map => return allocator.dupe(u8, "<map>"),
            .primitive_array => return allocator.dupe(u8, "<array>"),
        }
    }

    fn toStringNoAlloc(self: AttributeValue) []const u8 {
        switch (self) {
            .empty => return "",
            .bool => return if (self.bool) "0" else "1",
            .string => return self.string,
            .bytes => return self.bytes,
            .int => {
                // Thread-local buffer: safe against concurrent formatting across threads.
                const S = struct {
                    threadlocal var buf: [64]u8 = undefined;
                };
                const result = std.mem.print(&S.buf, "{d}", .{self.int}) catch unreachable;
                return S.buf[0..result.len];
            },
            .double => {
                const S = struct {
                    threadlocal var buf: [64]u8 = undefined;
                };
                const result = std.mem.print(&S.buf, "{d}", .{self.double}) catch unreachable;
                return S.buf[0..result.len];
            },
            .array => return "<array>",
            .map => return "<map>",
            .primitive_array => return "<array>",
        }
    }

    /// Custom JSON serialization for the AnyValue variants.
    pub fn jsonStringify(self: AttributeValue, jws: anytype) !void {
        switch (self) {
            .empty => try jws.write(null),
            .bool => |v| try jws.write(v),
            .string => |v| try jws.write(v),
            // Bytes may not be valid UTF-8, so emit them as a Base64 JSON string,
            // encoding in 3-byte groups to avoid buffering the whole value.
            .bytes => |v| {
                const encoder = std.base64.standard.Encoder;
                try jws.beginWriteRaw();
                try jws.writer.writeByte('"');
                var i: usize = 0;
                var buf: [4]u8 = undefined;
                while (i < v.len) : (i += 3) {
                    const chunk = v[i..@min(i + 3, v.len)];
                    try jws.writer.writeAll(encoder.encode(buf[0..encoder.calcSize(chunk.len)], chunk));
                }
                try jws.writer.writeByte('"');
                jws.endWriteRaw();
            },
            .int => |v| try jws.write(v),
            .double => |v| try jws.write(v),
            .array => |arr| {
                try jws.beginArray();
                for (arr) |elem| try elem.jsonStringify(jws);
                try jws.endArray();
            },
            .map => |m| {
                try jws.beginObject();
                var it = m.iterator();
                while (it.next()) |entry| {
                    try jws.objectField(entry.key_ptr.*);
                    try entry.value_ptr.*.jsonStringify(jws);
                }
                try jws.endObject();
            },
            .primitive_array => |pa| switch (pa) {
                inline else => |slice| try jws.write(slice),
            },
        }
    }
};

/// Represents a key-value pair.
pub const Attribute = struct {
    key: []const u8,
    value: AttributeValue,

    // Caller owns the memory returned by this function and shold free it.
    fn toString(self: Attribute, allocator: std.mem.Allocator) ![]const u8 {
        const value = try self.value.toString(allocator);
        defer allocator.free(value);

        return allocator.print("{s}={s}", .{ self.key, value });
    }

    pub fn dupe(allocator: std.mem.Allocator, attr: Attribute) !Attribute {
        const key = try allocator.dupe(u8, attr.key);
        errdefer allocator.free(key);

        const value = try attr.value.dupe(allocator);

        return Attribute{
            .key = key,
            .value = value,
        };
    }

    /// Frees the key and recursively frees the value. Only call it on attributes
    /// whose payload was copied with `dupe`; borrowed attributes must not be freed.
    pub fn deinit(self: Attribute, allocator: std.mem.Allocator) void {
        allocator.free(self.key);
        self.value.deinit(allocator);
    }
};

/// Compile-time builders for attribute lists, see `attributes/builders.zig`.
pub const fromPairs = @import("attributes/builders.zig").fromPairs;
pub const flatten = @import("attributes/builders.zig").flatten;

/// Creates a slice of attributes from a list of key-value pairs.
/// Caller owns the returned memory and should free the slice when done
/// through the same allocator.
pub const Attributes = struct {
    const Self = @This();
    attributes: ?[]Attribute = null,

    pub fn with(attributes: ?[]Attribute) Self {
        return Self{ .attributes = attributes };
    }
    // Allows implementing HashMaps
    pub const HashContext = struct {
        fn compareAttributes(context: void, a: Attribute, b: Attribute) bool {
            _ = context;
            return std.mem.lessThan(u8, a.key, b.key);
        }

        const MAX_ATTRS = 128;

        pub fn hash(_: HashContext, self: Attributes) u64 {
            var h = std.hash.Wyhash.init(0);
            const attrs = self.attributes orelse &[_]Attribute{};

            // Enforce soft limit: only hash up to MAX_ATTRS attributes
            const count = @min(attrs.len, MAX_ATTRS);

            var buffer: [MAX_ATTRS]Attribute = undefined;
            const to_sort = buffer[0..count];
            @memcpy(to_sort, attrs[0..count]);

            if (to_sort.len > 1) {
                std.mem.sort(Attribute, to_sort, {}, compareAttributes);
            }

            for (to_sort) |attr| {
                h.update(attr.key);
                attr.value.hash(&h);
            }
            return h.final();
        }
        pub fn eql(_: HashContext, a: Self, b: Self) bool {
            const aAttrs = a.attributes orelse &[_]Attribute{};
            const bAttrs = b.attributes orelse &[_]Attribute{};
            if (aAttrs.len != bAttrs.len) {
                return false;
            }
            var compared: usize = 0;
            for (aAttrs) |aAttr| {
                for (bAttrs) |bAttr| {
                    if (std.mem.eql(u8, aAttr.key, bAttr.key) and aAttr.value.eql(bAttr.value)) {
                        compared += 1;
                    }
                }
            }
            return compared == aAttrs.len;
        }
    };

    // Allows implementing ArrayHashMaps
    pub const ArrayHashContext = struct {
        pub fn hash(_: ArrayHashContext, self: Attributes) u32 {
            const hc = HashContext{};
            return @truncate(hc.hash(self));
        }

        pub fn eql(_: ArrayHashContext, a: Self, b: Self, _: usize) bool {
            const hc = HashContext{};
            return hc.eql(a, b);
        }
    };
    /// Creates a slice of attributes from a list of key-value pairs.
    /// Caller owns the returned memory and should free the slice when done via the same allocator.
    pub fn from(allocator: std.mem.Allocator, keyValues: anytype) std.mem.Allocator.Error!?[]Attribute {
        // Straight copied from the zig std library: std.fmt.
        // Check if the argument is a tuple.
        const ArgsType = @TypeOf(keyValues);
        const args_type_info = @typeInfo(ArgsType);
        if (args_type_info != .@"struct") {
            @compileError("expected a tuple argument, found " ++ @typeName(ArgsType));
        }
        // Fast path: if the length is 0, return null.
        const field_names = args_type_info.@"struct".field_names;
        if (field_names.len == 0) {
            return null;
        }
        if (field_names.len % 2 != 0) {
            @compileError("expected an even number of arguments");
        }

        var attrs: []Attribute = try allocator.alloc(Attribute, field_names.len / 2);
        var key: []const u8 = undefined;
        comptime var i = 1;
        // Unroll the loop at compile time.
        inline for (field_names) |name| {
            const e = @field(keyValues, name);
            if (i % 2 == 0) {
                const keyVal = keyValue(@TypeOf(e)){ .key = key, .value = e };
                attrs[i / 2 - 1] = keyVal.resolve();
            } else {
                key = e;
            }
            i += 1;
        }
        return attrs;
    }

    /// Creates a slice of attributes from a tuple of key-value pairs using the provided buffer.
    /// Does not allocate heap memory.
    pub fn fromBuffer(buffer: []Attribute, keyValues: anytype) ?[]Attribute {
        const ArgsType = @TypeOf(keyValues);
        const args_type_info = @typeInfo(ArgsType);
        if (args_type_info != .@"struct") {
            @compileError("expected a tuple argument, found " ++ @typeName(ArgsType));
        }
        const field_names = args_type_info.@"struct".field_names;
        if (field_names.len == 0) {
            return null;
        }
        if (field_names.len % 2 != 0) {
            @compileError("expected an even number of arguments");
        }
        std.debug.assert(buffer.len >= field_names.len / 2);

        var key: []const u8 = undefined;
        comptime var i = 1;
        inline for (field_names) |name| {
            const e = @field(keyValues, name);
            if (i % 2 == 0) {
                const keyVal = keyValue(@TypeOf(e)){ .key = key, .value = e };
                buffer[i / 2 - 1] = keyVal.resolve();
            } else {
                key = e;
            }
            i += 1;
        }
        return buffer[0 .. field_names.len / 2];
    }

    /// Copy the attributes into a new slice allocated using the provided allocator.
    pub fn dupe(self: Self, allocator: std.mem.Allocator) !?[]Attribute {
        if (self.attributes) |attrs| {
            return try allocator.dupe(Attribute, attrs);
        } else {
            return null;
        }
    }
};

test "attribute to string" {
    const attr = Attribute{ .key = "name", .value = .{ .string = "value" } };
    const str = try attr.toString(std.testing.allocator);
    defer std.testing.allocator.free(str);

    try std.testing.expectEqualStrings("name=value", str);

    // boolean
    const attr1 = Attribute{ .key = "enabled", .value = .{ .bool = true } };
    const str1 = try attr1.toString(std.testing.allocator);
    defer std.testing.allocator.free(str1);
    try std.testing.expectEqualStrings("enabled=0", str1);

    // int
    const attr2 = Attribute{ .key = "number", .value = .{ .int = 12345 } };
    const str2 = try attr2.toString(std.testing.allocator);
    defer std.testing.allocator.free(str2);
    try std.testing.expectEqualStrings("number=12345", str2);
}

test "attribute noalloc to string" {
    const attr = Attribute{ .key = "name", .value = .{ .string = "value" } };
    const str = attr.value.toStringNoAlloc();
    try std.testing.expectEqualStrings("value", str);

    // int and float
    const attr2 = Attribute{ .key = "number", .value = .{ .int = 12345 } };
    const str2 = attr2.value.toStringNoAlloc();
    try std.testing.expectEqualStrings("12345", str2);

    const attr3 = Attribute{ .key = "float", .value = .{ .double = 3.14159 } };
    const str3 = attr3.value.toStringNoAlloc();
    try std.testing.expectEqualStrings("3.14159", str3);
}

test "attribute empty string to string" {
    const attrs = &[_]Attribute{};
    for (attrs) |attr| {
        const str = try attr.toString(std.testing.allocator);
        defer std.testing.allocator.free(str);
        try std.testing.expectEqualStrings("", str);
    }
}

test "AttributeValue dupe and deinit round-trip a nested AnyValue" {
    const allocator = std.testing.allocator;

    var map: AttributeValue.Map = .{};
    defer map.deinit(allocator);
    try map.put(allocator, "array", .{ .array = &[_]AttributeValue{
        .{ .int = 1 },
        .empty,
        .{ .string = "two" },
    } });
    try map.put(allocator, "bytes", .{ .bytes = &[_]u8{ 0xDE, 0xAD } });
    try map.put(allocator, "ports", .{ .primitive_array = .{ .int = &[_]i64{ 80, 443 } } });

    const original: AttributeValue = .{ .map = map };

    const copy = try original.dupe(allocator);
    defer copy.deinit(allocator);

    try std.testing.expect(original.eql(copy));
    try std.testing.expectEqual(@as(i64, 1), copy.map.get("array").?.array[0].int);
    try std.testing.expect(copy.map.get("array").?.array[1] == .empty);
    try std.testing.expectEqualStrings("two", copy.map.get("array").?.array[2].string);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xDE, 0xAD }, copy.map.get("bytes").?.bytes);
    try std.testing.expectEqualSlices(i64, &[_]i64{ 80, 443 }, copy.map.get("ports").?.primitive_array.int);
}

test "AttributeValue eql and hash ignore map entry order" {
    const allocator = std.testing.allocator;

    var a: AttributeValue.Map = .{};
    defer a.deinit(allocator);
    try a.put(allocator, "x", .{ .int = 1 });
    try a.put(allocator, "y", .{ .string = "v" });

    var b: AttributeValue.Map = .{};
    defer b.deinit(allocator);
    try b.put(allocator, "y", .{ .string = "v" });
    try b.put(allocator, "x", .{ .int = 1 });

    const va: AttributeValue = .{ .map = a };
    const vb: AttributeValue = .{ .map = b };

    try std.testing.expect(va.eql(vb));

    var ha = std.hash.Wyhash.init(0);
    var hb = std.hash.Wyhash.init(0);
    va.hash(&ha);
    vb.hash(&hb);
    try std.testing.expectEqual(ha.final(), hb.final());
}

test "AttributeValue eql distinguishes different values and types" {
    const empty_a: AttributeValue = .empty;
    const empty_b: AttributeValue = .empty;
    try std.testing.expect(empty_a.eql(empty_b));

    const as_string: AttributeValue = .{ .string = "hi" };
    const as_bytes: AttributeValue = .{ .bytes = "hi" };
    try std.testing.expect(!as_string.eql(as_bytes));

    const arr1: AttributeValue = .{ .array = &[_]AttributeValue{ .{ .int = 1 }, .{ .int = 2 } } };
    const arr2: AttributeValue = .{ .array = &[_]AttributeValue{ .{ .int = 1 }, .{ .int = 3 } } };
    try std.testing.expect(!arr1.eql(arr2));
}

test "AttributeValue JSON serialization nests and Base64-encodes bytes" {
    const allocator = std.testing.allocator;
    const value: AttributeValue = .{ .array = &[_]AttributeValue{
        .{ .bytes = "hello" },
        .{ .int = 7 },
        .empty,
    } };
    const json = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(value, .{})});
    defer allocator.free(json);
    try std.testing.expectEqualStrings("[\"aGVsbG8=\",7,null]", json);
}

test "attributes are read from list of strings" {
    const val1: []const u8 = "value1";
    const val2: []const u8 = "value2";
    const attributes = try Attributes.from(std.testing.allocator, .{
        "name",  val1,
        "name2", val2,
        "name3", @as(u64, 456),
        "name4", false,
    });
    defer if (attributes) |a| std.testing.allocator.free(a);

    try std.testing.expect(attributes.?.len == 4);
    try std.testing.expectEqualStrings("name", attributes.?[0].key);
    try std.testing.expectEqualStrings("value1", attributes.?[0].value.string);
    try std.testing.expectEqualStrings("name2", attributes.?[1].key);
    try std.testing.expectEqualStrings("value2", attributes.?[1].value.string);
    try std.testing.expectEqual(@as(i64, 456), attributes.?[2].value.int);
    try std.testing.expectEqual(false, attributes.?[3].value.bool);
}

test "attributes from unit return null" {
    const attributes = try Attributes.from(std.testing.allocator, .{});
    defer if (attributes) |a| std.testing.allocator.free(a);
    try std.testing.expectEqual(null, attributes);
}

test "attributes built for slice" {
    const val1: []const u8 = "value1";
    const val2: []const u8 = "value2";

    var list = [_]Attribute{
        .{ .key = "name", .value = .{ .string = val1 } },
        .{ .key = "name2", .value = .{ .string = val2 } },
        .{ .key = "name3", .value = .{ .int = @as(u64, 456) } },
        .{ .key = "name4", .value = .{ .bool = false } },
    };

    const attrs = Attributes.with(&list);
    try std.testing.expect(attrs.attributes.?.len == 4);
    try std.testing.expectEqualStrings("name", attrs.attributes.?[0].key);
    try std.testing.expectEqualStrings("value1", attrs.attributes.?[0].value.string);
    try std.testing.expectEqualStrings("name2", attrs.attributes.?[1].key);
    try std.testing.expectEqualStrings("value2", attrs.attributes.?[1].value.string);
    try std.testing.expectEqual(@as(i64, 456), attrs.attributes.?[2].value.int);
    try std.testing.expectEqual(false, attrs.attributes.?[3].value.bool);
}

test "attributes equality" {
    const val1: []const u8 = "value1";
    const val2: []const u8 = "value2";

    var list1 = [_]Attribute{
        .{ .key = "name", .value = .{ .string = val1 } },
        .{ .key = "name2", .value = .{ .string = val2 } },
        .{ .key = "name3", .value = .{ .int = @as(u64, 456) } },
        .{ .key = "name4", .value = .{ .bool = false } },
    };

    var list2 = [_]Attribute{
        .{ .key = "name", .value = .{ .string = val1 } },
        .{ .key = "name2", .value = .{ .string = val2 } },
        .{ .key = "name3", .value = .{ .int = @as(u64, 456) } },
        .{ .key = "name4", .value = .{ .bool = false } },
    };

    const a1 = Attributes.with(&list1);
    const a2 = Attributes.with(&list2);

    try std.testing.expectEqualDeep(a1, a2);
    try std.testing.expect(Attributes.HashContext.eql(Attributes.HashContext{}, a1, a2));
}
