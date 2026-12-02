import AVFAudio
import SwiftUI
import UIKit
import UserNotifications
import VisorCore

/// Last observed hardware readings. A fresh process always begins disconnected.
@MainActor
final class GlassesStatus: ObservableObject {
    @Published private(set) var link = "DISCONNECTED"
    @Published private(set) var batteryPercent: Int?
    @Published private(set) var casePercent: Int?
    @Published private(set) var worn: Bool?
    @Published private(set) var lastError: String?
    private let defaults = UserDefaults.standard
    private var connected = false
    private var hasAudio = false

    init() {
        batteryPercent = defaults.object(forKey: "visor.last.battery") as? Int
        casePercent = defaults.object(forKey: "visor.last.case") as? Int
        worn = defaults.object(forKey: "visor.last.worn") as? Bool
        lastError = defaults.string(forKey: "visor.last.error")
    }

    func recordError(_ message: String) {
        guard !message.isEmpty, lastError != message else { return }
        lastError = message
        defaults.set(message, forKey: "visor.last.error")
    }

    func update(_ state: GlassesState) {
        if link != state.link.rawValue { link = state.link.rawValue }
        if state.link == .lost { recordError(state.reason) }
        if state.link == .ready { setConnected(true) }
        if state.link == .lost || state.link == .disconnected { setConnected(false) }
        guard let device = state.device else { return }
        if let raw = device.battery?.percent, (0...100).contains(raw), batteryPercent != Int(raw) {
            let wasLow = batteryPercent.map { $0 < 20 } ?? false
            batteryPercent = Int(raw)
            defaults.set(Int(raw), forKey: "visor.last.battery")
            if !wasLow && raw < 20 { CompanionNotice.post("battery", "Glasses battery is below 20%.") }
        }
        if let reading = device.case {
            let value = reading.known ? reading.percent.map(Int.init) : nil
            if casePercent != value {
                casePercent = value
                defaults.set(value, forKey: "visor.last.case")
            }
        }
        if let value = device.worn, worn != value {
            worn = value
            defaults.set(value, forKey: "visor.last.worn")
        }
    }

    func disconnect() {
        link = "DISCONNECTED"
        setConnected(false)
    }

    private func setConnected(_ value: Bool) {
        guard connected != value else { return }
        connected = value
        CompanionNotice.post("link", value ? "Glasses connected." : "Glasses disconnected.")
        let audio = AVAudioSession.sharedInstance()
        do {
            if value {
                try audio.setCategory(.playback, mode: .default, options: .mixWithOthers)
                try audio.setActive(true)
                hasAudio = true
            } else if hasAudio {
                try audio.setActive(false, options: .notifyOthersOnDeactivation)
                hasAudio = false
            }
        } catch { recordError("Audio session: " + error.localizedDescription) }
    }
}

enum CompanionNotice {
    static func requestPermission() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert])
    }

    static func post(_ category: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = "Visor"
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "visor." + category,
            content: content, trigger: nil), withCompletionHandler: nil)
    }
}

/// A finite execution extension for one spoken turn, released on completion or expiration.
@MainActor
final class AnswerBackgroundTime {
    private var id: UIBackgroundTaskIdentifier = .invalid
    init(onExpiry: @escaping @MainActor () -> Void) {
        id = UIApplication.shared.beginBackgroundTask(withName: "Visor spoken answer") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.id != .invalid else { return }
                onExpiry()
                self.end()
            }
        }
    }
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
