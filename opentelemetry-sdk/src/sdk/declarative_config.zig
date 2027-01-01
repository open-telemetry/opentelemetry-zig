//! OpenTelemetry Declarative Configuration SDK Builder (Phase 1: JSON).
//!
//! Instantiates an isolated `ConfiguredSdk` (`TracerProvider`, processors, and
//! exporters) from the parser-independent schema in `declarative_config/schema.zig`.

const std = @import("std");

const log = std.log.scoped(.declarative_config);

const Attribute = @import("../attributes.zig").Attribute;
const EnvMap = std.process.Environ.Map;
const resource_mod = @import("resource.zig");

const otlp = @import("../otlp.zig");
const trace_sdk = @import("trace.zig");
const TracerProvider = trace_sdk.TracerProvider;
const SpanProcessor = trace_sdk.SpanProcessor;
const SimpleProcessor = trace_sdk.SimpleProcessor;
const BatchingProcessor = trace_sdk.BatchingProcessor;
const SpanExporter = trace_sdk.SpanExporter;
const StdOutExporter = trace_sdk.StdOutExporter;
const OTLPExporter = trace_sdk.OTLPExporter;
const IDGenerator = trace_sdk.IDGenerator;
const RandomIDGenerator = trace_sdk.RandomIDGenerator;
const Sampler = trace_sdk.Sampler;

pub const schema = @import("declarative_config/schema.zig");
pub const json = @import("declarative_config/json.zig");

pub const DeclarativeConfig = schema.DeclarativeConfig;
pub const ParseError = json.ParseError;
pub const expandScalar = schema.expandScalar;
pub const parseFromJson = json.parseFromJson;
pub const parseFromJsonValue = json.parseFromJsonValue;

pub const CreateError = error{
    UnsupportedSampler,
    InvalidResourceAttributes,
    TracerProviderShutdown,
} || otlp.ConfigError || std.mem.Allocator.Error || std.Io.Cancelable || std.Io.ConcurrentError;

const ConsoleExporterState = struct {
    buffer: [4096]u8 = undefined,
    writer: std.Io.File.Writer = undefined,
    exporter: StdOutExporter = undefined,
};

const ManagedExporter = union(enum) {
    otlp: struct {
        exporter: *OTLPExporter,
        config: *otlp.ConfigOptions,
        ca_file: ?[]const u8 = null,
        cert_file: ?[]const u8 = null,
        key_file: ?[]const u8 = null,
    },
    console: *ConsoleExporterState,

    fn asSpanExporter(self: ManagedExporter) SpanExporter {
        return switch (self) {
            .otlp => |o| o.exporter.asSpanExporter(),
            .console => |c| c.exporter.asSpanExporter(),
        };
    }

    fn deinit(self: *ManagedExporter, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .otlp => |o| {
                o.exporter.deinit();
                o.config.deinit();
                if (o.ca_file) |s| allocator.free(s);
                if (o.cert_file) |s| allocator.free(s);
                if (o.key_file) |s| allocator.free(s);
            },
            .console => |c| allocator.destroy(c),
        }
    }
};

const ManagedProcessor = union(enum) {
    batch: *BatchingProcessor,
    simple: *SimpleProcessor,

    fn asSpanProcessor(self: ManagedProcessor) SpanProcessor {
        return switch (self) {
            .batch => |b| b.asSpanProcessor(),
            .simple => |s| s.asSpanProcessor(),
        };
    }

    fn shutdown(self: ManagedProcessor) void {
        self.asSpanProcessor().shutdown() catch |err| {
            log.err("Failed to shutdown span processor: {}", .{err});
        };
    }

    fn deinit(self: *ManagedProcessor, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .batch => |b| b.deinit(),
            .simple => |s| allocator.destroy(s),
        }
    }
};

/// Owns all SDK providers, processors, and exporters instantiated from a `DeclarativeConfig`.
pub const ConfiguredSdk = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    prng: std.Random.DefaultPrng,
    resource: ?[]const Attribute = null,
    tracer_provider: ?*TracerProvider = null,
    processors: std.ArrayListUnmanaged(ManagedProcessor) = .empty,
    exporters: std.ArrayListUnmanaged(ManagedExporter) = .empty,

    pub fn getTracerProvider(self: *const ConfiguredSdk) ?*TracerProvider {
        return self.tracer_provider;
    }

    pub fn forceFlush(self: *ConfiguredSdk) !void {
        if (self.tracer_provider) |tp| try tp.forceFlush();
    }

    pub fn shutdown(self: *ConfiguredSdk) void {
        if (self.tracer_provider) |tp| tp.shutdown();
        for (self.processors.items) |proc| proc.shutdown();
    }

    pub fn deinit(self: *ConfiguredSdk) void {
        self.shutdown();

        if (self.tracer_provider) |tp| {
            tp.deinit();
            self.tracer_provider = null;
        }
        for (self.processors.items) |*proc| proc.deinit(self.allocator);
        self.processors.deinit(self.allocator);

        for (self.exporters.items) |*exp| exp.deinit(self.allocator);
        self.exporters.deinit(self.allocator);

        if (self.resource) |res| {
            resource_mod.freeResource(self.allocator, res);
            self.resource = null;
        }
        self.allocator.destroy(self);
    }
};

/// Parse JSON declarative configuration and instantiate the configured SDK in one step.
pub fn createFromJson(
    allocator: std.mem.Allocator,
    io: std.Io,
    json_bytes: []const u8,
    env_map: ?*const EnvMap,
) !*ConfiguredSdk {
    var cfg = try parseFromJson(allocator, json_bytes, env_map);
    defer cfg.deinit(allocator);
    return try create(allocator, io, &cfg);
}

/// Instantiate a `ConfiguredSdk` from a validated `DeclarativeConfig`.
/// Caller owns the returned `ConfiguredSdk` and must call `deinit()`.
pub fn create(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: *const DeclarativeConfig,
) CreateError!*ConfiguredSdk {
    const sdk = try allocator.create(ConfiguredSdk);
    sdk.* = .{
        .allocator = allocator,
        .io = io,
        .prng = std.Random.DefaultPrng.init(@as(u64, @truncate(@as(u96, @bitCast(std.Io.Clock.real.now(io).nanoseconds))))),
    };
    errdefer sdk.deinit();

    sdk.resource = if (config.resource) |res_cfg| try buildResource(allocator, res_cfg) else null;

    if (config.tracer_provider) |tp_cfg| {
        const sampler = if (tp_cfg.sampler) |s| try buildSampler(s) else Sampler.default();
        const tp = try TracerProvider.initWithOptions(allocator, io, .{
            .id_generator = .{ .Random = RandomIDGenerator.init(sdk.prng.random()) },
            .resource = sdk.resource,
            .sampler = sampler,
            .sdk_disabled = config.disabled,
            .config = null,
        });
        sdk.tracer_provider = tp;

        if (!config.disabled) {
            for (tp_cfg.processors) |proc_cfg| {
                try sdk.exporters.ensureUnusedCapacity(allocator, 1);
                try sdk.processors.ensureUnusedCapacity(allocator, 1);

                const exporter_cfg = switch (proc_cfg) {
                    .batch => |b| b.exporter,
                    .simple => |s| s.exporter,
                };
                var managed_exp = try buildExporter(allocator, io, exporter_cfg);
                var exp_transferred = false;
                errdefer if (!exp_transferred) managed_exp.deinit(allocator);

                var managed_proc = try buildProcessor(allocator, io, managed_exp.asSpanExporter(), proc_cfg);
                var proc_transferred = false;
                errdefer if (!proc_transferred) {
                    managed_proc.shutdown();
                    managed_proc.deinit(allocator);
                };

                try tp.addSpanProcessor(managed_proc.asSpanProcessor());
                sdk.exporters.appendAssumeCapacity(managed_exp);
                exp_transferred = true;
                sdk.processors.appendAssumeCapacity(managed_proc);
                proc_transferred = true;
            }
        }
    }

    return sdk;
}

fn buildResource(allocator: std.mem.Allocator, cfg: schema.ResourceConfig) CreateError!?[]Attribute {
    var attrs: std.ArrayList(Attribute) = .empty;
    errdefer {
        for (attrs.items) |attr| {
            allocator.free(attr.key);
            if (attr.value == .string) allocator.free(attr.value.string);
        }
        attrs.deinit(allocator);
    }

    try attrs.ensureTotalCapacity(allocator, cfg.attributes.len);
    for (cfg.attributes) |attr| {
        if (!resource_mod.containsAttributeKey(attrs.items, attr.key)) {
            attrs.appendAssumeCapacity(try Attribute.dupe(allocator, attr));
        }
    }

    if (cfg.attributes_list) |list_str| {
        if (!resource_mod.validResourceAttributes(list_str)) return error.InvalidResourceAttributes;
        var parsed_list: std.ArrayList(Attribute) = .empty;
        defer {
            for (parsed_list.items) |attr| {
                allocator.free(attr.key);
                if (attr.value == .string) allocator.free(attr.value.string);
            }
            parsed_list.deinit(allocator);
        }
        try resource_mod.parseResourceAttributes(allocator, list_str, &parsed_list, false);
        try attrs.ensureUnusedCapacity(allocator, parsed_list.items.len);
        for (parsed_list.items) |attr| {
            if (!resource_mod.containsAttributeKey(attrs.items, attr.key)) {
                attrs.appendAssumeCapacity(try Attribute.dupe(allocator, attr));
            }
        }
    }

    if (cfg.detectors) |detectors| {
        try resource_mod.appendDetectedAttributes(allocator, detectors, &attrs);
    }

    if (attrs.items.len == 0) {
        attrs.deinit(allocator);
        return null;
    }
    return try attrs.toOwnedSlice(allocator);
}

fn buildSampler(cfg: schema.SamplerConfig) CreateError!Sampler {
    return switch (cfg) {
        .always_on => .always_on,
        .always_off => .always_off,
        .trace_id_ratio_based => |r| .{ .trace_id_ratio = .{ .ratio = r.ratio } },
        .parent_based => |pb| blk: {
            if (pb.remote_parent_sampled) |r| if (r != .always_on) return error.UnsupportedSampler;
            if (pb.local_parent_sampled) |r| if (r != .always_on) return error.UnsupportedSampler;
            if (pb.remote_parent_not_sampled) |r| if (r != .always_off) return error.UnsupportedSampler;
            if (pb.local_parent_not_sampled) |r| if (r != .always_off) return error.UnsupportedSampler;
            const root: Sampler.Root = switch (pb.root) {
                .always_on => .always_on,
                .always_off => .always_off,
                .trace_id_ratio_based => |r| .{ .trace_id_ratio = .{ .ratio = r.ratio } },
            };
            break :blk .{ .parent_based = .{ .root = root } };
        },
    };
}

fn buildExporter(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: schema.SpanExporterConfig,
) CreateError!ManagedExporter {
    return switch (cfg) {
        .console => blk: {
            const state = try allocator.create(ConsoleExporterState);
            state.* = .{};
            state.writer = std.Io.File.stdout().writer(io, &state.buffer);
            state.exporter = StdOutExporter.init(&state.writer.interface);
            break :blk .{ .console = state };
        },
        .otlp_http => |c| try buildOtlpExporter(
            allocator,
            io,
            c,
            if (c.encoding == .json) .http_json else .http_protobuf,
            "http://localhost:4318/v1/traces",
            true,
        ),
        .otlp_grpc => |c| try buildOtlpExporter(
            allocator,
            io,
            c,
            .grpc,
            "http://localhost:4317",
            false,
        ),
    };
}

fn buildOtlpExporter(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: anytype,
    protocol: otlp.Protocol,
    default_endpoint: []const u8,
    set_signal_url: bool,
) CreateError!ManagedExporter {
    var opt = try allocator.create(otlp.ConfigOptions);
    opt.* = .{ .allocator = allocator };
    var opt_owned = false;
    errdefer if (!opt_owned) opt.deinit();

    const endpoint = cfg.endpoint orelse default_endpoint;
    try opt.setEndpointFromUrl(endpoint);
    if (set_signal_url) {
        try opt.custom_signal_urls.ensureUnusedCapacity(allocator, 1);
        const owned_signal_url = try allocator.dupe(u8, endpoint);
        if (opt.custom_signal_urls.fetchPutAssumeCapacity(.traces, owned_signal_url)) |old| {
            allocator.free(old.value);
        }
    }

    opt.protocol = protocol;
    opt.compression = cfg.compression;
    opt.timeout_sec = if (cfg.timeout == 0) 0 else @max(@as(u64, 1), (cfg.timeout + 999) / 1000);

    var ca_file: ?[]const u8 = null;
    var cert_file: ?[]const u8 = null;
    var key_file: ?[]const u8 = null;
    errdefer {
        if (ca_file) |s| allocator.free(s);
        if (cert_file) |s| allocator.free(s);
        if (key_file) |s| allocator.free(s);
    }

    if (cfg.tls) |tls_cfg| {
        opt.insecure = tls_cfg.insecure;
        if (tls_cfg.ca_file != null or tls_cfg.cert_file != null or tls_cfg.key_file != null) {
            if (tls_cfg.ca_file) |s| ca_file = try allocator.dupe(u8, s);
            if (tls_cfg.cert_file) |s| cert_file = try allocator.dupe(u8, s);
            if (tls_cfg.key_file) |s| key_file = try allocator.dupe(u8, s);
            opt.tls_opts = .{
                .certificate_file = ca_file,
                .client_certificate_file = cert_file,
                .client_private_key_file = key_file,
            };
        }
    }

    try applyCombinedHeaders(allocator, opt, cfg.headers, cfg.headers_list);
    try opt.validate();

    const exp = try OTLPExporter.init(allocator, io, opt);
    opt_owned = true;
    return .{ .otlp = .{
        .exporter = exp,
        .config = opt,
        .ca_file = ca_file,
        .cert_file = cert_file,
        .key_file = key_file,
    } };
}

fn applyCombinedHeaders(
    allocator: std.mem.Allocator,
    opt: *otlp.ConfigOptions,
    headers: []const schema.HeaderEntry,
    headers_list: ?[]const u8,
) CreateError!void {
    if (headers.len == 0 and headers_list == null) return;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    if (headers_list) |list_str| {
        const trimmed = std.mem.trim(u8, list_str, " ");
        if (trimmed.len > 0) try buf.appendSlice(allocator, trimmed);
    }

    for (headers) |h| {
        if (std.mem.findScalar(u8, h.name, ',') != null or std.mem.findScalar(u8, h.value, ',') != null) {
            return otlp.ConfigError.InvalidHeadersSyntax;
        }
        if (buf.items.len > 0) try buf.append(allocator, ',');
        try buf.appendSlice(allocator, h.name);
        try buf.append(allocator, '=');
        try buf.appendSlice(allocator, h.value);
    }

    try opt.setHeaders(buf.items);
}

fn buildProcessor(
    allocator: std.mem.Allocator,
    io: std.Io,
    exporter: SpanExporter,
    cfg: schema.SpanProcessorConfig,
) !ManagedProcessor {
    return switch (cfg) {
        .batch => |b| .{ .batch = try BatchingProcessor.init(allocator, io, exporter, .{
            .max_queue_size = b.max_queue_size,
            .scheduled_delay_millis = b.schedule_delay,
            .export_timeout_millis = b.export_timeout,
            .max_export_batch_size = b.max_export_batch_size,
        }) },
        .simple => .{ .simple = blk: {
            const sp = try allocator.create(SimpleProcessor);
            sp.* = SimpleProcessor.init(allocator, io, exporter);
            break :blk sp;
        } },
    };
}

test {
    _ = schema;
    _ = json;
}

test "createFromJson instantiates TracerProvider isolated from global Configuration singleton" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Configuration = @import("config.zig").Configuration;

    var global_env = EnvMap.init(allocator);
    defer global_env.deinit();
    try global_env.put("OTEL_SDK_DISABLED", "true");
    try global_env.put("OTEL_SERVICE_NAME", "env-service");
    const global_cfg = try Configuration.init(allocator, io, &global_env);
    Configuration.set(global_cfg);
    defer Configuration.deinitGlobal();

    const payload =
        \\{
        \\  "file_format": "1.0",
        \\  "resource": {
        \\    "attributes": [{ "name": "service.name", "value": "decl-service" }],
        \\    "attributes_list": "service.name=should-not-override,env=staging"
        \\  },
        \\  "tracer_provider": {
        \\    "sampler": {
        \\      "parent_based": { "root": { "trace_id_ratio_based": { "ratio": 1.0 } } }
        \\    },
        \\    "processors": [
        \\      {
        \\        "batch": {
        \\          "schedule_delay": 200,
        \\          "max_queue_size": 32,
        \\          "max_export_batch_size": 16,
        \\          "exporter": {
        \\            "otlp_grpc": {
        \\              "endpoint": "http://localhost:4317",
        \\              "compression": "gzip",
        \\              "timeout": 5000,
        \\              "headers": [{ "name": "x-tenant", "value": "alpha" }]
        \\            }
        \\          }
        \\        }
        \\      }
        \\    ]
        \\  }
        \\}
    ;

    const sdk = try createFromJson(allocator, io, payload, null);
    defer sdk.deinit();

    const tp = sdk.getTracerProvider().?;
    try std.testing.expect(!tp.sdk_disabled);
    try std.testing.expectEqual(@as(usize, 2), tp.resource.?.len);
    try std.testing.expectEqualStrings("service.name", tp.resource.?[0].key);
    try std.testing.expectEqualStrings("decl-service", tp.resource.?[0].value.string);
    try std.testing.expectEqualStrings("env", tp.resource.?[1].key);
    try std.testing.expectEqualStrings("staging", tp.resource.?[1].value.string);

    const otlp_opt = sdk.exporters.items[0].otlp.config;
    try std.testing.expectEqual(otlp.Protocol.grpc, otlp_opt.protocol);
    try std.testing.expectEqual(otlp.Compression.gzip, otlp_opt.compression);
    try std.testing.expectEqual(@as(u64, 5), otlp_opt.timeout_sec);
    try std.testing.expectEqualStrings("x-tenant=alpha", otlp_opt.headers.?);

    const tracer = try tp.getTracer(.{ .name = "decl-test" });
    var span = try tracer.startSpan(allocator, "op", .{});
    try std.testing.expect(span.isRecording());
    span.end(null);
    try sdk.forceFlush();
}

test "createFromJson respects disabled=true and validates TLS, console, and sampler errors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    {
        const disabled_sdk = try createFromJson(allocator, io,
            \\{"file_format":"1.0","disabled":true,"tracer_provider":{"processors":[{"simple":{"exporter":{"console":{}}}}]}}
        , null);
        defer disabled_sdk.deinit();
        const tp = disabled_sdk.getTracerProvider().?;
        try std.testing.expect(tp.sdk_disabled);
        try std.testing.expectEqual(@as(usize, 0), disabled_sdk.processors.items.len);
        const tracer = try tp.getTracer(.{ .name = "disabled-test" });
        var span = try tracer.startSpan(allocator, "noop", .{});
        span.end(null);
    }

    {
        var cfg = try parseFromJson(allocator,
            \\{"file_format":"1.0","tracer_provider":{"sampler":{"parent_based":{"root":{"always_on":{}},"remote_parent_sampled":{"always_off":{}}}}}}
        , null);
        defer cfg.deinit(allocator);
        try std.testing.expectError(error.UnsupportedSampler, create(allocator, io, &cfg));
    }

    const tls_json =
        \\{
        \\  "file_format": "1.0",
        \\  "tracer_provider": {
        \\    "sampler": { "always_off": {} },
        \\    "processors": [
        \\      {
        \\        "simple": {
        \\          "exporter": {
        \\            "otlp_http": {
        \\              "endpoint": "https://otel.example.com/custom/traces",
        \\              "encoding": "protobuf",
        \\              "tls": {
        \\                "ca_file": "/etc/ssl/ca.pem",
        \\                "cert_file": "/etc/ssl/cert.pem",
        \\                "key_file": "/etc/ssl/key.pem",
        \\                "insecure": false
        \\              }
        \\            }
        \\          }
        \\        }
        \\      },
        \\      { "simple": { "exporter": { "console": null } } }
        \\    ]
        \\  }
        \\}
    ;
    const sdk = try createFromJson(allocator, io, tls_json, null);
    defer sdk.deinit();

    const tracer = try sdk.getTracerProvider().?.getTracer(.{ .name = "always-off-test" });
    var span = try tracer.startSpan(allocator, "dropped-span", .{});
    try std.testing.expect(!span.isRecording());
    span.end(null);

    try std.testing.expectEqual(@as(usize, 2), sdk.exporters.items.len);
    const http_opt = sdk.exporters.items[0].otlp.config;
    try std.testing.expectEqual(otlp.Protocol.http_protobuf, http_opt.protocol);
    try std.testing.expectEqualStrings("https://otel.example.com/custom/traces", http_opt.custom_signal_urls.get(.traces).?);
    try std.testing.expectEqualStrings("/etc/ssl/ca.pem", http_opt.tls_opts.?.certificate_file.?);
    try std.testing.expect(sdk.exporters.items[1] == .console);
}

test "parseFromJson and createFromJson handle allocation failures cleanly without leaks" {
    const io = std.testing.io;
    const simple_payload =
        \\{
        \\  "file_format": "1.0",
        \\  "resource": {
        \\    "attributes": [{ "name": "service.name", "value": "oom-test" }],
        \\    "attributes_list": "env=dev",
        \\    "detection/development": { "detectors": [{ "os": {} }] }
        \\  },
        \\  "tracer_provider": {
        \\    "sampler": { "always_on": {} },
        \\    "processors": [
        \\      {
        \\        "simple": {
        \\          "exporter": {
        \\            "otlp_http": {
        \\              "endpoint": "http://localhost:4318/v1/traces",
        \\              "headers": [{ "name": "x-test", "value": "1" }],
        \\              "tls": { "ca_file": "/ca.pem" }
        \\            }
        \\          }
        \\        }
        \\      }
        \\    ]
        \\  }
        \\}
    ;

    const SimpleTest = struct {
        fn run(alloc: std.mem.Allocator, test_io: std.Io, doc: []const u8) !void {
            const sdk = try createFromJson(alloc, test_io, doc, null);
            sdk.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, SimpleTest.run, .{ io, simple_payload });

    // Exercise BatchingProcessor OOM path without assuming deterministic background-thread alloc count.
    const batch_payload =
        \\{
        \\  "file_format": "1.0",
        \\  "tracer_provider": {
        \\    "processors": [
        \\      {
        \\        "batch": {
        \\          "max_queue_size": 8,
        \\          "max_export_batch_size": 4,
        \\          "exporter": { "console": {} }
        \\        }
        \\      }
        \\    ]
        \\  }
        \\}
    ;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var fail_offset: usize = 0;
    while (true) : (fail_offset += 1) {
        failing.has_induced_failure = false;
        failing.fail_index = failing.alloc_index + fail_offset;
        const res = createFromJson(failing.allocator(), io, batch_payload, null);
        failing.fail_index = std.math.maxInt(usize);
        if (!failing.has_induced_failure) {
            const sdk = try res;
            sdk.deinit();
            break;
        }
        try std.testing.expectError(error.OutOfMemory, res);
    }
}
