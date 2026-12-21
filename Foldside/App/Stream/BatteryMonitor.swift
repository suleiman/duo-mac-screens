import Combine
import Foundation
import UIKit

/// Watches the phone's power state and says when the live stream should ease off to save battery:
/// iOS Low Power Mode is on, or the battery is unplugged and at/below the user's threshold. It
/// restores full quality once the phone is charging or the battery has climbed back above the
/// threshold plus a margin — so hovering right at the line can't flip the stream back and forth
/// (hysteresis). `SessionController` observes `easeOff` and feeds a cap into the stream.
@MainActor
final class BatteryMonitor {
    /// True while the stream should ease off. Published, so a transition drives the cap; the
    /// current value is delivered on subscription, so the first connect already honours it.
    @Published private(set) var easeOff = false

    /// The ease-off decision as a publisher (the current value arrives on subscription).
    var easeOffPublisher: AnyPublisher<Bool, Never> { $easeOff.eraseToAnyPublisher() }

    /// How far above the threshold the battery must recover before full quality returns.
    private static let hysteresis = 0.10

    private let thresholdFraction: Double
    private var observers: [NSObjectProtocol] = []

    init(thresholdPercent: Int) {
        thresholdFraction = Double(min(max(thresholdPercent, 5), 95)) / 100
        UIDevice.current.isBatteryMonitoringEnabled = true
        easeOff = evaluate(whileEasedOff: false)

        let center = NotificationCenter.default
        for name: Notification.Name in [.NSProcessInfoPowerStateDidChange,
                                        UIDevice.batteryLevelDidChangeNotification,
                                        UIDevice.batteryStateDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            })
        }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private func update() {
        let next = evaluate(whileEasedOff: easeOff)
        if next != easeOff { easeOff = next }
    }

    /// Decides whether to ease off now. `whileEasedOff` carries the current state so the two
    /// edges differ: it takes a drop to the threshold to ease off, but a recovery past the
    /// threshold plus the margin to come back.
    private func evaluate(whileEasedOff: Bool) -> Bool {
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return true }
        let device = UIDevice.current
        // Charging or full: no need to ration the battery.
        if device.batteryState == .charging || device.batteryState == .full { return false }
        let level = Double(device.batteryLevel) // 0...1, or negative when still unknown
        guard level >= 0 else { return whileEasedOff } // unknown: keep the current decision
        return whileEasedOff ? level < thresholdFraction + Self.hysteresis : level <= thresholdFraction
    }
}
