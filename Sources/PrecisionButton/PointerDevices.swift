import CoreGraphics
import Foundation
import IOKit

/// Which pointing device a tap-handled button mapping listens to.
///
/// Devices outside the Logitech family speak no HID++, so the only way to
/// tell them apart is the HID service that sent each event.
enum DeviceScope: String, Codable, CaseIterable, Identifiable {
    case all
    case keychronT1HE

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: L("すべてのデバイス")
        case .keychronT1HE: "Keychron T1 HE"
        }
    }

    /// nil means every device, so there is nothing to look up.
    fileprivate var identities: [(vendorID: Int, productID: Int)]? {
        switch self {
        case .all: nil
        // 0xD084 is the mouse itself over Bluetooth or cable. Through the
        // Keychron Link-KM receiver (0xD026) it reports the receiver's IDs
        // instead, and nothing in the registry names the paired mouse, so
        // any mouse on a Link-KM counts as the T1 HE.
        case .keychronT1HE: [(0x3434, 0xD084), (0x3434, 0xD026)]
        }
    }
}

enum PointerDevices {
    /// Undocumented: every mouse event carries the registry ID of the
    /// IOHIDEventService that produced it here. Measured on macOS 27 — a T1 HE
    /// right click reported 0x10002363A, exactly its service in `hidutil list`.
    static let senderField = CGEventField(rawValue: 87)!

    static func sender(of event: CGEvent) -> UInt64 {
        UInt64(bitPattern: event.getIntegerValueField(senderField))
    }

    /// Registry IDs of the pointer services that belong to `scope` right now.
    /// Empty when the device is not connected; nil for `.all`.
    static func serviceIDs(for scope: DeviceScope) -> Set<UInt64>? {
        guard let identities = scope.identities else { return nil }
        return serviceIDs(matching: identities.map { ["VendorID": $0.vendorID, "ProductID": $0.productID] })
    }

    /// Every Logitech pointer, receivers included. Which trackball sits behind
    /// a receiver is not known from here, only that something moved on it.
    static func logitechServiceIDs() -> Set<UInt64> {
        serviceIDs(matching: [["VendorID": 0x046D]])
    }

    private static func serviceIDs(matching identities: [[String: Int]]) -> Set<UInt64> {
        var ids: Set<UInt64> = []
        for identity in identities {
            let matching = IOServiceMatching("IOHIDEventService") as NSMutableDictionary
            matching[kIOPropertyMatchKey] = identity.merging(["PrimaryUsagePage": 1, "PrimaryUsage": 2]) { $1 }
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { continue }
            while case let service = IOIteratorNext(iterator), service != 0 {
                var id: UInt64 = 0
                if IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS { ids.insert(id) }
                IOObjectRelease(service)
            }
            IOObjectRelease(iterator)
        }
        return ids
    }
}

/// Decides when trackball activity is worth acting on.
///
/// A trackball that sleeps answers nothing, and the receiver does not say
/// when it wakes. Its own pointer events do: the first one after a pause, or
/// any while no trackball has been identified yet, is the moment to ask.
struct TrackballActivityGate {
    /// A pause this long may have been a sleep, which can drop the diversion.
    static let idleSeconds: Double = 30
    /// While nothing is identified, how often activity may trigger a question.
    static let awaitingIntervalSeconds: Double = 1

    var awaitingDevice = true
    private var lastActivity: Double?
    private var lastReport: Double?

    mutating func shouldReport(at now: Double) -> Bool {
        let pause = lastActivity.map { now - $0 } ?? .infinity
        lastActivity = now
        let sinceReport = lastReport.map { now - $0 } ?? .infinity
        guard awaitingDevice ? sinceReport >= Self.awaitingIntervalSeconds : pause >= Self.idleSeconds else { return false }
        lastReport = now
        return true
    }
}
