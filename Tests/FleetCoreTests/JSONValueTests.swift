import Foundation
import Testing
@testable import FleetCore

@Test func decodesScalarsAndCollections() throws {
    let value = try JSONValue.fromString(
        #"{"b": true, "i": 7, "d": 1.5, "s": "x", "n": null, "a": [1, "two"], "o": {"k": "v"}}"#
    )
    #expect(value["b"]?.boolValue == true)
    #expect(value["i"]?.intValue == 7)
    #expect(value["d"]?.doubleValue == 1.5)
    #expect(value["s"]?.stringValue == "x")
    #expect(value["n"]?.isNull == true)
    #expect(value["a"]?[0]?.intValue == 1)
    #expect(value["a"]?[1]?.stringValue == "two")
    #expect(value["o"]?["k"]?.stringValue == "v")
    #expect(value.at("o", "k")?.stringValue == "v")
    #expect(value.at("missing") == nil)
}

@Test func roundTripsThroughCodable() throws {
    let original = JSONValue.object([
        "type": .string("command"),
        "count": .int(3),
        "nested": .array([.bool(false), .null]),
    ])
    let data = try JSONEncoder().encode(original)
    let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
    #expect(decoded == original)
}

extension JSONValue {
    static func fromString(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }
}
