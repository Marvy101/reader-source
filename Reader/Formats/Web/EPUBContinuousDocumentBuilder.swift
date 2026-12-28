import Foundation

enum EPUBContinuousDocumentBuilder {
    private struct Fragment {
        let body: String
        let bodyClasses: String
        let direction: String?
        let language: String?
        let stylesheets: [URL]
        let inlineStyles: [String]
    }

    static func build(publication: EPUBPublication, chapter: Int? = nil) throws -> URL {
        let spine = chapter.map { [publication.spine[$0]] } ?? publication.spine
        let destinations = Dictionary(
            uniqueKeysWithValues: spine.enumerated().map {
                index,
                resource in
                (
                    resource.fileURL.standardizedFileURL.path,
                    "reader-resource-\(index)"
                )
            }
        )
        var fragments: [Fragment] = []

        for resource in spine {
            let parser = EPUBContinuousFragmentParser(
                resourceURL: resource.fileURL,
                spineDestinations: destinations
            )
            let parsed = parser.parse()
            let body = parsed.body.isEmpty
                ? fallbackBody(for: resource.fileURL)
                : parsed.body
            fragments.append(
                Fragment(
                    body: body,
                    bodyClasses: parsed.bodyClasses,
                    direction: parsed.direction,
                    language: parsed.language,
                    stylesheets: parsed.stylesheets,
                    inlineStyles: parsed.inlineStyles
                )
            )
        }

        var seenStylesheets: Set<String> = []
        let stylesheetMarkup: String = fragments
            .flatMap(\.stylesheets)
            .filter {
                seenStylesheets.insert($0.absoluteString).inserted
            }
            .map { stylesheet -> String in
                #"<link rel="stylesheet" href="\#(escapeAttribute(stylesheet.absoluteString))"/>"#
            }
            .joined(separator: "\n")
        let inlineStyleMarkup: String = fragments
            .flatMap(\.inlineStyles)
            .map { value -> String in "<style>\(value)</style>" }
            .joined(separator: "\n")
        let bodyMarkup: String = zip(spine.indices, fragments)
            .map { index, fragment -> String in
                let resource = spine[index]
                let classes: String = ["reader-resource", fragment.bodyClasses]
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                let direction: String = fragment.direction.map {
                    #" dir="\#(escapeAttribute($0))""#
                } ?? ""
                let language: String = fragment.language.map {
                    #" lang="\#(escapeAttribute($0))""#
                } ?? ""

                return """
                <section
                  id="reader-resource-\(index)"
                  class="\(escapeAttribute(classes))"
                  data-resource-id="\(escapeAttribute(resource.id))"\(direction)\(language)
                >
                \(fragment.body)
                </section>
                """
            }
            .joined(separator: "\n")
        let html: String = """
        <!doctype html>
        <html
          xmlns="http://www.w3.org/1999/xhtml"
          xmlns:epub="http://www.idpf.org/2007/ops"
          xmlns:xlink="http://www.w3.org/1999/xlink"
        >
        <head>
          <meta charset="utf-8"/>
          <title>\(escapeHTML(publication.title))</title>
          \(stylesheetMarkup)
          \(inlineStyleMarkup)
        </head>
        <body>
        \(bodyMarkup)
        </body>
        </html>
        """
        let generatedDirectory = publication.rootDirectory.appending(
            path: "ReaderGenerated",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: generatedDirectory,
            withIntermediateDirectories: true
        )
        let documentURL = generatedDirectory.appending(
            path: chapter.map { "chapter-\($0).html" } ?? "continuous.html",
            directoryHint: .notDirectory
        )
        try Data(html.utf8).write(to: documentURL, options: .atomic)
        return documentURL
    }

    private static func fallbackBody(for url: URL) -> String {
        let text = XHTMLTextExtractor.extract(from: url).text
        let paragraphs: String = text
            .components(separatedBy: "\n\n")
            .filter { !$0.isEmpty }
            .map { value -> String in "<p>\(escapeHTML(value))</p>" }
            .joined(separator: "\n")
        return paragraphs
    }

    fileprivate static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    fileprivate static func escapeAttribute(_ value: String) -> String {
        escapeHTML(value)
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}

private final class EPUBContinuousFragmentParser: NSObject, XMLParserDelegate {
    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr"
    ]

    struct Result {
        let body: String
        let bodyClasses: String
        let direction: String?
        let language: String?
        let stylesheets: [URL]
        let inlineStyles: [String]
    }

    private let resourceURL: URL
    private let spineDestinations: [String: String]
    private var body = ""
    private var bodyClasses = ""
    private var direction: String?
    private var language: String?
    private var stylesheets: [URL] = []
    private var inlineStyles: [String] = []
    private var activeInlineStyle: String?
    private var isInsideBody = false
    private var ignoredDepth = 0

    init(resourceURL: URL, spineDestinations: [String: String]) {
        self.resourceURL = resourceURL
        self.spineDestinations = spineDestinations
    }

    func parse() -> Result {
        guard let data = try? Data(contentsOf: resourceURL, options: .mappedIfSafe) else {
            return result
        }
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        _ = parser.parse()
        return result
    }

    private var result: Result {
        Result(
            body: body,
            bodyClasses: bodyClasses,
            direction: direction,
            language: language,
            stylesheets: stylesheets,
            inlineStyles: inlineStyles
        )
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = qName ?? elementName
        let localName = elementName.split(separator: ":").last.map(String.init)
            ?? elementName

        if !isInsideBody {
            if localName == "link" {
                captureStylesheet(attributeDict)
            } else if localName == "style" {
                activeInlineStyle = ""
            } else if localName == "body" {
                isInsideBody = true
                bodyClasses = attributeDict["class"] ?? ""
                direction = attributeDict["dir"]
                language = attributeDict["lang"] ?? attributeDict["xml:lang"]
            }
            return
        }

        if ["script", "iframe", "object", "embed"].contains(localName) {
            ignoredDepth += 1
            return
        }
        guard ignoredDepth == 0 else {
            ignoredDepth += 1
            return
        }

        let attributes: String = attributeDict
            .filter { key, _ in
                !key.lowercased().hasPrefix("on")
                    && key != "xmlns"
                    && !key.hasPrefix("xmlns:")
            }
            .sorted { $0.key < $1.key }
            .map { key, value -> String in
                let rewritten = rewrite(value: value, for: key)
                return #"\#(key)="\#(EPUBContinuousDocumentBuilder.escapeAttribute(rewritten))""#
            }
            .joined(separator: " ")
        let close = Self.voidElements.contains(localName) ? "/>" : ">"
        body += attributes.isEmpty
            ? "<\(name)\(close)"
            : "<\(name) \(attributes)\(close)"
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if activeInlineStyle != nil, !isInsideBody {
            activeInlineStyle? += string
        } else if isInsideBody, ignoredDepth == 0 {
            body += EPUBContinuousDocumentBuilder.escapeHTML(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        foundCDATA CDATABlock: Data
    ) {
        guard let string = String(data: CDATABlock, encoding: .utf8) else {
            return
        }
        if activeInlineStyle != nil, !isInsideBody {
            activeInlineStyle? += string
        } else if isInsideBody, ignoredDepth == 0 {
            body += EPUBContinuousDocumentBuilder.escapeHTML(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = qName ?? elementName
        let localName = elementName.split(separator: ":").last.map(String.init)
            ?? elementName

        if !isInsideBody {
            if localName == "style", let activeInlineStyle {
                inlineStyles.append(activeInlineStyle)
                self.activeInlineStyle = nil
            }
            return
        }

        if localName == "body" {
            isInsideBody = false
            return
        }
        if ignoredDepth > 0 {
            ignoredDepth -= 1
            return
        }
        if Self.voidElements.contains(localName) {
            return
        }
        body += "</\(name)>"
    }

    private func captureStylesheet(_ attributes: [String: String]) {
        guard
            attributes["rel"]?
                .split(whereSeparator: \.isWhitespace)
                .contains(where: { $0.lowercased() == "stylesheet" }) == true,
            let href = attributes["href"],
            let url = resolvedURL(for: href)
        else {
            return
        }
        stylesheets.append(url)
    }

    private func rewrite(value: String, for attribute: String) -> String {
        let lowercased = attribute.lowercased()
        if lowercased == "href" || lowercased == "xlink:href" {
            guard !value.hasPrefix("#"), let resolved = resolvedURL(for: value) else {
                return value
            }
            guard resolved.isFileURL else { return value }

            var components = URLComponents(
                url: resolved,
                resolvingAgainstBaseURL: false
            )
            let fragment = components?.fragment?.removingPercentEncoding
            components?.fragment = nil
            components?.query = nil
            if
                let path = components?.url?.standardizedFileURL.path,
                let destination = spineDestinations[path]
            {
                return fragment?.nilIfEmpty.map { "#\($0)" }
                    ?? "#\(destination)"
            }
            return resolved.absoluteString
        }

        if ["src", "poster"].contains(lowercased) {
            return resolvedURL(for: value)?.absoluteString ?? value
        }

        if lowercased == "srcset" {
            return value
                .split(separator: ",")
                .map { candidate in
                    let pieces = candidate
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .split(
                            maxSplits: 1,
                            whereSeparator: \.isWhitespace
                        )
                    guard let first = pieces.first else { return "" }
                    let url = resolvedURL(for: String(first))?.absoluteString
                        ?? String(first)
                    return pieces.count > 1
                        ? "\(url) \(pieces[1])"
                        : url
                }
                .joined(separator: ", ")
        }

        return value
    }

    private func resolvedURL(for value: String) -> URL? {
        URL(
            string: value,
            relativeTo: resourceURL
        )?.absoluteURL
    }
}
