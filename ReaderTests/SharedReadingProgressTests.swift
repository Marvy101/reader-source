import XCTest
@testable import Reader

final class SharedReadingProgressTests: XCTestCase {
    func testFixedPagesUseZeroBasedPageIndex() {
        XCTAssertEqual(PublicationFormat.pdf.progress(index: 0, count: 1, progression: 1), 0)
        XCTAssertEqual(PublicationFormat.pdf.progress(index: 10, count: 11, progression: 0), 1)
        XCTAssertEqual(PublicationFormat.pdf.progress(index: 5, count: 11, progression: 0), 0.5)
    }

    func testReflowableProgressIncludesFractionOfCurrentResource() {
        XCTAssertEqual(PublicationFormat.epub.progress(index: 0, count: 0, progression: 0), 0)
        XCTAssertEqual(PublicationFormat.epub.progress(index: 1, count: 4, progression: 0.5), 0.375)
    }

    func testCachedCloudPositionPreservesResourceAndTextOffset() throws {
        let locator = ReaderLocator(publicationFingerprint: "book", resourceID: "item7",
                                    position: 685, progression: 0.05)
        let state = ReaderCloudReadingState(fileID: UUID(), locator: locator, progress: 0.34,
                                            lastOpenedAt: .now, updatedAt: .now)
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(ReaderCloudReadingState.self, from: data), state)
    }
}
