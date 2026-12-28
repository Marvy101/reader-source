import SwiftUI
import PDFKit

extension Volume {
    func makeIndex() -> ReaderTextIndex {
        var chunks: [PublicationTextChunk] = []
        if let epub {
            for (i, resource) in epub.spine.enumerated() {
                if Task.isCancelled { break }
                let content = XHTMLTextExtractor.extract(from: resource.fileURL)
                chunks.append(PublicationTextChunk(resourceID: resource.id, title: content.title ?? "Section \(i + 1)",
                                                   text: content.text, ordinal: i))
            }
        } else if let text {
            chunks = [PublicationTextChunk(resourceID: "text", title: file.title, text: text.text, ordinal: 0)]
        } else if let pdf = PDFDocument(url: url) {
            for i in 0..<pdf.pageCount {
                if Task.isCancelled { break }
                let value = autoreleasepool { pdf.page(at: i)?.string ?? "" }
                chunks.append(PublicationTextChunk(resourceID: "page-\(i)", title: "Page \(i + 1)", text: value, ordinal: i))
            }
        }
        return ReaderTextIndex(publicationFingerprint: fingerprint, chunks: chunks)
    }
}

struct BookSearch: View {
    let book: Volume
    let jump: (ReaderLocator) -> Void
    @State private var query = ""
    @State private var index: ReaderTextIndex?
    @State private var matches: [ReaderSearchResult] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(matches) { match in
                Button { jump(match.locator) } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(match.resourceTitle ?? book.file.title).font(QuietReaderTypography.appVoice(size: 15))
                        Text(match.excerpt).lineLimit(4)
                    }
                }
            }
            .overlay {
                if index == nil { ProgressView("Opening book text") }
                else if !query.isEmpty && matches.isEmpty { ContentUnavailableView.search(text: query) }
            }
            .searchable(text: $query, prompt: "Find in book")
            .navigationTitle("Find in book").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task {
                let volume = book
                index = await Task.detached { volume.makeIndex().preparedForSearch() }.value
            }
            .task(id: (index == nil ? "loading" : "ready") + query) {
                guard let index else { return }
                let value = query
                try? await Task.sleep(for: .milliseconds(170))
                guard !Task.isCancelled else { return }
                let found = await Task.detached { index.search(value) }.value
                if !Task.isCancelled { matches = found }
            }
        }
    }
}
