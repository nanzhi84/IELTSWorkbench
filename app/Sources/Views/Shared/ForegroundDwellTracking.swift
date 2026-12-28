import AppKit
import Foundation

public struct ActiveUptimeClock: Equatable, Sendable {
    public private(set) var accumulatedSec: TimeInterval = 0
    public private(set) var resumeUptime: TimeInterval?

    public init() {}

    public mutating func reset(
        isCounting: Bool = false,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        accumulatedSec = 0
        resumeUptime = isCounting ? now : nil
    }

    public mutating func sync(
        isCounting: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        if isCounting {
            if resumeUptime == nil {
                resumeUptime = now
            }
        } else {
            flush(now: now)
        }
    }

    public mutating func flush(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let started = resumeUptime else { return }
        accumulatedSec += max(0, now - started)
        resumeUptime = nil
    }

    public func elapsedDurationMs(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Int {
        let runningSec = resumeUptime.map { max(0, now - $0) } ?? 0
        return Int(max(0, (accumulatedSec + runningSec) * 1000.0).rounded())
    }

    public mutating func finishDurationMs(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Int {
        flush(now: now)
        let durationMs = Int(max(0, accumulatedSec * 1000.0).rounded())
        accumulatedSec = 0
        return durationMs
    }
}

@MainActor
public final class ForegroundDwellObserver {
    public private(set) var isAppActive = true
    public private(set) var isWindowVisible = true
    public private(set) var isTabActive: Bool?

    private var onForegroundChanged: (() -> Void)?
    private var onBackgrounded: (() -> Void)?
    private var onTerminate: (() -> Void)?
    private let tokenBox = UncheckedSendableBox<UInt64?>(nil)

    public init(tracksTabActivity: Bool = false) {
        self.isTabActive = tracksTabActivity ? true : nil
    }

    public var isForegroundActive: Bool {
        isAppActive && isWindowVisible && (isTabActive ?? true)
    }

    deinit {
        let box = tokenBox
        dsRunOnMain { MainActor.assumeIsolated { Self.unregister(box) } }
    }

    private static func unregister(_ box: UncheckedSendableBox<UInt64?>) {
        guard let token = box.value else { return }
        box.value = nil
        ObservabilityLifecycleBridge.shared.unregister(token)
    }

    public func attach(
        isTabActive: Bool? = nil,
        onForegroundChanged: @escaping () -> Void,
        onBackgrounded: (() -> Void)? = nil,
        onTerminate: (() -> Void)? = nil
    ) {
        if let isTabActive {
            self.isTabActive = isTabActive
        }
        self.onForegroundChanged = onForegroundChanged
        self.onBackgrounded = onBackgrounded
        self.onTerminate = onTerminate

        isAppActive = NSApp?.isActive ?? true
        let activeWindow = NSApp?.keyWindow ?? NSApp?.mainWindow ?? NSApp?.windows.first(where: { $0.canBecomeMain })
        let liveVisible = !(NSApp?.isHidden ?? false) && !(activeWindow?.isMiniaturized ?? false)
        isWindowVisible = ObservabilityLifecycleBridge.shared.isWindowVisible && liveVisible
        onForegroundChanged()

        guard tokenBox.value == nil else { return }
        tokenBox.value = ObservabilityLifecycleBridge.shared.register(
            onResignActive: { [weak self] in
                guard let self else { return }
                self.isAppActive = false
                self.onForegroundChanged?()
                self.onBackgrounded?()
            },
            onBecomeActive: { [weak self] in
                guard let self else { return }
                self.isAppActive = true
                self.onForegroundChanged?()
            },
            onVisibilityChanged: { [weak self] visible in
                guard let self else { return }
                self.isWindowVisible = visible
                self.onForegroundChanged?()
                if !visible {
                    self.onBackgrounded?()
                }
            },
            onTerminate: { [weak self] in
                self?.onTerminate?()
            }
        )
    }

    public func setTabActive(_ active: Bool, notify: Bool = true) {
        isTabActive = active
        if notify {
            onForegroundChanged?()
        }
    }

    public func detach() {
        onForegroundChanged = nil
        onBackgrounded = nil
        onTerminate = nil
        Self.unregister(tokenBox)
    }
}
