import SwiftUI
import UserNotifications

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
        await schedule(library)
    }

    func record() {
        if enabled { routine.record(.now) }
    }

    func cancel() {
        generation += 1
        center.removePendingNotificationRequests(withIdentifiers: [key])
        center.removeDeliveredNotifications(withIdentifiers: [key])
        trip = nil
        UserDefaults.standard.removeObject(forKey: "reader.trip")
        requestedBook = nil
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
        center.removePendingNotificationRequests(withIdentifiers: [key])
        if let trip, trip <= Date.now {
            self.trip = nil
            UserDefaults.standard.removeObject(forKey: "reader.trip")
        }
        guard enabled || trip != nil else { return }
        let candidates = library.files.filter {
            guard let state = library.places[$0.id] else { return false }
            return state.progress < 0.995 && FileManager.default.fileExists(atPath: library.url($0).path)
        }
        guard let book = candidates.max(by: {
            (library.places[$0.id]?.updatedAt ?? .distantPast) < (library.places[$1.id]?.updatedAt ?? .distantPast)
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
        if book.pdf, let page = Int(state.locator.resourceID.dropFirst(5)) {
            content.body += " on page \(page + 1)"
        }
        content.userInfo = ["book": book.id.uuidString]
        content.interruptionLevel = .passive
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
    @State private var departure = Date.now.addingTimeInterval(1800)

    var body: some View {
        Form {
            Section {
                Toggle("Learn my reading times", isOn: Binding(get: { reminders.enabled }, set: { value in
                    Task { await reminders.configure(library, learn: value, travel: reminders.trip) }
                }))
            } footer: {
                Text("Starts at 7 PM and learns from the last four weeks on this phone. One reminder at a time, between 8 AM and 9 PM. After a time zone change, Reader can suggest a break 45 minutes after you leave the app. Turning this off clears the history.")
            }
            Section {
                DatePicker("Remind me", selection: $departure, in: Date.now...)
                Button("Set trip reminder") {
                    Task { await reminders.configure(library, learn: reminders.enabled, travel: departure) }
                }
                if reminders.trip != nil {
                    Button("Cancel trip reminder") {
                        Task { await reminders.configure(library, learn: reminders.enabled, travel: nil) }
                    }
                }
            } header: { Text("Flight or passenger ride") } footer: {
                Text("Pick a time when you’ll be seated and free to read. Replaces the next routine reminder. Works offline without tracking your location.")
            }
            if let message = reminders.message { Text(message) }
            Text("Reminders can show the book title and page on your lock screen.")
        }.navigationTitle("Reading reminders")
    }
}
