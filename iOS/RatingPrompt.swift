import Foundation
import StoreKit
import UIKit

// The rating prompt of Cartogram (`michellzappa/factory` `standards/ratings.md`).
//
// Cartogram supports iOS 16. HouseKit needs iOS 17, so the app cannot take the package.
// This file is a copy of the HouseKitCore pacing engine and the HouseKitUI StoreKit call
// (HouseKit 0.3.0). Keep the names the same. Replace this file with the package when the iOS
// floor moves to 17.
//
// Satisfaction moment: the person saves a map to Photos (`GeneratorViewModel.saveToPhotos`).
// Other calls: `noteLaunch()` at app start, `recordError()` when `lastError` gets a value,
// `cancelPending()` when the app leaves the foreground. Pacing uses the house defaults.
//
// There is no sentiment gate, no "5 stars" copy and no gated feature. Only this file calls the
// StoreKit review API.

/// Pacing defaults. An app may tune `minEvents` and records the change in its own code.
struct RatingPromptConfig: Sendable, Equatable {
    let minInstallDays: Int
    let minEvents: Int
    let minActiveDays: Int
    let cooldownDays: Int
    let errorQuietHours: Int
    /// Seconds to wait after the last satisfaction event. A new event restarts the wait.
    let settleDelay: TimeInterval

    init(
        minInstallDays: Int = 3,
        minEvents: Int = 5,
        minActiveDays: Int = 2,
        cooldownDays: Int = 60,
        errorQuietHours: Int = 24,
        settleDelay: TimeInterval = 1.5
    ) {
        self.minInstallDays = minInstallDays
        self.minEvents = minEvents
        self.minActiveDays = minActiveDays
        self.cooldownDays = cooldownDays
        self.errorQuietHours = errorQuietHours
        self.settleDelay = settleDelay
    }

    static let houseDefault = RatingPromptConfig()
}

/// Device-local pacing state. It needs no backend sync.
protocol RatingPromptStore: AnyObject, Sendable {
    var firstLaunchAt: Date? { get set }
    var eventCount: Int { get set }
    var activeDayKeys: Set<String> { get set }
    var lastPromptAt: Date? { get set }
    var lastErrorAt: Date? { get set }
}

/// `UserDefaults`-backed store.
final class UserDefaultsRatingPromptStore: RatingPromptStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let prefix: String

    init(defaults: UserDefaults = .standard, prefix: String = "houseKit.ratingPrompt") {
        self.defaults = defaults
        self.prefix = prefix
    }

    private func key(_ name: String) -> String { "\(prefix).\(name)" }

    var firstLaunchAt: Date? {
        get { defaults.object(forKey: key("firstLaunchAt")) as? Date }
        set { defaults.set(newValue, forKey: key("firstLaunchAt")) }
    }

    var eventCount: Int {
        get { defaults.integer(forKey: key("eventCount")) }
        set { defaults.set(newValue, forKey: key("eventCount")) }
    }

    var activeDayKeys: Set<String> {
        get { Set(defaults.stringArray(forKey: key("activeDayKeys")) ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: key("activeDayKeys")) }
    }

    var lastPromptAt: Date? {
        get { defaults.object(forKey: key("lastPromptAt")) as? Date }
        set { defaults.set(newValue, forKey: key("lastPromptAt")) }
    }

    var lastErrorAt: Date? {
        get { defaults.object(forKey: key("lastErrorAt")) as? Date }
        set { defaults.set(newValue, forKey: key("lastErrorAt")) }
    }
}

/// In-memory store for unit tests.
final class InMemoryRatingPromptStore: RatingPromptStore, @unchecked Sendable {
    var firstLaunchAt: Date?
    var eventCount: Int = 0
    var activeDayKeys: Set<String> = []
    var lastPromptAt: Date?
    var lastErrorAt: Date?

    init() {}
}

/// Decides when to ask the OS for a rating. The OS owns the sheet and its yearly quota.
final class RatingPromptController: @unchecked Sendable {
    private let lock = NSLock()
    private let store: any RatingPromptStore
    private let config: RatingPromptConfig
    private let calendar: Calendar
    private let isSuppressed: @Sendable () -> Bool
    private let requestHandler: @Sendable () -> Void
    private var pending = false
    private var settleTask: Task<Void, Never>?

    /// - Parameters:
    ///   - isSuppressed: true in demo mode, UI tests, screenshot capture and any build outside
    ///     the store. The app passes this closure.
    ///   - requestHandler: asks the OS for the sheet.
    init(
        store: any RatingPromptStore = UserDefaultsRatingPromptStore(),
        config: RatingPromptConfig = .houseDefault,
        calendar: Calendar = Calendar(identifier: .gregorian),
        isSuppressed: @escaping @Sendable () -> Bool,
        requestHandler: @escaping @Sendable () -> Void
    ) {
        self.store = store
        self.config = config
        self.calendar = calendar
        self.isSuppressed = isSuppressed
        self.requestHandler = requestHandler
    }

    /// Stamps the first launch once.
    func noteLaunch(now: Date = Date()) {
        lock.withLock {
            if store.firstLaunchAt == nil { store.firstLaunchAt = now }
        }
    }

    /// Records a user-facing error. It starts the quiet window and drops a pending request.
    func recordError(now: Date = Date()) {
        lock.withLock {
            store.lastErrorAt = now
            cancelPendingLocked()
        }
    }

    /// Drops a request that waits for the settle delay (undo, leave, or other friction).
    func cancelPending() {
        lock.withLock { cancelPendingLocked() }
    }

    /// Records one satisfaction event. When every pacing rule passes, it asks the OS after
    /// `settleDelay`. Returns true when this event passed pacing.
    @discardableResult
    func recordSatisfaction(now: Date = Date(), suppressed: Bool? = nil) -> Bool {
        let blocked = suppressed ?? isSuppressed()
        let eligible: Bool = lock.withLock {
            if store.firstLaunchAt == nil { store.firstLaunchAt = now }
            store.eventCount += 1

            var days = store.activeDayKeys
            days.insert(dayKey(for: now))
            if days.count > 14 { days = Set(days.sorted().suffix(14)) }
            store.activeDayKeys = days

            guard !blocked, isEligibleLocked(now: now) else { return false }
            store.lastPromptAt = now
            pending = true
            return true
        }
        scheduleIfPending()
        return eligible
    }

    // MARK: Settle delay

    /// Waits `settleDelay` after the latest event, then asks the OS. Each new event restarts the wait.
    private func scheduleIfPending() {
        let delay = config.settleDelay
        lock.lock()
        guard pending else {
            lock.unlock()
            return
        }
        settleTask?.cancel()
        if delay <= 0 {
            pending = false
            settleTask = nil
            lock.unlock()
            requestHandler()
            return
        }
        settleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.firePending()
        }
        lock.unlock()
    }

    private func firePending() {
        let fire: Bool = lock.withLock {
            guard pending else { return false }
            pending = false
            settleTask = nil
            return true
        }
        if fire { requestHandler() }
    }

    private func cancelPendingLocked() {
        pending = false
        settleTask?.cancel()
        settleTask = nil
    }

    // MARK: Pacing

    private func isEligibleLocked(now: Date) -> Bool {
        guard let firstLaunchAt = store.firstLaunchAt else { return false }
        guard now.timeIntervalSince(firstLaunchAt) >= TimeInterval(config.minInstallDays) * 86_400 else { return false }
        guard store.eventCount >= config.minEvents else { return false }
        guard store.activeDayKeys.count >= config.minActiveDays else { return false }

        if let lastPromptAt = store.lastPromptAt,
            now.timeIntervalSince(lastPromptAt) < TimeInterval(config.cooldownDays) * 86_400
        {
            return false
        }
        if let lastErrorAt = store.lastErrorAt,
            now.timeIntervalSince(lastErrorAt) < TimeInterval(config.errorQuietHours) * 3_600
        {
            return false
        }
        return true
    }

    private func dayKey(for date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

// MARK: - StoreKit

extension RatingPromptController {
    /// A controller that asks the OS through StoreKit.
    static func native(
        store: any RatingPromptStore = UserDefaultsRatingPromptStore(),
        config: RatingPromptConfig = .houseDefault,
        isSuppressed: @escaping @Sendable () -> Bool
    ) -> RatingPromptController {
        RatingPromptController(
            store: store,
            config: config,
            isSuppressed: isSuppressed,
            requestHandler: { RatingPromptController.requestNativeReview() }
        )
    }

    /// Shows the OS rating sheet in the active window scene. Does nothing when no scene is active.
    static func requestNativeReview() {
        Task { @MainActor in
            let scenes = UIApplication.shared.connectedScenes
            guard
                let scene = scenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
                    ?? scenes.first(where: { $0 is UIWindowScene }) as? UIWindowScene
            else { return }
            AppStore.requestReview(in: scene)
        }
    }
}

// MARK: - The app's instance

/// The one rating prompt of the iOS app.
enum RatingPrompt {
    static let shared = RatingPromptController.native(isSuppressed: { isSuppressed })

    /// True in unit tests. Cartogram has no demo mode, no UI tests and no screenshot capture flag.
    /// The macOS app never takes this file: a direct download has no store page to rate.
    static var isSuppressed: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}
