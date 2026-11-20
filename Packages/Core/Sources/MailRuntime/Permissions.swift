import CoreServices
import EventKit
import Foundation
import MailModel

/// Live permission checks for `server_status` (PRD §8). No check shows a prompt.
enum Permissions {
    /// Full Disk Access: whether this process can read Mail's Envelope Index (TCC denies the read otherwise).
    static func fullDiskAccess(envelopeIndexPath: String) -> PermissionState {
        guard FileManager.default.fileExists(atPath: envelopeIndexPath) else { return .unknown }
        guard let handle = FileHandle(forReadingAtPath: envelopeIndexPath) else { return .denied }
        defer { try? handle.close() }
        do {
            _ = try handle.read(upToCount: 16)
            return .granted
        } catch {
            return .denied
        }
    }

    /// Automation of Mail, without asking: granted, denied, not yet asked, or unknown while Mail is not running.
    static func automationMail() -> PermissionState {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.mail")
        guard let desc = target.aeDesc else { return .unknown }
        let status = AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, false)
        switch status {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
        default: return .unknown  // procNotFound (-600): Mail is not running
        }
    }

    /// Reminders, for follow-up reminders (decision 0022), without asking.
    static func reminders() -> PermissionState {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: .granted
        case .denied, .restricted, .writeOnly: .denied
        case .notDetermined: .notDetermined
        @unknown default: .unknown
        }
    }

    /// Calendar, as `check_invite` sees it (decision 0025).
    static func calendar(_ access: CalendarAccess) -> PermissionState {
        switch access {
        case .granted: .granted
        case .denied: .denied
        case .notDetermined: .notDetermined
        case .unavailable: .unknown
        }
    }

    /// Contacts, as the people tools see it (decision 0021).
    static func contacts(_ access: ContactsAccess) -> PermissionState {
        switch access {
        case .granted: .granted
        case .denied: .denied
        case .notDetermined: .notDetermined
        case .unavailable: .unknown
        }
    }
}
