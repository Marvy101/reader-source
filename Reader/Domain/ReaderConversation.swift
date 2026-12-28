import Foundation

struct ReaderConversation: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let publicationID: UUID?
    let publicationTitle: String
    let question: String
    let answer: String
    let locator: ReaderLocator?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        publicationID: UUID?,
        publicationTitle: String,
        question: String,
        answer: String,
        locator: ReaderLocator?,
        createdAt: Date = .now
    ) {
        self.id = id
        self.publicationID = publicationID
        self.publicationTitle = publicationTitle
        self.question = question
        self.answer = answer
        self.locator = locator
        self.createdAt = createdAt
    }
}
