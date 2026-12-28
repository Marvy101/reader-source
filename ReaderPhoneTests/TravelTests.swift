import XCTest
@testable import ReaderPhone

final class TravelTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1800000000)

    private func time(_ title: String, duration: TimeInterval = 7200, cancelled: Bool = false,
                      allDay: Bool = false, now: Date? = nil, last: Date = .distantPast) -> Date? {
        PassengerTrip(title: title, departure: start, arrival: start.addingTimeInterval(duration),
                      cancelled: cancelled, allDay: allDay).reminder(after: now ?? start, lastRead: last)
    }

    func testPassengerTiming() {
        for title in ["Flight to Berlin (XX 200)", "Flight UA123", "BA 123 LHR → SFO"] {
            XCTAssertEqual(time(title), start.addingTimeInterval(1500))
        }
        for title in ["Train to Lyon", "Amtrak 151", "Bus from San Jose", "Uber to downtown"] {
            XCTAssertEqual(time(title), start.addingTimeInterval(720))
        }
    }

    func testRejectsAmbiguousAndCancelledEvents() {
        for title in ["Road trip", "Drive to airport", "Flight training", "Pick up flight UA123",
                      "Flight to Berlin cancelled", "Team meeting", "Train for marathon", "Call driver"] {
            XCTAssertNil(time(title))
        }
        XCTAssertNil(time("Flight to Rome", cancelled: true))
        XCTAssertNil(time("Flight to Rome", allDay: true))
        XCTAssertNil(time("Train to Rome", duration: 900))
    }

    func testSkipsLateAndRecentlyRead() {
        XCTAssertNil(time("Flight to Rome", now: start.addingTimeInterval(1501)))
        XCTAssertNil(time("Flight to Rome", last: start))
    }
}
