#if os(iOS)
import Foundation
import SwiftUI

/// Daily health monitor for every enabled playback source.
///
/// A dead source costs every resolve a wasted probe round (the 2026-11 logs
/// showed 48 token failures from one expired source per day). This monitor
/// probes each enabled source once a day — at 03:00 local time, either from a
/// background refresh window or as a catch-up run on the first foreground
/// after 03:00 — and then:
///  1. moves failed sources to the end of the enabled list (fallback order),
///  2. optionally disables sources after 3 consecutive failures.
///
/// Checks reuse `LXUserAPIService.checkSource`, which runs each source in an
/// isolated JavaScript context, so playback and the shared source context are
/// never disturbed.
/// Public because the app-shell target (KumoneIOSApp) schedules the nightly
/// run from its BGAppRefresh handler; everything else stays internal.
@MainActor
public final class LXSourceHealthMonitor: ObservableObject {
    public static let shared = LXSourceHealthMonitor()

    /// Local hour the daily check is anchored to. iOS cannot wake the app at
    /// an exact wall-clock time, so both the background window and the
    /// foreground catch-up treat ">= 03:00, not checked since" as due.
    public static let autoCheckHour = 3

    enum Status: String, Codable {
        case available
        case unavailable
        case requiresTrack
        case skipped

        var isFailure: Bool { self == .unavailable }

        /// Maps the isolated-context probe result onto the monitor's own
        /// status vocabulary.
        init(_ check: LXUserAPIService.SourceCheckResult.Status) {
            switch check {
            case .available: self = .available
            case .unavailable: self = .unavailable
            case .requiresTrack: self = .requiresTrack
            }
        }
    }

    struct Record: Codable, Equatable {
        var status: Status
        var message: String
        var detail: String?
        var checkedAt: Date
        var consecutiveFailures: Int
        var demoted: Bool
        var disabled: Bool
        var trigger: String

        var isAvailable: Bool { status == .available }
    }

    struct Summary: Codable, Equatable {
        var checkedAt: Date
        var availableCount: Int
        var failedCount: Int
        var skippedCount: Int
        var adjustedCount: Int
        var trigger: String
    }

    // MARK: Published state

    @Published private(set) var records: [String: Record] = [:]
    @Published private(set) var lastSummary: Summary?
    @Published private(set) var isRunning = false
    @Published private(set) var progressText = ""

    // MARK: Settings (persisted, user-visible switches)

    @Published var autoCheckEnabled: Bool {
        didSet { UserDefaults.standard.set(autoCheckEnabled, forKey: Self.autoCheckEnabledKey) }
    }
    @Published var autoDemoteEnabled: Bool {
        didSet { UserDefaults.standard.set(autoDemoteEnabled, forKey: Self.autoDemoteEnabledKey) }
    }
    @Published var autoDisableEnabled: Bool {
        didSet { UserDefaults.standard.set(autoDisableEnabled, forKey: Self.autoDisableEnabledKey) }
    }

    static let autoCheckEnabledKey = "lx.health.autoCheckEnabled"
    static let autoDemoteEnabledKey = "lx.health.autoDemoteEnabled"
    static let autoDisableEnabledKey = "lx.health.autoDisableEnabled"
    static let autoDisableThreshold = 3

    private static let recordsKey = "lx.health.records"
    private static let summaryKey = "lx.health.lastSummary"

    /// The manual button is allowed a generous ceiling; the background window
    /// gets a small one because iOS expires BGAppRefreshTask quickly (~30 s).
    private let manualTotalBudget: TimeInterval = 600
    private let backgroundTotalBudget: TimeInterval = 25
    /// External per-source cap. `checkSource` already caps an LX probe at 20 s
    /// internally, so this only stops a wedged script from eating the budget.
    private let perSourceTimeout: TimeInterval = 25

    private init() {
        let defaults = UserDefaults.standard
        autoCheckEnabled = defaults.object(forKey: Self.autoCheckEnabledKey) as? Bool ?? true
        autoDemoteEnabled = defaults.object(forKey: Self.autoDemoteEnabledKey) as? Bool ?? true
        autoDisableEnabled = defaults.object(forKey: Self.autoDisableEnabledKey) as? Bool ?? false
        if let data = defaults.data(forKey: Self.recordsKey),
           let decoded = try? JSONDecoder().decode([String: Record].self, from: data) {
            records = decoded
        }
        if let data = defaults.data(forKey: Self.summaryKey),
           let decoded = try? JSONDecoder().decode(Summary.self, from: data) {
            lastSummary = decoded
        }
    }

    // MARK: Daily due logic

    /// The most recent 03:00 local time at or before `now`.
    static func lastAnchor(after date: Date = Date()) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var components = calendar.dateComponents([.year, .month, .day], from: date)
        components.hour = autoCheckHour
        components.minute = 0
        let today = calendar.date(from: components) ?? date
        return today <= date ? today : (calendar.date(byAdding: .day, value: -1, to: today) ?? date)
    }

    /// Seconds until the next 03:00, clamped to at least 15 minutes so the
    /// BGTaskScheduler request is never rejected for being in the past.
    public static func secondsUntilNextAnchor(from date: Date = Date()) -> TimeInterval {
        let last = lastAnchor(after: date)
        let next = last.addingTimeInterval(24 * 60 * 60)
        return max(15 * 60, next.timeIntervalSince(date))
    }

    /// True when the daily check has not run since the most recent 03:00.
    func isDueForDailyCheck(now: Date = Date()) -> Bool {
        guard autoCheckEnabled else { return false }
        guard let last = lastSummary, last.trigger == "auto" else { return true }
        return last.checkedAt < Self.lastAnchor(after: now)
    }

    /// Entry point for the foreground catch-up and the background window.
    /// Runs only when the daily check is due, never concurrently.
    public func runIfDue(trigger: String = "auto", budget: TimeInterval? = nil) async {
        guard isDueForDailyCheck() else { return }
        await runHealthCheck(trigger: trigger, budget: budget ?? backgroundTotalBudget)
    }

    // MARK: Health check run

    /// Probes every enabled source in playback priority order. The selected
    /// source is checked first because it also plays first.
    func runHealthCheck(trigger: String, budget: TimeInterval? = nil) async {
        guard !isRunning else { return }
        let store = LXSourceStore.shared
        let sources = store.playbackSources
        guard !sources.isEmpty else { return }

        isRunning = true
        let totalBudget = budget ?? manualTotalBudget
        let startedAt = Date()
        DiagnosticLogger.shared.info(
            "音源自动体检开始: trigger=\(trigger) sources=\(sources.count) budget=\(Int(totalBudget))s",
            category: "plugin"
        )

        var availableCount = 0
        var failedCount = 0
        var skippedCount = 0
        var adjustedCount = 0
        var failedIDs: [String] = []

        for (index, source) in sources.enumerated() {
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed >= totalBudget {
                for rest in sources.dropFirst(index) {
                    skippedCount += 1
                    record(
                        Record(
                            status: .skipped,
                            message: "预算用尽，未检测",
                            detail: nil,
                            checkedAt: Date(),
                            consecutiveFailures: records[rest.id]?.consecutiveFailures ?? 0,
                            demoted: false,
                            disabled: false,
                            trigger: trigger
                        ),
                        for: rest.id
                    )
                }
                DiagnosticLogger.shared.warning(
                    "音源自动体检预算用尽（\(Int(elapsed))s），剩余 \(sources.count - index) 个跳过",
                    category: "plugin"
                )
                break
            }

            progressText = "正在检测 \(index + 1)/\(sources.count)：\(source.name)"
            let result = await checkWithTimeout(source)

            switch result?.status {
            case .available:
                availableCount += 1
            case .unavailable:
                failedCount += 1
                failedIDs.append(source.id)
            case .requiresTrack, .none:
                skippedCount += 1
            }

            if let result {
                let previousFailures = records[source.id]?.consecutiveFailures ?? 0
                let consecutiveFailures = result.status == .unavailable ? previousFailures + 1 : 0
                record(
                    Record(
                        status: Status(result.status),
                        message: result.message,
                        detail: Self.truncated(result.detail),
                        checkedAt: Date(),
                        consecutiveFailures: consecutiveFailures,
                        demoted: false,
                        disabled: false,
                        trigger: trigger
                    ),
                    for: source.id
                )
                DiagnosticLogger.shared.info(
                    "音源自动体检 \(source.name) → \(result.message)（连续失败 \(consecutiveFailures)）",
                    category: "plugin"
                )
            }
        }

        if autoDemoteEnabled || autoDisableEnabled {
            adjustedCount = applyAutoAdjustments(failedIDs: failedIDs)
        }

        lastSummary = Summary(
            checkedAt: Date(),
            availableCount: availableCount,
            failedCount: failedCount,
            skippedCount: skippedCount,
            adjustedCount: adjustedCount,
            trigger: trigger
        )
        persist()
        progressText = ""
        isRunning = false
        DiagnosticLogger.shared.info(
            "音源自动体检结束: 可用 \(availableCount) · 失败 \(failedCount) · 跳过 \(skippedCount) · 调整 \(adjustedCount)（\(Int(Date().timeIntervalSince(startedAt)))s）",
            category: "plugin"
        )
    }

    /// Applies the demote/disable policy to the failed sources collected
    /// during the run. Returns the number of sources whose configuration
    /// changed.
    private func applyAutoAdjustments(failedIDs: [String]) -> Int {
        guard !failedIDs.isEmpty else { return 0 }
        let store = LXSourceStore.shared
        var adjusted = 0

        for id in failedIDs {
            let failures = records[id]?.consecutiveFailures ?? 0

            // Auto-disable only after repeated failures so one bad night does
            // not remove a source the user still wants.
            if autoDisableEnabled, failures >= Self.autoDisableThreshold {
                let disabled = store.autoDisableIfAllowed(id)
                if disabled {
                    if var entry = records[id] {
                        entry.disabled = true
                        entry.message = "连续 \(failures) 次失败，已自动禁用"
                        records[id] = entry
                    }
                    adjusted += 1
                    DiagnosticLogger.shared.warning(
                        "音源自动体检: \(id) 连续 \(failures) 次失败，已自动禁用",
                        category: "plugin"
                    )
                    continue
                }
            }

            if autoDemoteEnabled {
                let demoted = store.demoteToLast(id)
                if demoted {
                    if var entry = records[id] {
                        entry.demoted = true
                        records[id] = entry
                    }
                    adjusted += 1
                    DiagnosticLogger.shared.warning(
                        "音源自动体检: \(id) 检测失败，已移到启用列表末尾",
                        category: "plugin"
                    )
                } else if store.selectedID == id {
                    DiagnosticLogger.shared.warning(
                        "音源自动体检: 首选音源 \(id) 未通过体检，但已是唯一启用源，保持不变",
                        category: "plugin"
                    )
                }
            }
        }
        if adjusted > 0 {
            DiagnosticLogger.shared.info(
                "音源自动体检: 本次共调整 \(adjusted) 个音源的配置",
                category: "plugin"
            )
        }
        return adjusted
    }

    /// Runs one isolated-context check with an external timeout so a wedged
    /// script cannot stall the whole run. `checkSource` honours cooperative
    /// cancellation, so cancelling the wrapper task also aborts the probe.
    private func checkWithTimeout(_ source: LXSourceStore.Source) async -> LXUserAPIService.SourceCheckResult? {
        let service = LXUserAPIService.shared
        let work = Task { await service.checkSource(source) }
        let timeout = Task {
            try? await Task.sleep(nanoseconds: UInt64(perSourceTimeout * 1_000_000_000))
            work.cancel()
        }
        let result = await work.value
        timeout.cancel()
        return result
    }

    private func record(_ entry: Record, for id: String) {
        records[id] = entry
    }

    private func persist() {
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.recordsKey)
        }
        if let summary = lastSummary,
           let data = try? JSONEncoder().encode(summary) {
            defaults.set(data, forKey: Self.summaryKey)
        }
    }

    private static func truncated(_ text: String?, limit: Int = 220) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}
#endif
