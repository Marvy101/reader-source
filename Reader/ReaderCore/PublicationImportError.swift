import Foundation

enum PublicationImportError: LocalizedError {
    case unsupportedFormat
    case unreadablePDF
    case unreadableText

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            "Reader currently imports PDF, EPUB, and TXT files."
        case .unreadablePDF:
            "PDFKit could not open this PDF."
        case .unreadableText:
            "Reader could not decode this text file."
        }
    }
}

extension PublicationFormat {
    static func detect(for url: URL) throws -> PublicationFormat {
        switch url.pathExtension.lowercased() {
        case "pdf":
            .pdf
        case "epub":
            .epub
        case "txt", "text":
            .plainText
        default:
            throw PublicationImportError.unsupportedFormat
        }
    }
}
