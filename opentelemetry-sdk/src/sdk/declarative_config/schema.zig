//! Parser-independent schema structs and scalar environment substitution
//! for OpenTelemetry Declarative Configuration.

const std = @import("std");

const Attribute = @import("../../attributes.zig").Attribute;
const EnvMap = std.process.Environ.Map;
const ResourceDetectors = @import("../config.zig").ResourceDetectors;
const resource_mod = @import("../resource.zig");
const otlp = @import("../../otlp.zig");

pub const ExpandedScalar = struct {
    text: []const u8,
    substituted: bool,
};

pub const ResourceConfig = struct {
    schema_url: ?[]const u8 = null,
    attributes: []const Attribute = &.{},
    attributes_list: ?[]const u8 = null,
    detectors: ?ResourceDetectors = null,

    pub fn deinit(self: *ResourceConfig, allocator: std.mem.Allocator) void {
        if (self.schema_url) |s| allocator.free(s);
        if (self.attributes.len > 0) resource_mod.freeResource(allocator, self.attributes);
        if (self.attributes_list) |s| allocator.free(s);
        self.* = .{};
    }
};

pub const HeaderEntry = struct {
    name: []const u8,
    value: []const u8,

    pub fn deinit(self: *HeaderEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }
};

pub const OtlpTlsConfig = struct {
    ca_file: ?[]const u8 = null,
    cert_file: ?[]const u8 = null,
    key_file: ?[]const u8 = null,
    insecure: ?bool = null,

    pub fn deinit(self: *OtlpTlsConfig, allocator: std.mem.Allocator) void {
        if (self.ca_file) |s| allocator.free(s);
        if (self.cert_file) |s| allocator.free(s);
        if (self.key_file) |s| allocator.free(s);
        self.* = .{};
    }
};

pub const OtlpHttpEncoding = enum {
    protobuf,
    json,
};

pub const OtlpHttpExporterConfig = struct {
    endpoint: ?[]const u8 = null,
    encoding: OtlpHttpEncoding = .protobuf,
    compression: otlp.Compression = .none,
    timeout: u64 = 10_000,
    headers: []const HeaderEntry = &.{},
    headers_list: ?[]const u8 = null,
    tls: ?OtlpTlsConfig = null,

    pub fn deinit(self: *OtlpHttpExporterConfig, allocator: std.mem.Allocator) void {
        freeOtlpFields(allocator, self.endpoint, self.headers, self.headers_list, &self.tls);
        self.* = .{};
    }
};

pub const OtlpGrpcExporterConfig = struct {
    endpoint: ?[]const u8 = null,
    compression: otlp.Compression = .none,
    timeout: u64 = 10_000,
    headers: []const HeaderEntry = &.{},
    headers_list: ?[]const u8 = null,
    tls: ?OtlpTlsConfig = null,

    pub fn deinit(self: *OtlpGrpcExporterConfig, allocator: std.mem.Allocator) void {
        freeOtlpFields(allocator, self.endpoint, self.headers, self.headers_list, &self.tls);
        self.* = .{};
    }
};

pub const SpanExporterConfig = union(enum) {
    otlp_http: OtlpHttpExporterConfig,
    otlp_grpc: OtlpGrpcExporterConfig,
    console: void,

    pub fn deinit(self: *SpanExporterConfig, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .otlp_http => |*c| c.deinit(allocator),
            .otlp_grpc => |*c| c.deinit(allocator),
            .console => {},
        }
    }
};

pub const BatchProcessorConfig = struct {
    schedule_delay: u64 = 5000,
    export_timeout: u64 = 30000,
    max_queue_size: usize = 2048,
    max_export_batch_size: usize = 512,
    exporter: SpanExporterConfig,

    pub fn deinit(self: *BatchProcessorConfig, allocator: std.mem.Allocator) void {
        self.exporter.deinit(allocator);
    }
};

pub const SimpleProcessorConfig = struct {
    exporter: SpanExporterConfig,

    pub fn deinit(self: *SimpleProcessorConfig, allocator: std.mem.Allocator) void {
        self.exporter.deinit(allocator);
    }
};

pub const SpanProcessorConfig = union(enum) {
    batch: BatchProcessorConfig,
    simple: SimpleProcessorConfig,

    pub fn deinit(self: *SpanProcessorConfig, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .batch => |*b| b.deinit(allocator),
            .simple => |*s| s.deinit(allocator),
        }
    }
};

pub const RatioSamplerConfig = struct {
    ratio: f64 = 1.0,
};

pub const SamplerRootConfig = union(enum) {
    always_on: void,
    always_off: void,
    trace_id_ratio_based: RatioSamplerConfig,
};

pub const ParentBasedSamplerConfig = struct {
    root: SamplerRootConfig = .always_on,
    remote_parent_sampled: ?SamplerRootConfig = null,
    remote_parent_not_sampled: ?SamplerRootConfig = null,
    local_parent_sampled: ?SamplerRootConfig = null,
    local_parent_not_sampled: ?SamplerRootConfig = null,
};

pub const SamplerConfig = union(enum) {
    always_on: void,
    always_off: void,
    trace_id_ratio_based: RatioSamplerConfig,
    parent_based: ParentBasedSamplerConfig,
};

pub const TracerProviderConfig = struct {
    processors: []const SpanProcessorConfig = &.{},
    sampler: ?SamplerConfig = null,

    pub fn deinit(self: *TracerProviderConfig, allocator: std.mem.Allocator) void {
        for (self.processors) |proc| {
            var mutable = proc;
            mutable.deinit(allocator);
        }
        if (self.processors.len > 0) allocator.free(self.processors);
        self.* = .{};
    }
};

pub const DeclarativeConfig = struct {
    file_format: []const u8,
    disabled: bool = false,
    resource: ?ResourceConfig = null,
    tracer_provider: ?TracerProviderConfig = null,

    pub fn deinit(self: *DeclarativeConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.file_format);
        if (self.resource) |*r| r.deinit(allocator);
        if (self.tracer_provider) |*tp| tp.deinit(allocator);
        self.* = .{ .file_format = &.{} };
    }
};

fn freeOtlpFields(
    allocator: std.mem.Allocator,
    endpoint: ?[]const u8,
    headers: []const HeaderEntry,
    headers_list: ?[]const u8,
    tls: *?OtlpTlsConfig,
) void {
    if (endpoint) |s| allocator.free(s);
    for (headers) |h| {
        var entry = h;
        entry.deinit(allocator);
    }
    if (headers.len > 0) allocator.free(headers);
    if (headers_list) |s| allocator.free(s);
    if (tls.*) |*t| t.deinit(allocator);
}

/// Expand `${VAR}`, `${env:VAR}`, `${VAR:-default}`, `${env:VAR:-default}`, and `$$`
/// in a scalar string following the OpenTelemetry Declarative Configuration specification.
pub fn expandScalar(allocator: std.mem.Allocator, input: []const u8, env_map: ?*const EnvMap) !ExpandedScalar {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var substituted = false;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] != '$') {
            try out.append(allocator, input[i]);
            i += 1;
            continue;
        }
        if (i + 1 >= input.len or input[i + 1] != '{') {
            try out.append(allocator, '$');
            i += if (i + 1 < input.len and input[i + 1] == '$') @as(usize, 2) else 1;
            continue;
        }

        const close_idx = std.mem.findScalarPos(u8, input, i + 2, '}') orelse
            return error.InvalidEnvSubstitution;
        const expr = input[i + 2 .. close_idx];
        const split_idx = std.mem.find(u8, expr, ":-");
        const raw_name = if (split_idx) |idx| expr[0..idx] else expr;
        const default_val = if (split_idx) |idx| expr[idx + 2 ..] else null;
        const var_name = if (std.mem.startsWith(u8, raw_name, "env:"))
            raw_name["env:".len..]
        else
            raw_name;

        if (!isValidEnvVarName(var_name)) return error.InvalidEnvSubstitution;

        substituted = true;
        const resolved: []const u8 = blk: {
            if (env_map) |map| {
                if (map.get(var_name)) |val| {
                    if (val.len > 0) break :blk val;
                }
            }
            break :blk default_val orelse "";
        };
        try out.appendSlice(allocator, resolved);
        i = close_idx + 1;
    }

    return .{ .text = try out.toOwnedSlice(allocator), .substituted = substituted };
}

fn isValidEnvVarName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return true;
}

test "expandScalar handles env vars, defaults, escaping, and errors" {
    const allocator = std.testing.allocator;
    var env = EnvMap.init(allocator);
    defer env.deinit();
    try env.put("SERVICE", "billing");
    try env.put("EMPTY_VAR", "");

    const cases = .{
        .{ "${SERVICE}-api", "billing-api", true },
        .{ "${env:SERVICE}", "billing", true },
        .{ "${MISSING:-fallback}", "fallback", true },
        .{ "${EMPTY_VAR:-default-val}", "default-val", true },
        .{ "cost=$$100", "cost=$100", false },
    };
    inline for (cases) |c| {
        const res = try expandScalar(allocator, c[0], &env);
        defer allocator.free(res.text);
        try std.testing.expectEqual(c[2], res.substituted);
        try std.testing.expectEqualStrings(c[1], res.text);
    }

    try std.testing.expectError(error.InvalidEnvSubstitution, expandScalar(allocator, "${UNCLOSED", &env));
    try std.testing.expectError(error.InvalidEnvSubstitution, expandScalar(allocator, "${1INVALID}", &env));
    try std.testing.expectError(error.InvalidEnvSubstitution, expandScalar(allocator, "${}", &env));
}
