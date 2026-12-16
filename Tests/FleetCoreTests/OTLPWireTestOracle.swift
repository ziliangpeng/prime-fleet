import Foundation
import Testing

// Test-only reader for OTLP's published protobuf field numbers. It does not
// import FleetCore, so mistakes in the production writer cannot define the oracle.
private struct WireMessage {
    enum Value {
        case varint(UInt64)
        case fixed64(UInt64)
        case bytes(Data)
    }
    enum InvalidWire: Error { case invalidField }

    let fields: [Int: [Value]]

    init(_ data: Data) throws {
        var tail = data[...]
        func readVarint() throws -> UInt64 {
            var result: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard let byte = tail.popFirst(), shift < 63 || byte <= 1 else { throw InvalidWire.invalidField }
                result |= UInt64(byte & 127) << shift
                if byte < 128 { return result }
            }
            throw InvalidWire.invalidField
        }
        var fields: [Int: [Value]] = [:]
        while !tail.isEmpty {
            let tag = try readVarint()
            guard tag >> 3 > 0 else { throw InvalidWire.invalidField }
            let value: Value
            switch tag & 7 {
            case 0: value = .varint(try readVarint())
            case 1:
                guard tail.count >= 8 else { throw InvalidWire.invalidField }
                value = .fixed64(Self.fixed64(tail.prefix(8)))
                tail = tail.dropFirst(8)
            case 2:
                let length = try readVarint()
                guard length <= tail.count else { throw InvalidWire.invalidField }
                value = .bytes(Data(tail.prefix(Int(length))))
                tail = tail.dropFirst(Int(length))
            default: throw InvalidWire.invalidField
            }
            fields[Int(tag >> 3), default: []].append(value)
        }
        self.fields = fields
    }

    func embedded(_ field: Int) throws -> [WireMessage] {
        try (fields[field] ?? []).map {
            guard case let .bytes(bytes) = $0 else { throw InvalidWire.invalidField }
            return try WireMessage(bytes)
        }
    }

    func bytes(_ field: Int) throws -> Data {
        guard let values = fields[field], values.count == 1, case let .bytes(bytes) = values[0] else {
            throw InvalidWire.invalidField
        }
        return bytes
    }

    func text(_ field: Int) throws -> String {
        try #require(String(data: bytes(field), encoding: .utf8))
    }

    func integer(_ field: Int) throws -> UInt64 {
        guard let values = fields[field], values.count == 1, case let .varint(n) = values[0] else {
            throw InvalidWire.invalidField
        }
        return n
    }

    func word(_ field: Int) throws -> UInt64 {
        guard let values = fields[field], values.count == 1, case let .fixed64(n) = values[0] else {
            throw InvalidWire.invalidField
        }
        return n
    }

    func packedWords(_ field: Int) throws -> [UInt64] {
        let raw = try bytes(field)
        guard raw.count % 8 == 0 else { throw InvalidWire.invalidField }
        return stride(from: 0, to: raw.count, by: 8).map { start in
            Self.fixed64(raw[start..<(start + 8)])
        }
    }

    private static func fixed64(_ bytes: Data) -> UInt64 {
        bytes.enumerated().reduce(0) { $0 | (UInt64($1.element) << (8 * $1.offset)) }
    }

    func attributes(_ field: Int) throws -> [String: String] {
        var result: [String: String] = [:]
        for attribute in try embedded(field) {
            #expect(Set(attribute.fields.keys) == [1, 2])
            let key = try attribute.text(1)
            let value = try #require(attribute.embedded(2).only)
            #expect(Set(value.fields.keys) == [1])
            #expect(result.updateValue(try value.text(1), forKey: key) == nil)
        }
        return result
    }
}

private extension Array {
    var only: Element? { count == 1 ? self[0] : nil }
}

/// Validate the relevant ResourceMetrics / ScopeMetrics / Metric / data point
/// structures with no production parser or metric constants.
func checkOTLP(
    _ body: Data, gauge: Bool, histograms: Set<String>, gaugeTime: UInt64? = nil, expectZeros: Bool = false
) throws {
    let request = try WireMessage(body)
    #expect(Set(request.fields.keys) == [1])
    let group = try #require(request.embedded(1).only)
    #expect(Set(group.fields.keys) == [1, 2])
    let resource = try #require(group.embedded(1).only)
    #expect(Set(resource.fields.keys) == [1])
    let resourceLabels = try resource.attributes(1)
    #expect(Set(resourceLabels.keys).isSubset(of: ["service.name", "service.version"]))
    #expect(resourceLabels["service.name"] == "primefleet")

    let scopes = try group.embedded(2)
    #expect(scopes.count == (gauge ? 1 : 0) + (histograms.isEmpty ? 0 : 1))
    var seen = Set<String>()
    var gaugePoints = Set<[String: String]>()
    for scope in scopes {
        #expect(Set(scope.fields.keys) == [1, 2])
        let scopeInfo = try #require(scope.embedded(1).only)
        #expect(Set(scopeInfo.fields.keys) == [1])
        let scopeName = try scopeInfo.text(1)
        for metric in try scope.embedded(2) {
            let name = try metric.text(1)
            #expect(seen.insert(name).inserted)
            if name == "primefleet.sidebar.rows" {
                #expect(scopeName == "primefleet.sidebar")
                #expect(Set(metric.fields.keys) == [1, 2, 3, 5])
                #expect(try metric.text(3) == "{row}")
                let metricGauge = try #require(metric.embedded(5).only)
                #expect(Set(metricGauge.fields.keys) == [1])
                for point in try metricGauge.embedded(1) {
                    #expect(Set(point.fields.keys) == [3, 6, 7])
                    let labels = try point.attributes(7)
                    #expect(gaugePoints.insert(labels).inserted)
                    let time = try point.word(3)
                    #expect(time > 0)
                    if let gaugeTime { #expect(time == gaugeTime) }
                    let count = try point.word(6)
                    if expectZeros { #expect(count == 0) }
                }
            } else {
                #expect(scopeName == "primefleet.daemon_client")
                #expect(Set(metric.fields.keys) == [1, 2, 3, 9])
                #expect(try metric.text(3) == "s")
                let histogram = try #require(metric.embedded(9).only)
                #expect(Set(histogram.fields.keys) == [1, 2])
                #expect(try histogram.integer(2) == 2) // cumulative
                let points = try histogram.embedded(1)
                #expect(!points.isEmpty)
                for point in points {
                    #expect(Set(point.fields.keys) == [2, 3, 4, 5, 6, 7, 9])
                    let start = try point.word(2)
                    #expect(start > 0)
                    #expect(try point.word(3) >= start)
                    let bounds = try point.packedWords(7).map(Double.init(bitPattern:))
                    #expect(bounds == [0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05,
                                       0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60])
                    let buckets = try point.packedWords(6)
                    #expect(buckets.count == bounds.count + 1)
                    #expect(try point.word(4) == buckets.reduce(0, +))
                    #expect(try Double(bitPattern: point.word(5)) >= 0)
                    let keys = Set(try point.attributes(9).keys).subtracting(["error.type"])
                    #expect(keys == (name == "rpc.client.call.duration"
                        ? ["rpc.system.name", "rpc.method"]
                        : ["primefleet.daemon.operation", "primefleet.daemon.phase"]))
                }
            }
        }
    }
    let expectedNames = gauge ? histograms.union(["primefleet.sidebar.rows"]) : histograms
    #expect(seen == expectedNames)
    let expectedGaugePoints = Set(["bots", "sessions", "long_running", "cron"].flatMap { category in
        ["total", "visible", "online", "running", "unread"].map { ["category": category, "measure": $0] }
    })
    #expect(gaugePoints == (gauge ? expectedGaugePoints : []))
}
