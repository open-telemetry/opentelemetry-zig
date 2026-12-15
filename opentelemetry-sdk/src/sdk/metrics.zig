//! OpenTelemetry Metrics SDK.

pub const MeterProvider = @import("../api/metrics/meter.zig").MeterProvider;
pub const Kind = @import("../api/metrics/instrument.zig").Kind;
pub const MetricReader = @import("metrics/reader.zig").MetricReader;
pub const MetricExporter = @import("metrics/exporter.zig").MetricExporter;
pub const PeriodicExportingReader = @import("metrics/exporter.zig").PeriodicExportingReader;

pub const Counter = @import("../api/metrics/instrument.zig").Counter;
pub const UpDownCounter = @import("../api/metrics/instrument.zig").Counter;
pub const Histogram = @import("../api/metrics/instrument.zig").Histogram;
pub const Gauge = @import("../api/metrics/instrument.zig").Gauge;
pub const Meter = @import("../api/metrics/meter.zig").Meter;
pub const ObservableInstrument = @import("../api/metrics/async_instrument.zig").ObservableInstrument;
pub const ObservedContext = @import("../api/metrics/async_instrument.zig").ObservedContext;
pub const ObserveMeasures = @import("../api/metrics/async_instrument.zig").ObserveMeasures;
pub const MetricObserveError = @import("../api/metrics/async_instrument.zig").MetricObserveError;
pub const MeasurementsData = @import("../api/metrics/measurement.zig").MeasurementsData;
pub const DataPoint = @import("../api/metrics/measurement.zig").DataPoint;
pub const View = @import("metrics/view.zig");

pub const InMemoryExporter = @import("metrics/exporters/in_memory.zig").InMemoryExporter;
pub const StdoutExporter = @import("metrics/exporters/stdout.zig").StdoutExporter;
pub const OTLPExporter = @import("metrics/exporters/otlp.zig").OTLPExporter;
pub const PrometheusExporter = @import("metrics/exporters/prometheus.zig").PrometheusExporter;
pub const PrometheusExporterConfig = @import("metrics/exporters/prometheus.zig").ExporterConfig;

test {
    _ = @import("metrics/exporter.zig");
    _ = @import("metrics/reader.zig");
    _ = @import("metrics/view.zig");
    _ = @import("metrics/temporality.zig");
    _ = @import("metrics/aggregation.zig");
    _ = @import("metrics/storage.zig");
    _ = @import("metrics/pipeline.zig");
}

pub const exemplar = @import("metrics/exemplar.zig");
pub const Exemplar = exemplar.Exemplar;
