import Foundation
import Testing
@testable import FleetCore

@Suite struct InlineMediaTests {
    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("inline-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory.standardizedFileURL)
    }

    @Test func resolvesLocalImagePaths() throws {
        try withTempDirectory { base in
            let raster = base.appendingPathComponent("chart preview.PNG")
            let svg = base.appendingPathComponent("chart.svg")
            try Data().write(to: raster)
            try Data().write(to: svg)
            let expected = LocalImageResolution.resolved(url: raster, isSVG: false)
            #expect(LocalImageResolver.resolve("  \(raster.path) ") == expected)
            #expect(LocalImageResolver.resolve(raster.absoluteString) == expected)
            #expect(LocalImageResolver.resolve("~/chart preview.PNG", homeDirectory: base.path) == expected)
            #expect(LocalImageResolver.resolve("./chart preview.PNG", relativeTo: base.path) == expected)
            #expect(LocalImageResolver.resolve("chart.svg", relativeTo: base.path) == .resolved(url: svg, isSVG: true))
            #expect(LocalImageResolver.resolve("chart.svg") == .failure(.fileNotFound))
        }
    }

    @Test func carriesWorkingDirectoryFromRosterToRootAndChild() throws {
        let root = try #require(DaemonSessionInfo(value: .object([
            "sessionId": .string("fake-root"),
            "sessionFile": .string("/tmp/fake-root.jsonl"),
            "cwd": .string("/tmp/fake-root-workspace"),
        ])))
        let child = try #require(DaemonSessionInfo(value: .object([
            "sessionId": .string("fake-child"),
            "parentSessionPath": .string("/tmp/fake-root.jsonl"),
            "rlmDepth": .int(1),
            "cwd": .string("/tmp/fake-child-workspace"),
        ])))
        let rows = [root, child]
        let session = try #require(mergeSessions(sessions: rows, excludingBotSessionIds: []).first)
        #expect(session.workingDirectory == "/tmp/fake-root-workspace")
        let (bots, _) = mergeRoster(entries: [FleetEntry(name: "bot-alpha", sessionId: "fake-root", status: "active")],
                                   sessions: rows)
        #expect(bots.first?.workingDirectory == session.workingDirectory)
        let tree = SubagentForest.build(rows: rows).tree(matching: .init(entry: session))
        #expect(tree?.childNodes.first?.workingDirectory == "/tmp/fake-child-workspace")
    }

    @Test func rejectsMissingUnsupportedDirectoryAndOversizedFiles() throws {
        try withTempDirectory { base in
            #expect(LocalImageResolver.resolve("missing.png", relativeTo: base.path) == .failure(.fileNotFound))
            #expect(LocalImageResolver.resolve("notes.txt", relativeTo: base.path) == .failure(.unsupportedFormat))
            try FileManager.default.createDirectory(at: base.appendingPathComponent("folder.png"), withIntermediateDirectories: false)
            #expect(LocalImageResolver.resolve("folder.png", relativeTo: base.path) == .failure(.fileNotFound))

            let large = base.appendingPathComponent("oversized.png")
            try Data().write(to: large)
            let handle = try FileHandle(forWritingTo: large)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(LocalImageResolver.maxFileSizeBytes))
            #expect(LocalImageResolver.resolve(large.path) == .resolved(url: large, isSVG: false))
            try handle.truncate(atOffset: UInt64(LocalImageResolver.maxFileSizeBytes) + 1)
            #expect(LocalImageResolver.resolve(large.path) == .failure(.tooLarge))
            let alias = base.appendingPathComponent("alias.png")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: large)
            #expect(LocalImageResolver.resolve(alias.path) == .failure(.tooLarge))
        }
    }

    @Test(arguments: ["http://example.com/image.png", "HTTPS://example.com/image.png", "data:image/png;base64,AAAA",
                      "ftp://example.com/image.png", "//example.com/image.png", "file://example.com/image.png"])
    func rejectsRemoteImages(_ source: String) {
        #expect(LocalImageResolver.resolve(source) == .failure(.remoteNotLoaded))
    }

    @Test func rejectsIncompleteOrInvalidSVG() {
        #expect(InlineSVGSanitizer.sanitizedSVGData(from: "<svg><rect width='5'/>") == nil)
        #expect(InlineSVGSanitizer.sanitizedSVGData(from: "<svg><rect></svg>") == nil)
        #expect(InlineSVGSanitizer.sanitizedSVGData(from: "<notsvg><svg></svg></notsvg>") == nil)
        #expect(InlineSVGSanitizer.sanitizedSVGData(from: "<!DOCTYPE svg><svg></svg>") == nil)
    }

    @Test func preservesSVGShapesAndInternalReferences() throws {
        let source = """
        <svg xmlns="http://www.w3.org/2000/svg" width="120" height="100">
          <defs><marker id="arrow"/><linearGradient id="grad"/></defs>
          <style>.diagram { stroke: black; fill: url(#grad); }</style>
          <rect width="120" height="100" fill="url(#grad)"/>
          <use href="#arrow"/>
        </svg>
        """
        let data = try #require(InlineSVGSanitizer.sanitizedSVGData(from: source))
        let svg = String(decoding: data, as: UTF8.self)
        #expect(svg.contains("<rect"))
        #expect(svg.contains("href=\"#arrow\""))
        #expect(svg.contains("url(#grad)"))
        #expect(svg.contains("<style>.diagram { stroke: black; fill: url(#grad); }</style>"))
    }

    @Test func removesActiveContentAndExternalResources() throws {
        let source = """
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">
          <SCRIPT type="text/javascript">
            unsafeContent()
          </SCRIPT>
          <script/><foreignObject><p>unsafe content</p><foreignObject/></foreignObject>
          <rect onclick='unsafeContent()' ONLOAD="unsafeContent()" fill="url(https://example.com/fill.svg)"/>
          <image href="https://example.com/image.png"/>
          <image href="&#104;ttp://example.com/image.png"/>
          <image xlink:href="//example.com/image.png"/>
          <image href="file:///tmp/image.png"/>
          <style>@import 'https://example.com/image.css';</style>
          <use xlink:href="#arrow"/>
        </svg>
        """
        let data = try #require(InlineSVGSanitizer.sanitizedSVGData(from: source))
        let svg = String(decoding: data, as: UTF8.self)
        for removed in ["script", "foreignObject", "unsafe", "onclick", "ONLOAD", "example.com", "file://", "@import"] {
            #expect(!svg.localizedCaseInsensitiveContains(removed))
        }
        #expect(svg.contains("xlink:href=\"#arrow\""))
    }
}

@Test func svgSanitizerAcceptsClosingWhitespaceSelfClosingAndNamespacedRoots() throws {
    let trailingSpace = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 80"><rect width="40" height="30"/></svg >
    """
    let selfClosing = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 80" width="100" height="80"/>
    """
    let namespaced = """
    <svg:svg xmlns:svg="http://www.w3.org/2000/svg" viewBox="0 0 100 80"><svg:rect width="20" height="20"/></svg:svg>
    """
    let truncatedChild = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 80"><rect width="20" height="20"/>
    """

    let trailingData = try #require(InlineSVGSanitizer.sanitizedSVGData(from: trailingSpace))
    #expect(String(decoding: trailingData, as: UTF8.self).contains("<rect"))

    let selfClosingData = try #require(InlineSVGSanitizer.sanitizedSVGData(from: selfClosing))
    #expect(String(decoding: selfClosingData, as: UTF8.self).contains("<svg"))

    let namespacedData = try #require(InlineSVGSanitizer.sanitizedSVGData(from: namespaced))
    #expect(String(decoding: namespacedData, as: UTF8.self).contains("<svg:rect"))

    #expect(InlineSVGSanitizer.sanitizedSVGData(from: truncatedChild) == nil)
}

@Test func svgSanitizerSupportsUTF16FileDataAndDeclaredPrologInString() throws {
    let svgWithProlog = """
    <?xml version="1.0" encoding="UTF-16"?>
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 80"><rect width="30" height="20"/></svg>
    """
    let fromString = try #require(InlineSVGSanitizer.sanitizedSVGData(from: svgWithProlog))
    #expect(String(decoding: fromString, as: UTF8.self).contains("<rect"))

    let utf16Data = try #require(svgWithProlog.data(using: .utf16))
    let fromData = try #require(InlineSVGSanitizer.sanitizedSVGData(from: utf16Data))
    #expect(String(decoding: fromData, as: UTF8.self).contains("<rect"))
}

@Test func svgSanitizerRejectsDOCTYPEInNonUTFEncoding() throws {
    let latin1SVG = """
    <?xml version="1.0" encoding="ISO-8859-1"?>
    <!DOCTYPE svg>
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 80"><text>café</text></svg>
    """
    let data = try #require(latin1SVG.data(using: .isoLatin1))
    #expect(InlineSVGSanitizer.sanitizedSVGData(from: data) == nil)
}
