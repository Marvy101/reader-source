import SwiftUI
import UserNotifications

import EventKit

struct PassengerTrip: Sendable {
    let title: String
    let departure: Date
    let arrival: Date
    var cancelled = false
    var allDay = false

    func reminder(after now: Date, lastRead: Date) -> Date? {
        let duration = arrival.timeIntervalSince(departure)
        guard !cancelled, !allDay, (40 * 60 ... 24 * 3600).contains(duration) else { return nil }
        let name = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ expression: String) -> Bool {
            name.range(of: expression, options: .regularExpression) != nil
        }
        guard !matches(#"\b(cancelled|canceled|pick[ -]?up|drop[ -]?off|check[ -]?in|driver|driving|meeting|training|simulator|lesson|book|booking|reminder|crew|duty|tracking)\b"#) else { return nil }

        // Require a transit itinerary. Motion alone cannot distinguish drivers from passengers.
        let flight = matches(#"\bflight\s+(?:to\b|from\b|[a-z0-9]{2,3}\s?\d{1,4}\b)"#)
            || matches(#"^(?:✈️?\s*)?[a-z][a-z0-9]\s?\d{1,4}\b.*\b[a-z]{3}\s*(?:→|->|to|[-–])\s*[a-z]{3}\b"#)
        let ground = matches(#"\b(?:train|bus|ferry|coach|shuttle|rail|amtrak|eurostar|greyhound|flixbus)\s+(?:to\b|from\b|ride\b|#?\d+\b)"#)
            || matches(#"^(?:uber|lyft|taxi|passenger ride)\s+(?:to|from)\b"#)
        guard flight || ground else { return nil }
        let date = departure.addingTimeInterval(flight ? 25 * 60 : 12 * 60)
        guard date > now, date.timeIntervalSince(lastRead) >= 45 * 60,
              arrival.timeIntervalSince(date) >= 15 * 60 else { return nil }
        return date
    }
}

private actor TripCalendar {
    private let store = EKEventStore()

    func nextReminder(now: Date, lastRead: Date) -> Date? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let query = store.predicateForEvents(withStart: now.addingTimeInterval(-25 * 60),
            end: now.addingTimeInterval(7 * 86400), calendars: nil)
        return store.events(matching: query).compactMap { event -> Date? in
            guard let title = event.title, let start = event.startDate, let end = event.endDate else { return nil }
            let declined = event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } == true
            return PassengerTrip(title: title, departure: start, arrival: end,
                cancelled: declined || event.status == .canceled, allDay: event.isAllDay)
                .reminder(after: now, lastRead: lastRead)
        }.min()
    }
}

struct ReadingRoutine: Codable {
    struct Visit: Codable {
        let date: Date
        let hour: Int
    }

    private(set) var visits: [Visit] = []

    mutating func record(_ now: Date, calendar: Calendar = .current) {
        visits.removeAll { now.timeIntervalSince($0.date) > 28 * 86400 || $0.date > now }
        guard now.timeIntervalSince(visits.last?.date ?? .distantPast) >= 45 * 60 else { return }
        visits.append(Visit(date: now, hour: calendar.component(.hour, from: now)))
    }

    func afterTravel(now: Date, lastRead: Date, previousZone: String?, calendar: Calendar = .current) -> Date? {
        guard let previousZone, previousZone != calendar.timeZone.identifier,
              now.timeIntervalSince(lastRead) >= 3 * 3600 else { return nil }
        let date = now.addingTimeInterval(45 * 60)
        return (8..<21).contains(calendar.component(.hour, from: date)) ? date : nil
    }

    func next(after now: Date, lastRead: Date, calendar: Calendar = .current) -> Date? {
        let history = visits.filter { (0...28 * 86400).contains(now.timeIntervalSince($0.date)) }
        let earliest = max(now.addingTimeInterval(900), lastRead.addingTimeInterval(3 * 3600))
        // One vote per day so a long evening doesn't outweigh a regular morning habit.
        for offset in 0...2 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: now) else { continue }
            var scores: [Int: Int] = [:]
            for hour in 8...21 {
                var days: [Date: Int] = [:]
                for visit in history where abs(visit.hour - hour) <= 1 {
                    let start = calendar.startOfDay(for: visit.date)
                    let sameKind = calendar.isDateInWeekend(day) == calendar.isDateInWeekend(visit.date)
                    let recent = now.timeIntervalSince(visit.date) < 7 * 86400
                    let weight = (sameKind ? 3 : 1) + (recent ? 2 : 0) + (visit.hour == hour ? 2 : 0)
                    days[start] = max(days[start] ?? 0, weight)
                }
                if days.count >= 2 { scores[hour] = days.values.reduce(0, +) }
            }
            let best = scores.keys.sorted().max { scores[$0]! < scores[$1]! } ?? 19
            if let date = calendar.date(bySettingHour: best, minute: 0, second: 0, of: day),
               date >= earliest { return date }
        }
        return nil
    }
}

@MainActor @Observable
final class ReadingReminders: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ReadingReminders()
    private let center = UNUserNotificationCenter.current()
    private let key = "reader.resume"
    private var generation = 0
    private(set) var enabled = UserDefaults.standard.bool(forKey: "reader.routine")
    private(set) var trip = UserDefaults.standard.object(forKey: "reader.trip") as? Date
    var message: String?
    var requestedBook: UUID?

    private let travelKey = "reader.passenger"
    private let calendar = TripCalendar()
    private(set) var calendarEnabled = UserDefaults.standard.bool(forKey: "reader.calendarTrips")
    private(set) var calendarMessage: String?
    private(set) var requestingCalendar = false

    func setCalendar(_ allow: Bool, library: Library) async {
        guard !requestingCalendar else { return }
        requestingCalendar = true
        defer { requestingCalendar = false }
        var granted = false
        if allow && enabled {
            do {
                granted = try await EKEventStore().requestFullAccessToEvents()
            } catch { granted = false }
        }
        calendarEnabled = granted
        UserDefaults.standard.set(granted, forKey: "reader.calendarTrips")
        calendarMessage = allow && !granted ? "Allow calendar access in Settings to detect trips." : nil
        await schedule(library)
    }

    func refreshTrips(_ library: Library) async {
        guard enabled, !requestingCalendar else { return }
        #if READER_PERSONAL_REMINDERS
        if UserDefaults.standard.object(forKey: "reader.calendarTrips") == nil {
            await setCalendar(true, library: library)
            return
        }
        #endif
        guard calendarEnabled else { return }
        if EKEventStore.authorizationStatus(for: .event) != .fullAccess {
            calendarEnabled = false
            UserDefaults.standard.set(false, forKey: "reader.calendarTrips")
            calendarMessage = "Allow calendar access in Settings to detect trips."
        }
        await schedule(library)
    }

    private var routine: ReadingRoutine {
        get {
            guard let data = UserDefaults.standard.data(forKey: "reader.visits"),
                  let history = try? JSONDecoder().decode(ReadingRoutine.self, from: data) else { return ReadingRoutine() }
            return history
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "reader.visits") }
    }

    static func shouldStartAutomatically(savedChoice: Bool?, status: UNAuthorizationStatus) -> Bool {
        savedChoice == nil && (status == .notDetermined || status == .authorized || status == .provisional)
    }

    func startPersonalReminders(_ library: Library) async {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "reader.routine") == nil else { return }
        let status = await center.notificationSettings().authorizationStatus
        guard Self.shouldStartAutomatically(savedChoice: defaults.object(forKey: "reader.routine") as? Bool,
                                            status: status) else { return }
        if status == .notDetermined {
            do {
                guard try await center.requestAuthorization(options: [.alert, .provisional]) else { return }
            } catch { message = error.localizedDescription; return }
        }
        guard defaults.object(forKey: "reader.routine") == nil else { return }
        enabled = true
        defaults.set(true, forKey: "reader.routine")
        await refreshTrips(library)
        await schedule(library)
    }

    func roadArrival(_ library: Library, at date: Date) async {
        guard enabled, date > .now else { return }
        trip = date
        UserDefaults.standard.set(date, forKey: "reader.trip")
        await schedule(library)
    }

    func record() {
        if enabled { routine.record(.now) }
    }

    func cancel() {
        generation += 1
        center.removePendingNotificationRequests(withIdentifiers: [key, travelKey])
        center.removeDeliveredNotifications(withIdentifiers: [key, travelKey])
        trip = nil
        UserDefaults.standard.removeObject(forKey: "reader.trip")
        requestedBook = nil
        calendarMessage = nil
        message = nil
    }

    func configure(_ library: Library, learn: Bool, travel: Date?) async {
        if learn || travel != nil {
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                    message = "Allow notifications for Reader in Settings to receive reminders."
                    return
                }
            } catch { message = error.localizedDescription; return }
        }
        cancel()
        enabled = learn
        UserDefaults.standard.set(learn, forKey: "reader.routine")
        if !learn {
            UserDefaults.standard.removeObject(forKey: "reader.visits")
            UserDefaults.standard.removeObject(forKey: "reader.zone")
        }
        trip = travel
        UserDefaults.standard.set(travel, forKey: "reader.trip")
        await schedule(library)
    }

    func schedule(_ library: Library) async {
        guard enabled || trip != nil else { return }
        generation += 1
        let revision = generation
        center.removePendingNotificationRequests(withIdentifiers: [key, travelKey])
        if let trip, trip <= Date.now {
            self.trip = nil
            UserDefaults.standard.removeObject(forKey: "reader.trip")
        }
        guard enabled || trip != nil else { return }
        if calendarEnabled { calendarMessage = nil }
        let candidates = library.files.filter {
            guard let state = library.places[$0.id] else { return false }
            return state.progress < 0.995 && FileManager.default.fileExists(atPath: library.url($0).path)
        }
        guard let book = candidates.max(by: {
            (library.places[$0.id]?.lastOpenedAt ?? .distantPast) < (library.places[$1.id]?.lastOpenedAt ?? .distantPast)
        }), let state = library.places[book.id] else {
            message = "Open an unfinished book on this iPhone to schedule a reminder."
            return
        }
        let arrival = enabled ? routine.afterTravel(now: .now, lastRead: state.updatedAt,
            previousZone: UserDefaults.standard.string(forKey: "reader.zone")) : nil
        if enabled { UserDefaults.standard.set(TimeZone.current.identifier, forKey: "reader.zone") }
        if let arrival, trip == nil {
            trip = arrival
            UserDefaults.standard.set(arrival, forKey: "reader.trip")
        }
        guard let date = trip ?? routine.next(after: .now, lastRead: state.updatedAt) else { return }
        let content = UNMutableNotificationContent()
        content.title = trip == nil ? "Time for a few pages?" : "Settled in?"
        content.body = "Continue " + book.title
        if trip != nil { content.body = "If you’re a passenger or have stopped, continue " + book.title }
        if book.pdf, let page = Int(state.locator.resourceID.dropFirst(5)) {
            content.body += " on page \(page + 1)"
        }
        content.userInfo = ["book": book.id.uuidString]
        content.interruptionLevel = .passive
        if enabled && calendarEnabled {
            let travelDate = await calendar.nextReminder(now: .now, lastRead: state.updatedAt)
            guard generation == revision else { return }
            calendarMessage = "No eligible trip in the next seven days."
            if let travelDate {
                let ride = UNMutableNotificationContent()
                ride.userInfo = content.userInfo
                ride.interruptionLevel = .passive
                ride.title = "Settled in for the trip?"
                ride.body = "If you’re a passenger, continue " + book.title
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, travelDate.timeIntervalSinceNow), repeats: false)
                do {
                    try await center.add(UNNotificationRequest(identifier: travelKey, content: ride, trigger: trigger))
                    guard generation == revision else { return }
                    calendarMessage = "Trip reminder " + travelDate.formatted(date: .abbreviated, time: .shortened)
                    if abs(travelDate.timeIntervalSince(date)) < 6 * 3600 {
                        message = nil
                        return
                    }
                } catch {
                    guard generation == revision else { return }
                    calendarMessage = error.localizedDescription
                }
            }
        }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
        do {
            try await center.add(UNNotificationRequest(identifier: key, content: content, trigger: trigger))
            if revision == generation { message = "Next reminder " + date.formatted(date: .abbreviated, time: .shortened) }
        } catch { if revision == generation { message = error.localizedDescription } }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if let raw = response.notification.request.content.userInfo["book"] as? String, let id = UUID(uuidString: raw) {
            Task { @MainActor in self.requestedBook = id }
        }
        completionHandler()
    }
}

struct ReminderSettings: View {
    let library: Library
    private let reminders = ReadingReminders.shared

    var body: some View {
        Form {
            Section {
                Toggle("Learn my reading times", isOn: Binding(get: { reminders.enabled }, set: { value in
                    Task { await reminders.configure(library, learn: value, travel: value ? reminders.trip : nil) }
                }))
            } footer: {
                Text("Starts at 7 PM and learns from the last four weeks on this phone. Routine reminders arrive between 8 AM and 9 PM. After a time zone change, Reader can suggest a break 45 minutes after you leave the app. Turning this off clears the history.")
            }
            Section {
                Toggle("Detect passenger trips", isOn: Binding(get: { reminders.calendarEnabled && reminders.enabled },
                    set: { value in Task { await reminders.setCalendar(value, library: library) } }))
                    .disabled(!reminders.enabled)
                if let note = reminders.calendarMessage { Text(note) }
            } header: { Text("Automatic travel reminders") } footer: {
                Text("With reading reminders on, Reader checks the next week of this iPhone’s calendars for flights, trains, buses and booked rides. It queues a quiet suggestion 25 minutes after a flight starts or 12 minutes into a ride. Open Reader after itinerary changes to refresh. Calendar details stay on this iPhone.")
            }
            RoadSettings()
            if let message = reminders.message { Text(message) }
            Text("Reminders can show the book title and page on your lock screen.")
        }.navigationTitle("Reading reminders")
    }
}
