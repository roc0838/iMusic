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
        /// Day key ("yyyy-MM-dd") of the last counted failure. Consecutive
        /// failures are counted per calendar day: 2.1.6 counted per run, and a
        /// foreground loop (12:47 auto → 12:52 manual → 12:54 auto) turned
        /// three runs in ten minutes into "3 consecutive failures" and
        /// auto-disabled four sources the user never asked to remove.
        /// Optional so records written by 2.1.6 still decode.
        var lastFailureDay: String? = nil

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

    /// Set by the source manager page. While it is on screen the automatic
    /// sweep stays away: loading 70+ JavaScript contexts on the main thread
    /// is exactly what made scrolling that page stutter, and starting a run
    /// the moment the page opens looked like "it checks every time I open it".
    var isSourceManagerVisible = false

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
    /// Written when a run starts, so an interrupted sweep (cancelled, budget
    /// cut, app killed) is not repeated on the next foreground. Without it a
    /// run that never reached its summary re-armed itself every time.
    private static let attemptKey = "lx.health.lastAttemptAt"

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
        Self.repairSameDayAutoDisablesIfNeeded(records: &records)
        persist()
    }

    /// 2.1.6 counted consecutive failures per *run*. A trigger bug ran the
    /// sweep three times in ten minutes, which looked like "3 consecutive
    /// failures" and auto-disabled four healthy sources. Repair once on
    /// upgrade: any source that was auto-disabled is re-enabled and its
    /// counter reset. 2.1.6 shipped hours before this build, so every such
    /// record came from that bug.
    private static func repairSameDayAutoDisablesIfNeeded(records: inout [String: Record]) {
        let flagKey = "lx.health.repairedSameDayDisables.v1"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: flagKey) else { return }
        defaults.set(true, forKey: flagKey)

        let store = LXSourceStore.shared
        var repaired = 0
        for (id, entry) in records where entry.disabled {
            var updated = entry
            updated.disabled = false
            updated.consecutiveFailures = 0
            updated.lastFailureDay = nil
            updated.message = "已恢复（旧版误禁用）"
            records[id] = updated
            if store.sources.contains(where: { $0.id == id }), !store.isEnabled(id) {
                store.setEnabled(id, enabled: true)
            }
            repaired += 1
        }
        if repaired > 0 {
            DiagnosticLogger.shared.warning(
                "音源自动体检: 已恢复 \(repaired) 个被旧版误禁用的音源",
                category: "plugin"
            )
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

    /// True when no check has finished since the most recent 03:00.
    ///
    /// 2.1.6 keyed this on `trigger == "auto"`, so a manual run left the
    /// summary marked "manual", the next foreground looked due again, and the
    /// app re-ran the whole 71-source sweep every time the page was opened
    /// (12:47 auto → 12:52 manual → 12:54 auto in the device log). Any
    /// completed run today now satisfies the daily check, and an *attempted*
    /// run also suppresses a retry until the next anchor.
    func isDueForDailyCheck(now: Date = Date()) -> Bool {
        guard autoCheckEnabled else { return false }
        let anchor = Self.lastAnchor(after: now)
        if let last = lastSummary, last.checkedAt >= anchor { return false }
        if let attempted = Self.lastAttemptAt, attempted >= anchor { return false }
        return true
    }

    private static var lastAttemptAt: Date? {
        get { UserDefaults.standard.object(forKey: attemptKey) as? Date }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: attemptKey)
            } else {
                UserDefaults.standard.removeObject(forKey: attemptKey)
            }
        }
    }

    /// Entry point for the foreground catch-up and the background window.
    /// Runs only when the daily check is due, never concurrently, and never
    /// while the source manager is on screen (that page must stay scrollable).
    public func runIfDue(trigger: String = "auto", budget: TimeInterval? = nil) async {
        guard !isSourceManagerVisible else { return }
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
        Self.lastAttemptAt = Date()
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
        // Mutating the @Published dictionary once per source re-evaluated the
        // whole 71-row source manager 71 times per sweep. Results are staged
        // here and published once at the end; progressText carries the live
        // feedback (and is itself throttled below).
        var stagedRecords = records

        for (index, source) in sources.enumerated() {
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed >= totalBudget {
                for rest in sources.dropFirst(index) {
                    skippedCount += 1
                    stagedRecords[rest.id] = Record(
                        status: .skipped,
                        message: "预算用尽，未检测",
                        detail: nil,
                        checkedAt: Date(),
                        consecutiveFailures: stagedRecords[rest.id]?.consecutiveFailures ?? 0,
                        demoted: false,
                        disabled: false,
                        trigger: trigger
                    )
                }
                DiagnosticLogger.shared.warning(
                    "音源自动体检预算用尽（\(Int(elapsed))s），剩余 \(sources.count - index) 个跳过",
                    category: "plugin"
                )
                break
            }

            // A sweep loads one JavaScript context per source on the main
            // thread. If the user opens the source manager mid-run, stop
            // instead of fighting their scrolling; the manual button remains
            // available and the unfinished sources are simply not counted.
            if trigger != "manual", isSourceManagerVisible {
                DiagnosticLogger.shared.info(
                    "音源自动体检让位：音源页已打开，已检 \(index)/\(sources.count)，剩余不计数",
                    category: "plugin"
                )
                break
            }

            // Throttled: updating this every source also re-rendered the page
            // 71 times during a sweep.
            if index % 3 == 0 {
                progressText = "正在检测 \(index + 1)/\(sources.count)：\(source.name)"
            }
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
                // Consecutive failures are counted once per calendar day, not
                // once per run. 2.1.6 counted per run, so three sweeps inside
                // ten minutes (the trigger bug above) looked like three bad
                // days and auto-disabled sources that were fine.
                let previous = stagedRecords[source.id]
                let today = Self.dayKey(Date())
                var consecutiveFailures = previous?.consecutiveFailures ?? 0
                switch result.status {
                case .unavailable:
                    if previous?.lastFailureDay != today {
                        consecutiveFailures += 1
                    }
                case .available:
                    consecutiveFailures = 0
                case .requiresTrack:
                    // "Could not verify" is not evidence of health. Keep the
                    // counter as-is instead of clearing yesterday's failures.
                    break
                }
                stagedRecords[source.id] = Record(
                    status: Status(result.status),
                    message: result.message,
                    detail: Self.truncated(result.detail),
                    checkedAt: Date(),
                    consecutiveFailures: consecutiveFailures,
                    demoted: false,
                    disabled: false,
                    trigger: trigger,
                    lastFailureDay: result.status == .unavailable
                        ? today
                        : previous?.lastFailureDay
                )
                DiagnosticLogger.shared.info(
                    "音源自动体检 \(source.name) → \(result.message)（连续失败 \(consecutiveFailures) 天）",
                    category: "plugin"
                )
            }
        }

        records = stagedRecords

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

    /// Local calendar day key used to count failures once per day. Local time
    /// (not UTC) matches the 03:00 anchor the user thinks in.
    static func dayKey(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
#endif
