import Foundation
import PDFKit
import SwiftUI

enum PaperLinkError: LocalizedError {
    case invalid, unavailable(Int), notPDF, tooLarge

    var errorDescription: String? {
        switch self {
        case .invalid: "Paste an HTTPS link to a PDF or an arXiv paper."
        case .unavailable(let status): "The site returned HTTP \(status). Check that the PDF is publicly accessible."
        case .notPDF: "This link didn’t return a readable PDF. Try the direct PDF link."
        case .tooLarge: "This PDF exceeds the 100 MB import limit."
        }
    }
}

struct PaperLink: Sendable {
    let url: URL

    init(_ input: String) throws {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: value),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
              !host.isEmpty, parts.user == nil, parts.password == nil else { throw PaperLinkError.invalid }
        parts.fragment = nil
        if ["arxiv.org", "www.arxiv.org", "export.arxiv.org"].contains(host) {
            let path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let slash = path.firstIndex(of: "/"), ["abs", "pdf", "html"].contains(String(path[..<slash])) else {
                throw PaperLinkError.invalid
            }
            var identifier = String(path[path.index(after: slash)...])
            if identifier.hasSuffix(".pdf") { identifier.removeLast(4) }
            guard identifier.range(of: #"^(?:[0-9]{4}\.[0-9]{4,5}|[a-zA-Z.-]+/[0-9]{7})(?:v[0-9]+)?$"#,
                                   options: .regularExpression) != nil else { throw PaperLinkError.invalid }
            parts.host = "arxiv.org"
            parts.path = "/pdf/" + identifier
            parts.query = nil
        }
        guard let url = parts.url else { throw PaperLinkError.invalid }
        self.url = url
    }

    func download() async throws -> URL {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 180
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else { throw PaperLinkError.invalid }
        guard (200..<300).contains(http.statusCode) else { throw PaperLinkError.unavailable(http.statusCode) }
        return try stage(file)
    }

    func stage(_ file: URL) throws -> URL {
        guard (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 100_000_000 else {
            throw PaperLinkError.tooLarge
        }
        guard let pdf = PDFDocument(url: file), !pdf.isLocked, pdf.pageCount > 0, pdf.page(at: 0) != nil else {
            throw PaperLinkError.notPDF
        }
        let title = pdf.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
        let fallback = url.host == "arxiv.org" ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        let name = [title, fallback, "Paper"].compactMap { $0 }.map {
            $0.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
                .joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
        }.first { !$0.isEmpty } ?? "Paper"
        var stem = ""
        for character in name {
            guard stem.utf8.count + character.utf8.count <= 160 else { break }
            stem.append(character)
        }
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let destination = directory.appending(path: (stem.isEmpty ? "Paper" : stem) + ".pdf")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do { try FileManager.default.copyItem(at: file, to: destination) }
        catch { try? FileManager.default.removeItem(at: directory); throw error }
        return destination
    }
}

struct PaperLinkSheet: View {
    let signedIn: Bool
    let receive: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var error: String?
    @State private var download: Task<Void, Never>?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Add a paper", systemImage: "link").font(.title2.bold())
            Text("Paste an arXiv page or a direct PDF link.")
            TextField("https://arxiv.org/abs/…", text: $link)
                .textFieldStyle(.roundedBorder).focused($focused)
                #if os(iOS)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
                .disabled(download != nil).onSubmit { start() }
            if let error { Text(error).foregroundStyle(.red) }
            else {
                Text(signedIn ? "Saved offline and synced to your Reader account." : "Saved on this device. Sign in before importing to sync.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            HStack {
                Button("Cancel") { download?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if download != nil { ProgressView().controlSize(.small) }
                Button(download == nil ? "Add paper" : "Downloading…") { start() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(download != nil || link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(26)
        #if os(macOS)
        .frame(width: 460)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .interactiveDismissDisabled(download != nil)
        .onAppear { focused = true }
        .onDisappear { download?.cancel() }
    }

    private func start() {
        guard download == nil else { return }
        error = nil
        download = Task {
            defer { download = nil }
            do {
                let file = try await PaperLink(link).download()
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
                    return
                }
                receive(file)
                dismiss()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
