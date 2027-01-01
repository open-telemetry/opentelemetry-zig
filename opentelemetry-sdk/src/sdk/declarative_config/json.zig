//! JSON front-end for OpenTelemetry Declarative Configuration.
//!
//! Maps `std.json.Value` (with `${ENV_VAR}` scalar substitution and strict
//! schema validation) into the parser-independent structs in `schema.zig`.

const std = @import("std");

const Attribute = @import("../../attributes.zig").Attribute;
const AttributeValue = @import("../../attributes.zig").AttributeValue;
const EnvMap = std.process.Environ.Map;
const ResourceDetector = @import("../config.zig").ResourceDetector;
const ResourceDetectors = @import("../config.zig").ResourceDetectors;
const resource_mod = @import("../resource.zig");
const schema = @import("schema.zig");

pub const ParseError = error{
    MissingFileFormat,
    UnsupportedFileFormat,
    UnknownProperty,
    InvalidFieldType,
    MissingRequiredField,
    InvalidEnvSubstitution,
    InvalidValue,
    UnsupportedComponent,
    UnsupportedExporter,
    UnsupportedSampler,
    UnsupportedAttributeType,
    InvalidResourceAttributes,
} || std.mem.Allocator.Error || std.json.ParseError(std.json.Scanner);

/// Parse declarative configuration from a JSON document string.
/// Caller owns the returned `DeclarativeConfig` and must call `deinit(allocator)`.
pub fn parseFromJson(
    allocator: std.mem.Allocator,
    json_bytes: []const u8,
    env_map: ?*const EnvMap,
) ParseError!schema.DeclarativeConfig {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    return try parseFromJsonValue(allocator, parsed.value, env_map);
}

/// Parse declarative configuration from an already-parsed `std.json.Value` tree.
pub fn parseFromJsonValue(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    env_map: ?*const EnvMap,
) ParseError!schema.DeclarativeConfig {
    const obj = try expectObject(root);
    try checkAllowedKeys(obj, &.{
        "file_format",
        "disabled",
        "resource",
        "tracer_provider",
        "attribute_limits",
        "meter_provider",
        "logger_provider",
        "propagator",
    });

    for ([_][]const u8{ "attribute_limits", "meter_provider", "logger_provider", "propagator" }) |k| {
        if (obj.get(k)) |v| {
            if (v != .null) return error.UnsupportedComponent;
        }
    }

    const ff_val = obj.get("file_format") orelse return error.MissingFileFormat;
    if (ff_val == .null) return error.MissingFileFormat;
    const file_format = try readString(allocator, ff_val, env_map);
    errdefer allocator.free(file_format);
    if (!isSupportedFileFormat(file_format)) return error.UnsupportedFileFormat;

    const disabled = if (obj.get("disabled")) |v|
        if (v == .null) false else try readBool(allocator, v, env_map)
    else
        false;

    var resource: ?schema.ResourceConfig = if (obj.get("resource")) |v|
        if (v == .null) null else try parseResource(allocator, v, env_map)
    else
        null;
    errdefer if (resource) |*r| r.deinit(allocator);

    var tracer_provider: ?schema.TracerProviderConfig = if (obj.get("tracer_provider")) |v|
        if (v == .null) null else try parseTracerProvider(allocator, v, env_map)
    else
        null;
    errdefer if (tracer_provider) |*tp| tp.deinit(allocator);

    return .{
        .file_format = file_format,
        .disabled = disabled,
        .resource = resource,
        .tracer_provider = tracer_provider,
    };
}

fn isSupportedFileFormat(version: []const u8) bool {
    if (!std.mem.startsWith(u8, version, "1.")) return false;
    const rest = version["1.".len..];
    var i: usize = 0;
    while (i < rest.len and std.ascii.isDigit(rest[i])) : (i += 1) {}
    if (i == 0) return false;
    return i == rest.len or (rest[i] == '-' and i + 1 < rest.len);
}

fn parseTracerProvider(
    allocator: std.mem.Allocator,
    val: std.json.Value,
    env_map: ?*const EnvMap,
) ParseError!schema.TracerProviderConfig {
    const obj = try expectObject(val);
    try checkAllowedKeys(obj, &.{ "processors", "sampler", "limits" });
    if (obj.get("limits")) |lv| {
        if (lv != .null) return error.UnsupportedComponent;
    }

    var processors: []const schema.SpanProcessorConfig = &.{};
    if (obj.get("processors")) |pv| {
        if (pv != .null) processors = try decodeValue([]const schema.SpanProcessorConfig, allocator, pv, env_map);
    }
    errdefer freeSlice(schema.SpanProcessorConfig, allocator, processors);

    const sampler = if (obj.get("sampler")) |sv|
        if (sv == .null) null else try decodeValue(schema.SamplerConfig, allocator, sv, env_map)
    else
        null;

    return .{ .processors = processors, .sampler = sampler };
}

fn parseResource(
    allocator: std.mem.Allocator,
    val: std.json.Value,
    env_map: ?*const EnvMap,
) ParseError!schema.ResourceConfig {
    const obj = try expectObject(val);
    try checkAllowedKeys(obj, &.{ "schema_url", "attributes", "attributes_list", "detection/development" });

    const schema_url = if (obj.get("schema_url")) |v|
        if (v == .null) null else try readString(allocator, v, env_map)
    else
        null;
    errdefer if (schema_url) |s| allocator.free(s);

    const attributes_list = if (obj.get("attributes_list")) |v|
        if (v == .null) null else try readString(allocator, v, env_map)
    else
        null;
    errdefer if (attributes_list) |s| allocator.free(s);

    if (attributes_list) |list_str| {
        if (!resource_mod.validResourceAttributes(list_str)) return error.InvalidResourceAttributes;
    }

    const attributes = if (obj.get("attributes")) |v|
        if (v == .null) &[_]Attribute{} else try parseResourceAttributesArray(allocator, v, env_map)
    else
        &[_]Attribute{};
    errdefer if (attributes.len > 0) resource_mod.freeResource(allocator, attributes);

    const detectors = if (obj.get("detection/development")) |v|
        if (v == .null) null else try parseResourceDetection(v)
    else
        null;

    return .{
        .schema_url = schema_url,
        .attributes = attributes,
        .attributes_list = attributes_list,
        .detectors = detectors,
    };
}

fn parseResourceAttributesArray(
    allocator: std.mem.Allocator,
    val: std.json.Value,
    env_map: ?*const EnvMap,
) ParseError![]const Attribute {
    const arr = switch (val) {
        .array => |a| a,
        else => return error.InvalidFieldType,
    };

    var attrs: std.ArrayList(Attribute) = .empty;
    errdefer {
        for (attrs.items) |attr| {
            allocator.free(attr.key);
            if (attr.value == .string) allocator.free(attr.value.string);
        }
        attrs.deinit(allocator);
    }

    try attrs.ensureTotalCapacity(allocator, arr.items.len);
    for (arr.items) |item| {
        const entry = try expectObject(item);
        try checkAllowedKeys(entry, &.{ "name", "value", "type" });

        const name_val = entry.get("name") orelse return error.MissingRequiredField;
        if (name_val == .null) return error.MissingRequiredField;
        const name = try readString(allocator, name_val, env_map);
        errdefer allocator.free(name);
        if (name.len == 0) return error.InvalidValue;

        const attr_type = if (entry.get("type")) |tv|
            if (tv == .null) null else try readString(allocator, tv, env_map)
        else
            null;
        defer if (attr_type) |t| allocator.free(t);

        const raw_value = entry.get("value") orelse return error.MissingRequiredField;
        if (raw_value == .null) return error.MissingRequiredField;

        const parsed_val = try parseAttributeValue(allocator, raw_value, attr_type, env_map);
        errdefer if (parsed_val == .string) allocator.free(parsed_val.string);

        attrs.appendAssumeCapacity(.{ .key = name, .value = parsed_val });
    }

    return try attrs.toOwnedSlice(allocator);
}

fn parseAttributeValue(
    allocator: std.mem.Allocator,
    raw: std.json.Value,
    explicit_type: ?[]const u8,
    env_map: ?*const EnvMap,
) ParseError!AttributeValue {
    if (explicit_type) |t| {
        if (std.mem.eql(u8, t, "string")) return switch (raw) {
            .string => .{ .string = try readString(allocator, raw, env_map) },
            else => error.InvalidFieldType,
        };
        if (std.mem.eql(u8, t, "bool")) return .{ .bool = try readBool(allocator, raw, env_map) };
        if (std.mem.eql(u8, t, "int")) return .{ .int = try readInt(i64, allocator, raw, env_map) };
        if (std.mem.eql(u8, t, "double")) return .{ .double = try readFloat(allocator, raw, env_map) };
        if (std.mem.eql(u8, t, "string_array") or std.mem.eql(u8, t, "bool_array") or
            std.mem.eql(u8, t, "int_array") or std.mem.eql(u8, t, "double_array"))
        {
            return error.UnsupportedAttributeType;
        }
        return error.InvalidValue;
    }

    return switch (raw) {
        .string => .{ .string = try readString(allocator, raw, env_map) },
        .bool => |b| .{ .bool = b },
        .integer => |n| .{ .int = n },
        .float => |f| .{ .double = f },
        .array => error.UnsupportedAttributeType,
        else => error.InvalidFieldType,
    };
}

fn parseResourceDetection(val: std.json.Value) ParseError!ResourceDetectors {
    const obj = try expectObject(val);
    try checkAllowedKeys(obj, &.{"detectors"});

    var detectors: ResourceDetectors = .empty;
    const list_val = obj.get("detectors") orelse return detectors;
    if (list_val == .null) return detectors;

    const arr = switch (list_val) {
        .array => |a| a,
        else => return error.InvalidFieldType,
    };

    for (arr.items) |item| {
        const det_obj = try expectObject(item);
        if (det_obj.count() != 1) return error.InvalidValue;
        var it = det_obj.iterator();
        const entry = it.next().?;
        try expectEmptyObjectOrNull(entry.value_ptr.*);

        var matched = false;
        for (std.enums.values(ResourceDetector)) |det| {
            if (std.mem.eql(u8, entry.key_ptr.*, @tagName(det))) {
                detectors.insert(det);
                matched = true;
                break;
            }
        }
        if (!matched) return error.UnsupportedComponent;
    }

    return detectors;
}

/// Generic comptime decoder mapping `std.json.Value` to `schema.zig` structs, unions,
/// enums, slices, optionals, and scalars with strict unknown-key checks and OOM cleanup.
fn decodeValue(
    comptime T: type,
    allocator: std.mem.Allocator,
    val: std.json.Value,
    env_map: ?*const EnvMap,
) ParseError!T {
    if (T == []const u8) return try readString(allocator, val, env_map);

    return switch (@typeInfo(T)) {
        .void => try expectEmptyObjectOrNull(val),
        .bool => try readBool(allocator, val, env_map),
        .int => try readInt(T, allocator, val, env_map),
        .float => try readFloat(allocator, val, env_map),
        .optional => |opt| if (val == .null) null else try decodeValue(opt.child, allocator, val, env_map),
        .@"enum" => blk: {
            const s = try readString(allocator, val, env_map);
            defer allocator.free(s);
            break :blk std.meta.stringToEnum(T, s) orelse return error.InvalidValue;
        },
        .pointer => |ptr| blk: {
            if (ptr.size != .slice) @compileError("unsupported pointer type: " ++ @typeName(T));
            const arr = switch (val) {
                .array => |a| a,
                else => return error.InvalidFieldType,
            };
            var list: std.ArrayList(ptr.child) = .empty;
            errdefer {
                for (list.items) |*item| deinitDecoded(ptr.child, allocator, item);
                list.deinit(allocator);
            }
            try list.ensureTotalCapacity(allocator, arr.items.len);
            for (arr.items) |elem| {
                list.appendAssumeCapacity(try decodeValue(ptr.child, allocator, elem, env_map));
            }
            break :blk try list.toOwnedSlice(allocator);
        },
        .@"struct" => |st| blk: {
            if (val == .null and (T == schema.RatioSamplerConfig or T == schema.OtlpHttpExporterConfig or T == schema.OtlpGrpcExporterConfig)) {
                break :blk .{};
            }
            const obj = try expectObject(val);
            try checkAllowedKeys(obj, st.field_names);

            var out: T = undefined;
            var initialized: [st.field_names.len]bool = @splat(false);
            errdefer inline for (st.field_names, st.field_types, 0..) |fname, ftype, idx| {
                if (initialized[idx]) deinitDecoded(ftype, allocator, &@field(out, fname));
            };

            inline for (st.field_names, st.field_types, st.field_attrs, 0..) |fname, ftype, fattr, idx| {
                const default_val = comptime fattr.defaultValue(ftype);
                if (obj.get(fname)) |fv| {
                    if (fv == .null) {
                        if (@typeInfo(ftype) == .optional or default_val != null) {
                            @field(out, fname) = default_val orelse null;
                        } else {
                            return error.MissingRequiredField;
                        }
                    } else {
                        @field(out, fname) = try decodeValue(ftype, allocator, fv, env_map);
                    }
                } else if (default_val) |def| {
                    @field(out, fname) = def;
                } else {
                    return error.MissingRequiredField;
                }
                initialized[idx] = true;
            }

            try validateDecoded(T, out);
            break :blk out;
        },
        .@"union" => |un| blk: {
            const obj = try expectObject(val);
            if (obj.count() != 1) return error.InvalidValue;
            var it = obj.iterator();
            const entry = it.next().?;
            const key = entry.key_ptr.*;

            if (T == schema.SpanExporterConfig) {
                if (std.mem.eql(u8, key, "zipkin") or
                    std.mem.eql(u8, key, "jaeger") or
                    std.mem.eql(u8, key, "otlp_file/development"))
                {
                    return error.UnsupportedExporter;
                }
            }
            if (T == schema.SamplerConfig or T == schema.SamplerRootConfig) {
                if (std.mem.eql(u8, key, "jaeger_remote") or
                    (T == schema.SamplerRootConfig and std.mem.eql(u8, key, "parent_based")))
                {
                    return error.UnsupportedSampler;
                }
            }

            inline for (un.field_names, un.field_types) |fname, ftype| {
                if (std.mem.eql(u8, key, fname)) {
                    const payload = try decodeValue(ftype, allocator, entry.value_ptr.*, env_map);
                    break :blk @unionInit(T, fname, payload);
                }
            }
            return error.UnknownProperty;
        },
        else => @compileError("unsupported schema type: " ++ @typeName(T)),
    };
}

fn validateDecoded(comptime T: type, value: T) ParseError!void {
    if (T == schema.RatioSamplerConfig) {
        if (std.math.isNan(value.ratio) or value.ratio < 0.0 or value.ratio > 1.0) {
            return error.InvalidValue;
        }
    } else if (T == schema.HeaderEntry) {
        if (value.name.len == 0) return error.InvalidValue;
    }
}

fn deinitDecoded(comptime T: type, allocator: std.mem.Allocator, value: *T) void {
    if (T == []const u8) {
        allocator.free(value.*);
        return;
    }
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "deinit")) {
        value.deinit(allocator);
        return;
    }
    if (@typeInfo(T) == .@"union" and @hasDecl(T, "deinit")) {
        value.deinit(allocator);
        return;
    }
    switch (@typeInfo(T)) {
        .optional => if (value.*) |*inner| deinitDecoded(@typeInfo(T).optional.child, allocator, inner),
        .pointer => |ptr| freeSlice(ptr.child, allocator, value.*),
        else => {},
    }
}

fn freeSlice(comptime Child: type, allocator: std.mem.Allocator, slice: []const Child) void {
    if (slice.len == 0) return;
    for (slice) |item| {
        var mutable = item;
        deinitDecoded(Child, allocator, &mutable);
    }
    allocator.free(slice);
}

fn expectObject(val: std.json.Value) ParseError!std.json.ObjectMap {
    return switch (val) {
        .object => |obj| obj,
        else => error.InvalidFieldType,
    };
}

fn expectEmptyObjectOrNull(val: std.json.Value) ParseError!void {
    if (val == .null) return;
    const obj = try expectObject(val);
    if (obj.count() != 0) return error.UnknownProperty;
}

fn checkAllowedKeys(obj: std.json.ObjectMap, comptime allowed: anytype) ParseError!void {
    var it = obj.iterator();
    outer: while (it.next()) |entry| {
        inline for (allowed) |key| {
            if (std.mem.eql(u8, entry.key_ptr.*, key)) continue :outer;
        }
        return error.UnknownProperty;
    }
}

fn readString(allocator: std.mem.Allocator, val: std.json.Value, env_map: ?*const EnvMap) ParseError![]const u8 {
    return switch (val) {
        .string => |s| (try schema.expandScalar(allocator, s, env_map)).text,
        else => error.InvalidFieldType,
    };
}

fn readBool(allocator: std.mem.Allocator, val: std.json.Value, env_map: ?*const EnvMap) ParseError!bool {
    return switch (val) {
        .bool => |b| b,
        .string => |s| {
            const exp = try schema.expandScalar(allocator, s, env_map);
            defer allocator.free(exp.text);
            if (!exp.substituted) return error.InvalidFieldType;
            if (std.ascii.eqlIgnoreCase(exp.text, "true")) return true;
            if (std.ascii.eqlIgnoreCase(exp.text, "false")) return false;
            return error.InvalidValue;
        },
        else => error.InvalidFieldType,
    };
}

fn readInt(comptime T: type, allocator: std.mem.Allocator, val: std.json.Value, env_map: ?*const EnvMap) ParseError!T {
    return switch (val) {
        .integer => |n| std.math.cast(T, n) orelse error.InvalidValue,
        .string => |s| {
            const exp = try schema.expandScalar(allocator, s, env_map);
            defer allocator.free(exp.text);
            if (!exp.substituted) return error.InvalidFieldType;
            return std.fmt.parseInt(T, exp.text, 10) catch error.InvalidValue;
        },
        else => error.InvalidFieldType,
    };
}

fn readFloat(allocator: std.mem.Allocator, val: std.json.Value, env_map: ?*const EnvMap) ParseError!f64 {
    return switch (val) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        .string => |s| {
            const exp = try schema.expandScalar(allocator, s, env_map);
            defer allocator.free(exp.text);
            if (!exp.substituted) return error.InvalidFieldType;
            return std.fmt.parseFloat(f64, exp.text) catch error.InvalidValue;
        },
        else => error.InvalidFieldType,
    };
}

test "parseFromJson validates file_format, unknown properties, and unsupported components" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.MissingFileFormat, parseFromJson(allocator, "{}", null));
    try std.testing.expectError(error.UnsupportedFileFormat, parseFromJson(allocator, "{\"file_format\": \"2.0\"}", null));
    try std.testing.expectError(error.UnknownProperty, parseFromJson(allocator, "{\"file_format\": \"1.0\", \"extra\": true}", null));
    try std.testing.expectError(error.UnsupportedComponent, parseFromJson(allocator, "{\"file_format\": \"1.0\", \"meter_provider\": {}}", null));
    try std.testing.expectError(error.InvalidFieldType, parseFromJson(allocator, "{\"file_format\": \"1.0\", \"disabled\": \"false\"}", null));
    try std.testing.expectError(
        error.InvalidResourceAttributes,
        parseFromJson(allocator, "{\"file_format\": \"1.0\", \"resource\": {\"attributes_list\": \"bad\"}}", null),
    );
    try std.testing.expectError(
        error.UnsupportedExporter,
        parseFromJson(allocator,
            \\{"file_format":"1.0","tracer_provider":{"processors":[{"simple":{"exporter":{"zipkin":{}}}}]}}
        , null),
    );
    try std.testing.expectError(
        error.InvalidValue,
        parseFromJson(allocator,
            \\{"file_format":"1.0","tracer_provider":{"sampler":{"trace_id_ratio_based":{"ratio":1.5}}}}
        , null),
    );
}

test "parseFromJson parses full resource, sampler, and processors with env substitution" {
    const allocator = std.testing.allocator;
    var env = EnvMap.init(allocator);
    defer env.deinit();
    try env.put("SVC_NAME", "checkout");
    try env.put("OTLP_KEY", "secret-key");
    try env.put("SAMPLE_RATIO", "0.25");

    const payload =
        \\{
        \\  "file_format": "1.2",
        \\  "disabled": "${SDK_DISABLED:-false}",
        \\  "resource": {
        \\    "schema_url": "https://opentelemetry.io/schemas/1.24.0",
        \\    "attributes": [
        \\      { "name": "service.name", "value": "${SVC_NAME}", "type": "string" },
        \\      { "name": "service.instance.count", "value": 3, "type": "int" },
        \\      { "name": "canary", "value": true }
        \\    ],
        \\    "attributes_list": "deployment.environment=prod,service.name=ignored-lower-precedence",
        \\    "detection/development": { "detectors": [{ "sdk": {} }] }
        \\  },
        \\  "tracer_provider": {
        \\    "sampler": {
        \\      "parent_based": { "root": { "trace_id_ratio_based": { "ratio": "${SAMPLE_RATIO}" } } }
        \\    },
        \\    "processors": [
        \\      {
        \\        "batch": {
        \\          "schedule_delay": 1500,
        \\          "export_timeout": 12000,
        \\          "max_queue_size": 1024,
        \\          "max_export_batch_size": 256,
        \\          "exporter": {
        \\            "otlp_http": {
        \\              "endpoint": "https://collector.example.com:4318/v1/traces",
        \\              "encoding": "json",
        \\              "compression": "gzip",
        \\              "timeout": 8000,
        \\              "headers": [{ "name": "api-key", "value": "${OTLP_KEY}" }],
        \\              "headers_list": "x-env=prod"
        \\            }
        \\          }
        \\        }
        \\      },
        \\      { "simple": { "exporter": { "console": {} } } }
        \\    ]
        \\  }
        \\}
    ;

    var cfg = try parseFromJson(allocator, payload, &env);
    defer cfg.deinit(allocator);

    try std.testing.expectEqualStrings("1.2", cfg.file_format);
    try std.testing.expect(!cfg.disabled);
    try std.testing.expectEqual(@as(usize, 3), cfg.resource.?.attributes.len);
    try std.testing.expectEqualStrings("checkout", cfg.resource.?.attributes[0].value.string);
    try std.testing.expectEqual(@as(i64, 3), cfg.resource.?.attributes[1].value.int);
    try std.testing.expect(cfg.resource.?.attributes[2].value.bool);

    const tp = cfg.tracer_provider.?;
    try std.testing.expectEqual(@as(f64, 0.25), tp.sampler.?.parent_based.root.trace_id_ratio_based.ratio);
    try std.testing.expectEqual(@as(usize, 2), tp.processors.len);
    try std.testing.expectEqual(@as(u64, 1500), tp.processors[0].batch.schedule_delay);
    try std.testing.expectEqual(schema.OtlpHttpEncoding.json, tp.processors[0].batch.exporter.otlp_http.encoding);
    try std.testing.expect(tp.processors[1].simple.exporter == .console);
}
