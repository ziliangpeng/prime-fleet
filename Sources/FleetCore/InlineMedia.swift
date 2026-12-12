import Foundation

public enum InlineMediaFailureReason: Equatable, Sendable {
    case remoteNotLoaded, unsupportedFormat, fileNotFound, tooLarge, unreadable

    public var displayText: String {
        switch self {
        case .remoteNotLoaded: "Remote images aren't loaded"
        case .unsupportedFormat: "Unsupported format"
        case .fileNotFound: "File not found"
        case .tooLarge: "Too large (over 20 MB)"
        case .unreadable: "Can't read image"
        }
    }
}

public enum LocalImageResolution: Equatable, Sendable {
    case resolved(url: URL, isSVG: Bool)
    case failure(InlineMediaFailureReason)
}

public enum LocalImageResolver {
    public static let maxFileSizeBytes: Int64 = 20 * 1024 * 1024
    public static let supportedExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "tif", "tiff", "heic", "svg"]

    public static func resolve(
        _ source: String,
        relativeTo baseDirectory: String? = nil,
        fileManager: FileManager = .default,
        homeDirectory: String = NSHomeDirectory()
    ) -> LocalImageResolution {
        var path = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = path.lowercased()
        guard !path.isEmpty else { return .failure(.fileNotFound) }
        if lower.hasPrefix("file://") {
            guard let fileURL = URL(string: path), fileURL.isFileURL else { return .failure(.fileNotFound) }
            if let host = fileURL.host, !host.isEmpty, host.lowercased() != "localhost" {
                return .failure(.remoteNotLoaded)
            }
            path = fileURL.path
            guard path.hasPrefix("/") else { return .failure(.fileNotFound) }
        } else if lower.hasPrefix("data:") || lower.hasPrefix("//")
            || lower.range(of: #"^[a-z][a-z0-9+.-]*://"#, options: .regularExpression) != nil
        {
            return .failure(.remoteNotLoaded)
        }
        if path == "~" || path.hasPrefix("~/") {
            path = homeDirectory + path.dropFirst()
        }
        if !path.hasPrefix("/") {
            guard let baseDirectory, baseDirectory.hasPrefix("/") else { return .failure(.fileNotFound) }
            path = URL(fileURLWithPath: baseDirectory, isDirectory: true).appendingPathComponent(path).path
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let ext = url.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else { return .failure(.unsupportedFormat) }
        let target = url.resolvingSymlinksInPath().path
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: target, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return .failure(.fileNotFound)
        }
        guard let attributes = try? fileManager.attributesOfItem(atPath: target),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = attributes[.size] as? NSNumber
        else { return .failure(.unreadable) }
        guard size.int64Value <= maxFileSizeBytes else { return .failure(.tooLarge) }
        return .resolved(url: url, isSVG: ext == "svg")
    }
}

public enum InlineSVGSanitizer {
    /// Fast preflight so incomplete streaming fragments skip XML parsing and
    /// caching without rejecting valid `</svg >`, `<svg .../>`, or `<svg:svg>`
    /// forms. Disallow DTDs rather than leaving entity expansion to AppKit.
    public static func looksStructurallyComplete(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("<"), text.hasSuffix(">"),
            text.range(of: "svg", options: .caseInsensitive) != nil,
            text.range(of: "<!doctype", options: .caseInsensitive) == nil
        else { return false }
        return true
    }

    private static let xmlDeclaration = try! NSRegularExpression(
        pattern: #"^\s*<\?xml\b[^>]*\?>"#,
        options: .caseInsensitive
    )

    public static func sanitizedSVGData(from raw: String) -> Data? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard looksStructurallyComplete(text) else { return nil }
        // A Swift String is already decoded; strip any XML encoding prolog
        // (for example encoding="UTF-16") before passing UTF-8 bytes to XMLParser.
        let range = NSRange(text.startIndex..., in: text)
        let withoutProlog = xmlDeclaration.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return sanitizedSVGData(from: Data(withoutProlog.utf8))
    }

    public static func sanitizedSVGData(from data: Data) -> Data? {
        guard !data.isEmpty, !containsASCIICaseInsensitive(data, needle: "<!doctype") else { return nil }
        let parser = XMLParser(data: data)
        let writer = SVGWriter()
        parser.delegate = writer
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), writer.hasSVGRoot else { return nil }
        return Data(writer.output.utf8)
    }

    private static func containsASCIICaseInsensitive(_ data: Data, needle: String) -> Bool {
        // isoLatin1 decodes any byte sequence losslessly, catching UTF-8, ISO-8859-1,
        // and all other ASCII-superset encodings; also check UTF-16 variants.
        for encoding: String.Encoding in [.isoLatin1, .utf16, .utf16LittleEndian, .utf16BigEndian] {
            if let decoded = String(data: data, encoding: encoding),
               decoded.range(of: needle, options: .caseInsensitive) != nil {
                return true
            }
        }
        return false
    }
}

/// Rebuild XML without processing instructions or comments and filter attribute
/// values after XML entity decoding, before handing anything to the image decoder.
private final class SVGWriter: NSObject, XMLParserDelegate {
    private static let discarded: Set<String> = ["script", "foreignobject", "animate", "animatetransform", "animatemotion", "animatecolor", "set", "discard"]
    private static let cssComment = try! NSRegularExpression(pattern: #"/\*.*?\*/"#, options: .dotMatchesLineSeparators)
    private static let localCSSURL = try! NSRegularExpression(pattern: ##"url\(\s*(?:\"#[^\"]+\"|'#[^']+'|#[^\s)'\"]+)\s*\)"##, options: .caseInsensitive)
    private(set) var output = ""
    private(set) var hasSVGRoot = false
    private var skipDepth = 0
    private var styles: String?

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let local = localName(name)
        if output.isEmpty && skipDepth == 0 {
            guard local == "svg" else { parser.abortParsing(); return }
            hasSVGRoot = true
        }
        if skipDepth > 0 || styles != nil || Self.discarded.contains(local) {
            skipDepth += 1
            return
        }
        if local == "style" {
            styles = ""
            return
        }
        output += "<\(name)"
        for (key, value) in attributes.sorted(by: { $0.key < $1.key }) where Self.allowed(key, value: value) {
            output += " \(key)=\"\(Self.escape(value))\""
        }
        output += ">"
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if skipDepth > 0 { skipDepth -= 1; return }
        if localName(name) == "style", let css = styles {
            // Preserve ordinary class/element styling without imports,
            // escapes or external paint resources.
            if Self.safeCSS(css) { output += "<style>\(Self.escape(css))</style>" }
            styles = nil
            return
        }
        output += "</\(name)>"
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard skipDepth == 0 else { return }
        if styles != nil {
            styles?.append(string)
        } else {
            output += Self.escape(string)
        }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if let text = String(data: data, encoding: .utf8) { self.parser(parser, foundCharacters: text) }
    }

    private func localName(_ name: String) -> String {
        name.split(separator: ":").last?.lowercased() ?? name.lowercased()
    }

    private static func allowed(_ key: String, value: String) -> Bool {
        let name = key.lowercased().split(separator: ":").last ?? ""
        if name.hasPrefix("on") || key.lowercased() == "xml:base" || name == "src" { return false }
        if name == "href" { return value.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#") }
        if name == "style" { return safeCSS(value) }
        return !value.localizedCaseInsensitiveContains("url") || safeCSS(value)
    }

    private static func safeCSS(_ value: String) -> Bool {
        let css = cssComment.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "")
        guard !css.contains("\\"), !css.contains("@") else { return false }
        let stripped = localCSSURL.stringByReplacingMatches(in: css, range: NSRange(css.startIndex..., in: css), withTemplate: "")
        // Disallow CSS functions that take an image reference other than url().
        return stripped.range(of: #"(?:url|image|image-set|src)\s*\("#, options: [.caseInsensitive, .regularExpression]) == nil
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
