import Foundation
import Observation
import PDFKit

extension Array where Element: Identifiable, Element.ID == UUID {
    // Swift's stable sort preserves the library order for unread titles and ties.
    func recentFirst(_ dates: [UUID: Date]) -> Self {
        sorted { (dates[$0.id] ?? .distantPast) > (dates[$1.id] ?? .distantPast) }
    }
}

enum PaperDetector {
    static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func paperFilename(_ name: String) -> Bool {
        matches(name, #"^(?:arxiv[ :_-]*)?\d{4}\.\d{4,5}(?:v\d+)?(?:\.pdf)?$"#)
    }

    // Keep the human-readable display title separate from the canonical arXiv filename.
    // A remote phone can recognize the paper before it has downloaded any PDF bytes.
    static func arxivFilename(_ firstPage: String) -> String? {
        let header = String(firstPage.prefix(1200))
        guard let range = header.range(of: #"(?im)^\s*arxiv\s*:\s*\d{4}\.\d{4,5}(?:v\d+)?\b"#,
                                       options: .regularExpression),
              let identifier = header[range].split(separator: ":").last else { return nil }
        return identifier.trimmingCharacters(in: .whitespacesAndNewlines) + ".pdf"
    }

    static func uploadFilename(_ url: URL, mediaType: String) -> String {
        let fallback = url.lastPathComponent
        guard mediaType == "application/pdf", !paperFilename(fallback),
              let first = PDFDocument(url: url)?.page(at: 0)?.string else { return fallback }
        return arxivFilename(first) ?? fallback
    }

    static func classify(front: String, end: String, pages: Int) -> Bool {
        let start = String(front.prefix(18000))
        guard !matches(start, #"\b(?:isbn(?:-1[03])?|table of contents|library of congress cataloging)\b"#) else { return false }
        let abstract = matches(start, #"(?m)^\s*(?:abstract|summary)\b"#)
        let identifier = matches(start, #"\b(?:arxiv\s*:\s*\d{4}\.\d{4,5}|doi(?:\.org/|\s*:\s*)10\.\d{4,9}/|pmid\s*:\s*\d+)"#)
        let venue = matches(start, #"\b(?:journal of|proceedings of|working paper|preprint|accepted for publication|published as a conference paper|peer.reviewed)\b"#)
        let sections = matches(start, #"(?m)^\s*(?:1\.?\s+)?(?:introduction|methods|background|keywords|index terms)\b"#)
        let citations = matches(end, #"(?m)^\s*(?:\d+\.?\s+)?(?:references|bibliography|works cited)\s*$"#)
            || matches(end, #"(?m)^\s*\[\d+\]\s+.{10,}"#)
        let research = matches(start, #"\b(?:we (?:present|propose|investigate|introduce|show)|this (?:paper|study)|corresponding author|department of)\b"#)
        let score = (abstract ? 3 : 0) + (identifier ? 4 : 0) + (venue ? 2 : 0)
            + (sections ? 1 : 0) + (citations ? 2 : 0) + (research ? 2 : 0)
        return score >= (pages > 100 ? 8 : 5)
    }

    static func scan(_ url: URL) -> Bool? {
        guard let pdf = PDFDocument(url: url), !pdf.isLocked, pdf.pageCount > 0 else { return nil }
        func extract(_ range: Range<Int>) -> String {
            range.compactMap { pdf.page(at: $0)?.string }.joined(separator: "\n")
        }
        let front = extract(0..<min(3, pdf.pageCount))
        let end = extract(max(0, pdf.pageCount - 4)..<pdf.pageCount)
        return classify(front: front, end: end, pages: pdf.pageCount)
    }
}

@MainActor @Observable
final class PaperIndex {
    private var results: [String: Bool] = [:]
    @ObservationIgnored private var scanning: Set<String> = []
    private static let worker = Worker()
    private actor Worker {
        func scan(_ url: URL) -> Bool? { PaperDetector.scan(url) }
    }

    func contains(_ key: String, name: String) -> Bool {
        results[key] == true || PaperDetector.paperFilename(name)
    }

    func inspect(_ url: URL, key: String) {
        guard results[key] == nil, !scanning.contains(key) else { return }
        let cacheKey = "reader.paper.v1." + key
        if let cached = UserDefaults.standard.object(forKey: cacheKey) as? Bool {
            results[key] = cached
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        scanning.insert(key)
        Task(priority: .utility) { [weak self] in
            let result = await Self.worker.scan(url)
            self?.scanning.remove(key)
            guard let result else { return }
            self?.results[key] = result
            UserDefaults.standard.set(result, forKey: cacheKey)
        }
    }
}
