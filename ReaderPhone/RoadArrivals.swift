import CoreLocation
import CoreMotion
import SwiftUI

struct TravelSample: Sendable {
    let time: Date
    let vehicle: Bool
    let stopped: Bool
}

enum RoadTrip {
    // Use time in a vehicle, not a single GPS speed reading or a traffic light stop.
    static func inTransit(_ samples: [TravelSample], now: Date, calendar: Calendar = .current) -> Bool {
        guard (8..<21).contains(calendar.component(.hour, from: now)),
              let last = samples.last, last.vehicle, !last.stopped else { return false }
        let cutoff = now.addingTimeInterval(-45 * 60)
        var end = now
        var moving: TimeInterval = 0
        for sample in samples.reversed() {
            guard sample.time <= end else { return false }
            let length = end.timeIntervalSince(max(sample.time, cutoff))
            if sample.vehicle && !sample.stopped { moving += length }
            else if length > 5 * 60 { break }
            if sample.time <= cutoff { break }
            end = sample.time
        }
        return moving >= 30 * 60
    }

    static func arrived(_ samples: [TravelSample], now: Date, calendar: Calendar = .current) -> Bool {
        guard (8..<21).contains(calendar.component(.hour, from: now)),
              let last = samples.last, last.stopped, !last.vehicle,
              now.timeIntervalSince(last.time) >= 5 * 60 else { return false }
        var driving: TimeInterval = 0
        var end = now
        var lastRide: Date?
        for sample in samples.reversed() {
            guard sample.time <= end else { return false }
            if sample.vehicle {
                if lastRide == nil {
                    guard now.timeIntervalSince(end) <= 60 * 60,
                          now.timeIntervalSince(end) >= 10 * 60 else { return false }
                }
                lastRide = sample.time
                driving += end.timeIntervalSince(sample.time)
            } else if let lastRide, lastRide.timeIntervalSince(sample.time) > 10 * 60 {
                break
            }
            end = sample.time
        }
        return driving >= 60 * 60
    }
}

@MainActor @Observable
final class RoadArrivals: NSObject, CLLocationManagerDelegate {
    static let shared = RoadArrivals()
    private let motion = CMMotionActivityManager()
    private let location = CLLocationManager()
    private weak var library: Library?
    private var querying = false
    private var monitoring = false
    private(set) var enabled = UserDefaults.standard.bool(forKey: "reader.road")
    private(set) var status = ""

    func attach(_ library: Library) {
        self.library = library
        location.delegate = self
        if enabled { refresh() }
    }

    func offerPersonalSetup() {
        #if READER_PERSONAL_REMINDERS
        if ReadingReminders.shared.enabled, !ReadingReminders.shared.requestingCalendar, UIApplication.shared.applicationState == .active,
           UserDefaults.standard.object(forKey: "reader.road") == nil {
            setEnabled(true)
        }
        #endif
    }

    private func stopMonitoring() {
        location.stopMonitoringVisits()
        location.stopMonitoringSignificantLocationChanges()
        monitoring = false
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(value, forKey: "reader.road")
        if !value {
            stopMonitoring()
            status = ""
            return
        }
        refresh()
    }

    func refresh() {
        guard enabled, ReadingReminders.shared.enabled else { stopMonitoring(); return }
        guard CMMotionActivityManager.isActivityAvailable() else {
            status = "Motion detection is unavailable on this device."
            return
        }
        switch CMMotionActivityManager.authorizationStatus() {
        case .denied, .restricted:
            stopMonitoring()
            status = "Allow Motion & Fitness in Settings to detect long rides."
            return
        case .authorized:
            switch location.authorizationStatus {
            case .notDetermined:
                if UIApplication.shared.applicationState == .active { location.requestAlwaysAuthorization() }
                return
            case .authorizedAlways:
                if !monitoring {
                    monitoring = true
                    location.startMonitoringVisits()
                    if CLLocationManager.significantLocationChangeMonitoringAvailable() {
                        location.startMonitoringSignificantLocationChanges()
                    }
                }
                status = "Checking for long rides and arrivals."
            default:
                stopMonitoring()
                status = "Checks when you open Reader. For background arrivals, allow Always in Location Settings."
            }
        default: break
        }
        guard !querying else { return }
        querying = true
        let now = Date.now
        motion.queryActivityStarting(from: now.addingTimeInterval(-6 * 3600), to: now, to: .main) { activities, error in
            let samples = activities?.map {
                TravelSample(time: $0.startDate, vehicle: $0.automotive && $0.confidence != .low,
                             stopped: $0.stationary && $0.confidence != .low)
            } ?? []
            let failed = error != nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                querying = false
                guard enabled else { return }
                if failed { status = "Motion history unavailable. Check Motion & Fitness in Settings."; return }
                if location.authorizationStatus == .notDetermined,
                   CMMotionActivityManager.authorizationStatus() == .authorized,
                   UIApplication.shared.applicationState == .active {
                    location.requestAlwaysAuthorization()
                }
                let moving = RoadTrip.inTransit(samples, now: now)
                guard moving || RoadTrip.arrived(samples, now: now), let library,
                      ReadingReminders.shared.enabled,
                      now.timeIntervalSince(UserDefaults.standard.object(forKey: "reader.lastRoad") as? Date ?? .distantPast) > 12 * 3600,
                      !library.places.values.contains(where: { now.timeIntervalSince($0.lastOpenedAt) < 3600 }) else { return }
                UserDefaults.standard.set(now, forKey: "reader.lastRoad")
                await ReadingReminders.shared.roadArrival(library, at: now.addingTimeInterval(60))
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // The system wake-up is enough. Never inspect or retain coordinates.
        Task { @MainActor in self.refresh() }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            if self.location.authorizationStatus != .notDetermined { self.refresh() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        guard visit.departureDate == .distantFuture else { return }
        Task { @MainActor in self.refresh() }
    }
}

struct RoadSettings: View {
    private let road = RoadArrivals.shared
    var body: some View {
        Section {
            Toggle("Long passenger rides", isOn: Binding(get: { road.enabled }, set: { road.setEnabled($0) }))
                .disabled(!ReadingReminders.shared.enabled)
            if !road.status.isEmpty { Text(road.status).font(.footnote) }
        } footer: {
            Text("Reader can quietly suggest a book after 30 minutes in a vehicle or after a long ride ends. Only read as a passenger. Motion stays on this phone. Always location access lets iOS wake Reader during trips. Reader never saves your route.")
        }
    }
}
