import Foundation

/// Decoded `ExportMetricsPartialSuccess` from an OTLP/HTTP
/// `ExportMetricsServiceResponse` protobuf payload.
public struct OTLPPartialSuccess: Equatable, Sendable {
    public let rejectedDataPoints: Int64
    public let hasWarning: Bool

    public init(rejectedDataPoints: Int64 = 0, hasWarning: Bool = false) {
        self.rejectedDataPoints = rejectedDataPoints
        self.hasWarning = hasWarning
    }

    /// Per OTLP/HTTP spec, partial success is signaled when either
    /// `rejected_data_points > 0` or `error_message` is non-empty.
    public var hasPartialSuccess: Bool {
        rejectedDataPoints > 0 || hasWarning
    }
}

/// Zero-dependency protobuf encoder for OTLP `ExportMetricsServiceRequest`
/// (cumulative histograms, a monotonic sum, and a sidebar gauge) and decoder for
/// `ExportMetricsServiceResponse` (`partial_success`).
public enum OTLPMetricsEncoder {
    public enum DecodeError: Error, Equatable, Sendable {
        case truncated
        case varintOverflow
        case invalidTag
        case invalidRejectedDataPointCount
        case unsupportedWireType(UInt64)
        case payloadTooLarge
    }

    /// AggregationTemporality.AGGREGATION_TEMPORALITY_CUMULATIVE = 2.
    static let aggregationTemporalityCumulative: UInt64 = 2
    /// Upper bound on decoded response payload bytes.
    static let maxResponseBytes = 64 * 1024

    public static let serviceName = "primefleet"
    public static let scopeName = "primefleet.daemon_client"
    public static let rpcSystemName = "prime_agent_daemon"
    public static let rpcDurationMetricName = "rpc.client.call.duration"
    public static let phaseDurationMetricName = "primefleet.daemon.client.phase.duration"
    static let sidebarScopeName = "primefleet.sidebar"
    static let sidebarRowsMetricName = "primefleet.sidebar.rows"
    static let conversationScopeName = "primefleet.conversation"
    static let attachDurationMetricName = "primefleet.attach.phase.duration"
    static let selectionDurationMetricName = "primefleet.selection.phase.duration"
    static let slowAttachMetricName = "primefleet.attach.slow"

    /// Encodes a `DaemonRPCMetrics.Snapshot` as an OTLP binary
    /// `ExportMetricsServiceRequest`.
    public static func encode(_ snapshot: DaemonRPCMetrics.Snapshot) -> Data {
        guard !snapshot.isEmpty else { return Data() }
        var metricsPayloads: [Data] = []
        if !snapshot.rpcDataPoints.isEmpty {
            metricsPayloads.append(
                encodeHistogramMetric(
                    name: rpcDurationMetricName,
                    description: "Duration of outbound Prime Agent daemon RPC calls.",
                    unit: "s",
                    dataPoints: snapshot.rpcDataPoints,
                    startTimeUnixNano: snapshot.startTimeUnixNano,
                    timeUnixNano: snapshot.timeUnixNano,
                    explicitBounds: snapshot.explicitBounds
                )
            )
        }
        if !snapshot.phaseDataPoints.isEmpty {
            metricsPayloads.append(
                encodeHistogramMetric(
                    name: phaseDurationMetricName,
                    description: "Duration of non-RPC Prime Agent daemon client lifecycle phases.",
                    unit: "s",
                    dataPoints: snapshot.phaseDataPoints,
                    startTimeUnixNano: snapshot.startTimeUnixNano,
                    timeUnixNano: snapshot.timeUnixNano,
                    explicitBounds: snapshot.explicitBounds
                )
            )
        }

        // Resource
        var resource = ProtoWriter()
        var resourceAttributes: [(String, String)] = [
            ("service.name", serviceName),
        ]
        if let version = snapshot.serviceVersion, !version.isEmpty {
            resourceAttributes.append(("service.version", version))
        }
        resourceAttributes.sort { $0.0 < $1.0 }
        for (key, value) in resourceAttributes {
            resource.writeMessage(fieldNumber: 1, payload: encodeKeyValue(key: key, value: value))
        }

        // ResourceMetrics
        var resourceMetrics = ProtoWriter()
        resourceMetrics.writeMessage(fieldNumber: 1, payload: resource.data)
        if !metricsPayloads.isEmpty {
            resourceMetrics.writeMessage(fieldNumber: 2, payload: encodeScopeMetrics(scopeName, metricsPayloads))
        }
        if let sample = snapshot.sidebarSample {
            resourceMetrics.writeMessage(
                fieldNumber: 2, payload: encodeScopeMetrics(sidebarScopeName, [encodeSidebarGauge(sample)])
            )
        }

        var conversationMetrics: [Data] = []
        if !snapshot.attachDataPoints.isEmpty {
            conversationMetrics.append(encodeHistogramMetric(
                name: attachDurationMetricName,
                description: "Duration of root conversation attach phases.",
                unit: "s",
                dataPoints: snapshot.attachDataPoints,
                startTimeUnixNano: snapshot.startTimeUnixNano,
                timeUnixNano: snapshot.timeUnixNano,
                explicitBounds: snapshot.explicitBounds
            ))
        }
        if !snapshot.selectionDataPoints.isEmpty {
            conversationMetrics.append(encodeHistogramMetric(
                name: selectionDurationMetricName,
                description: "Duration of root conversation selection phases, labelled by initial transcript source.",
                unit: "s",
                dataPoints: snapshot.selectionDataPoints,
                startTimeUnixNano: snapshot.startTimeUnixNano,
                timeUnixNano: snapshot.timeUnixNano,
                explicitBounds: snapshot.explicitBounds
            ))
        }
        if !snapshot.slowDataPoints.isEmpty {
            conversationMetrics.append(encodeSlowAttachSum(snapshot))
        }
        if !conversationMetrics.isEmpty {
            resourceMetrics.writeMessage(
                fieldNumber: 2, payload: encodeScopeMetrics(conversationScopeName, conversationMetrics)
            )
        }

        // ExportMetricsServiceRequest
        var request = ProtoWriter()
        request.writeMessage(fieldNumber: 1, payload: resourceMetrics.data)
        return request.data
    }

    /// Decodes an OTLP `ExportMetricsServiceResponse` protobuf body.
    /// An empty body represents full success with zero rejected data points.
    public static func decodeExportResponse(_ data: Data) throws -> OTLPPartialSuccess {
        if data.isEmpty {
            return OTLPPartialSuccess()
        }
        guard data.count <= maxResponseBytes else {
            throw DecodeError.payloadTooLarge
        }
        var reader = ProtoReader(data: data)
        var rejectedDataPoints: Int64 = 0
        var hasWarning = false

        while !reader.isAtEnd {
            let (fieldNumber, wireType) = try reader.readTag()
            if fieldNumber == 1 && wireType == 2 {
                let subdata = try reader.readLengthDelimited()
                var subreader = ProtoReader(data: subdata)
                while !subreader.isAtEnd {
                    let (subField, subWire) = try subreader.readTag()
                    if subField == 1 && subWire == 0 {
                        let raw = try subreader.readVarint()
                        guard let count = Int64(exactly: raw) else { throw DecodeError.invalidRejectedDataPointCount }
                        rejectedDataPoints = count
                    } else if subField == 2 && subWire == 2 {
                        hasWarning = try !subreader.readLengthDelimited().isEmpty
                    } else {
                        try subreader.skipField(wireType: subWire)
                    }
                }
            } else {
                try reader.skipField(wireType: wireType)
            }
        }
        return OTLPPartialSuccess(
            rejectedDataPoints: rejectedDataPoints,
            hasWarning: hasWarning
        )
    }

    // MARK: - Message builders

    private static func encodeScopeMetrics(_ name: String, _ metrics: [Data]) -> Data {
        var scope = ProtoWriter()
        scope.writeString(fieldNumber: 1, value: name)
        var scopeMetrics = ProtoWriter()
        scopeMetrics.writeMessage(fieldNumber: 1, payload: scope.data)
        for metric in metrics {
            scopeMetrics.writeMessage(fieldNumber: 2, payload: metric)
        }
        return scopeMetrics.data
    }

    private static func encodeSidebarGauge(_ sample: DaemonRPCMetrics.SidebarSample) -> Data {
        var gauge = ProtoWriter()
        for tab in SidebarListKind.allCases {
            let category = switch tab {
            case .bots: "bots"
            case .sessions: "sessions"
            case .longRunning: "long_running"
            case .cron: "cron"
            }
            let counts = sample.inventory[tab]
            for (measure, count) in [
                ("total", counts.total), ("visible", counts.visible), ("online", counts.online),
                ("running", counts.running), ("unread", counts.unread),
            ] {
                // NumberDataPoint: attributes (7), observation time (3), sfixed64 as_int (6).
                var point = ProtoWriter()
                point.writeMessage(fieldNumber: 7, payload: encodeKeyValue(key: "category", value: category))
                point.writeMessage(fieldNumber: 7, payload: encodeKeyValue(key: "measure", value: measure))
                point.writeFixed64(fieldNumber: 3, value: sample.timeUnixNano)
                point.writeFixed64(fieldNumber: 6, value: UInt64(count))
                gauge.writeMessage(fieldNumber: 1, payload: point.data)
            }
        }
        var metric = ProtoWriter()
        metric.writeString(fieldNumber: 1, value: sidebarRowsMetricName)
        metric.writeString(fieldNumber: 2, value: "Current PrimeFleet sidebar rows and retained records.")
        metric.writeString(fieldNumber: 3, value: "{row}")
        metric.writeMessage(fieldNumber: 5, payload: gauge.data)
        return metric.data
    }

    private static func encodeSlowAttachSum(_ snapshot: DaemonRPCMetrics.Snapshot) -> Data {
        var sum = ProtoWriter()
        for sample in snapshot.slowDataPoints {
            // NumberDataPoint: attributes (7), start time (2), time (3), sfixed64 as_int (6).
            var point = ProtoWriter()
            for (key, value) in sample.attributes {
                point.writeMessage(fieldNumber: 7, payload: encodeKeyValue(key: key, value: value))
            }
            point.writeFixed64(fieldNumber: 2, value: snapshot.startTimeUnixNano)
            point.writeFixed64(fieldNumber: 3, value: snapshot.timeUnixNano)
            point.writeFixed64(fieldNumber: 6, value: UInt64(bitPattern: sample.count))
            sum.writeMessage(fieldNumber: 1, payload: point.data)
        }
        sum.writeVarint(fieldNumber: 2, value: aggregationTemporalityCumulative)
        sum.writeVarint(fieldNumber: 3, value: 1) // is_monotonic

        var metric = ProtoWriter()
        metric.writeString(fieldNumber: 1, value: slowAttachMetricName)
        metric.writeString(fieldNumber: 2, value: "Attempts still in progress at five seconds.")
        metric.writeString(fieldNumber: 3, value: "{attempt}")
        metric.writeMessage(fieldNumber: 7, payload: sum.data)
        return metric.data
    }

    private static func encodeHistogramMetric<Point: OTLPHistogramPoint>(
        name: String,
        description: String,
        unit: String,
        dataPoints: [Point],
        startTimeUnixNano: UInt64,
        timeUnixNano: UInt64,
        explicitBounds: [Double]
    ) -> Data {
        var histogram = ProtoWriter()
        for point in dataPoints {
            histogram.writeMessage(
                fieldNumber: 1,
                payload: encodeHistogramDataPoint(
                    point,
                    startTimeUnixNano: startTimeUnixNano,
                    timeUnixNano: timeUnixNano,
                    explicitBounds: explicitBounds
                )
            )
        }
        histogram.writeVarint(fieldNumber: 2, value: aggregationTemporalityCumulative)

        var metric = ProtoWriter()
        metric.writeString(fieldNumber: 1, value: name)
        if !description.isEmpty {
            metric.writeString(fieldNumber: 2, value: description)
        }
        metric.writeString(fieldNumber: 3, value: unit)
        metric.writeMessage(fieldNumber: 9, payload: histogram.data)
        return metric.data
    }

    private static func encodeHistogramDataPoint(
        _ point: some OTLPHistogramPoint,
        startTimeUnixNano: UInt64,
        timeUnixNano: UInt64,
        explicitBounds: [Double]
    ) -> Data {
        var writer = ProtoWriter()
        // Field 9: repeated KeyValue attributes (deterministically sorted by key).
        for (key, value) in point.attributes {
            writer.writeMessage(fieldNumber: 9, payload: encodeKeyValue(key: key, value: value))
        }
        // Field 2: fixed64 start_time_unix_nano
        writer.writeFixed64(fieldNumber: 2, value: startTimeUnixNano)
        // Field 3: fixed64 time_unix_nano
        writer.writeFixed64(fieldNumber: 3, value: timeUnixNano)
        // Field 4: fixed64 count
        writer.writeFixed64(fieldNumber: 4, value: point.count)
        // Field 5: optional double sum (always encoded for observed series)
        writer.writeDouble(fieldNumber: 5, value: point.sumSeconds)
        // Field 6: repeated fixed64 bucket_counts [packed]
        writer.writePackedFixed64(fieldNumber: 6, values: point.bucketCounts)
        // Field 7: repeated double explicit_bounds [packed]
        writer.writePackedDouble(fieldNumber: 7, values: explicitBounds)
        return writer.data
    }

    private static func encodeKeyValue(key: String, value: String) -> Data {
        var anyValue = ProtoWriter()
        // Field 1: string string_value (inside oneof, always write even if empty)
        anyValue.writeString(fieldNumber: 1, value: value)

        var kv = ProtoWriter()
        kv.writeString(fieldNumber: 1, value: key)
        kv.writeMessage(fieldNumber: 2, payload: anyValue.data)
        return kv.data
    }

    // MARK: - Low-level protobuf wire writer / reader

    private struct ProtoWriter {
        var data = Data()

        mutating func writeTag(fieldNumber: UInt64, wireType: UInt64) {
            appendRawVarint((fieldNumber << 3) | wireType)
        }

        mutating func writeVarint(fieldNumber: UInt64, value: UInt64) {
            writeTag(fieldNumber: fieldNumber, wireType: 0)
            appendRawVarint(value)
        }

        mutating func writeFixed64(fieldNumber: UInt64, value: UInt64) {
            writeTag(fieldNumber: fieldNumber, wireType: 1)
            appendLittleEndianUInt64(value)
        }

        mutating func writeDouble(fieldNumber: UInt64, value: Double) {
            writeTag(fieldNumber: fieldNumber, wireType: 1)
            appendLittleEndianUInt64(value.bitPattern)
        }

        mutating func writeString(fieldNumber: UInt64, value: String) {
            let utf8 = Data(value.utf8)
            writeTag(fieldNumber: fieldNumber, wireType: 2)
            appendRawVarint(UInt64(utf8.count))
            data.append(utf8)
        }

        mutating func writeMessage(fieldNumber: UInt64, payload: Data) {
            writeTag(fieldNumber: fieldNumber, wireType: 2)
            appendRawVarint(UInt64(payload.count))
            data.append(payload)
        }

        mutating func writePackedFixed64(fieldNumber: UInt64, values: [UInt64]) {
            guard !values.isEmpty else { return }
            writeTag(fieldNumber: fieldNumber, wireType: 2)
            appendRawVarint(UInt64(values.count * 8))
            for v in values {
                appendLittleEndianUInt64(v)
            }
        }

        mutating func writePackedDouble(fieldNumber: UInt64, values: [Double]) {
            guard !values.isEmpty else { return }
            writeTag(fieldNumber: fieldNumber, wireType: 2)
            appendRawVarint(UInt64(values.count * 8))
            for v in values {
                appendLittleEndianUInt64(v.bitPattern)
            }
        }

        private mutating func appendRawVarint(_ value: UInt64) {
            var v = value
            while v >= 0x80 {
                data.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
            data.append(UInt8(v))
        }

        private mutating func appendLittleEndianUInt64(_ value: UInt64) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { bytes in
                data.append(contentsOf: bytes)
            }
        }
    }

    private struct ProtoReader {
        private let bytes: [UInt8]
        private var offset: Int = 0

        init(data: Data) {
            self.bytes = Array(data)
        }

        var isAtEnd: Bool { offset >= bytes.count }

        mutating func readTag() throws -> (fieldNumber: UInt64, wireType: UInt64) {
            let tag = try readVarint()
            let fieldNumber = tag >> 3
            let wireType = tag & 0x07
            guard fieldNumber > 0 else {
                throw DecodeError.invalidTag
            }
            return (fieldNumber, wireType)
        }

        mutating func readVarint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            for _ in 0..<10 {
                guard offset < bytes.count else {
                    throw DecodeError.truncated
                }
                let byte = bytes[offset]
                offset += 1
                if shift == 63 && byte > 1 {
                    throw DecodeError.varintOverflow
                }
                result |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 {
                    return result
                }
                shift += 7
            }
            throw DecodeError.varintOverflow
        }

        mutating func readLengthDelimited() throws -> Data {
            let length64 = try readVarint()
            guard length64 <= UInt64(bytes.count - offset) else {
                throw DecodeError.truncated
            }
            let length = Int(length64)
            let slice = bytes[offset..<(offset + length)]
            offset += length
            return Data(slice)
        }

        mutating func skipField(wireType: UInt64) throws {
            switch wireType {
            case 0:
                _ = try readVarint()
            case 1:
                guard bytes.count - offset >= 8 else { throw DecodeError.truncated }
                offset += 8
            case 2:
                _ = try readLengthDelimited()
            case 5:
                guard bytes.count - offset >= 4 else { throw DecodeError.truncated }
                offset += 4
            default:
                throw DecodeError.unsupportedWireType(wireType)
            }
        }
    }
}
