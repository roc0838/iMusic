"""Static guards for the nightly source health monitor (2.1.6).

These checks pin down the behaviours that make the 03:00 auto-check safe:
isolated-context probes, a due-time gate that runs at most once per day,
demote-before-disable ordering, and hooks that never block the play path.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "platforms" / "ios" / "Sources" / "Kumone"
APP_SHELL = ROOT / "platforms" / "ios" / "ios" / "KumoneIOS"

MONITOR = SOURCES / "Core" / "API" / "LXSourceHealthMonitor.swift"
STORE = SOURCES / "Core" / "Storage" / "LXSourceStore.swift"
MANAGER = SOURCES / "Features" / "Pages" / "LXSourceManagerView.swift"
MAIN_WINDOW = SOURCES / "Features" / "IOSMainWindow.swift"
APP_DELEGATE = APP_SHELL / "KumoneIOSApp.swift"
XCCONFIG = ROOT / "platforms" / "ios" / "ios" / "Config" / "Shared.xcconfig"


class SourceHealthMonitorTests(unittest.TestCase):
    def test_monitor_exists_and_anchors_daily_check_at_three_am(self):
        text = MONITOR.read_text(encoding="utf-8")
        self.assertIn("static let autoCheckHour = 3", text)
        self.assertIn("func isDueForDailyCheck", text)
        self.assertIn("func runIfDue", text)
        self.assertIn("secondsUntilNextAnchor", text)

    def test_daily_check_runs_at_most_once_per_anchor(self):
        text = MONITOR.read_text(encoding="utf-8")
        # The due gate must compare the last completed run *and* the last
        # attempt against the most recent 03:00 anchor, so a cancelled run or
        # a manual run cannot re-arm the sweep on the next foreground.
        self.assertIn("let anchor = Self.lastAnchor(after: now)", text)
        self.assertIn("if let last = lastSummary, last.checkedAt >= anchor { return false }", text)
        self.assertIn("if let attempted = Self.lastAttemptAt, attempted >= anchor { return false }", text)
        # 2.1.6's `trigger == "auto"` gate caused the 12:47/12:52/12:54 loop.
        self.assertNotIn('last.trigger == "auto"', text)

    def test_run_is_suppressed_while_the_source_manager_is_open(self):
        text = MONITOR.read_text(encoding="utf-8")
        self.assertIn("guard !isSourceManagerVisible else { return }", text)
        self.assertIn("isSourceManagerVisible = true", MANAGER.read_text(encoding="utf-8"))

    def test_failures_are_counted_per_calendar_day_not_per_run(self):
        text = MONITOR.read_text(encoding="utf-8")
        self.assertIn("var lastFailureDay: String?", text)
        self.assertIn("if previous?.lastFailureDay != today", text)
        self.assertIn("static func dayKey(", text)
        # "Could not verify" must not clear a real failure streak. Look at the
        # counting switch inside the sweep, not the Status enum mapping.
        counting = text.split("switch result.status {", 1)[1].split("case .available:", 1)[0]
        self.assertIn("case .unavailable:", counting)
        self.assertIn("consecutiveFailures += 1", counting)

    def test_same_day_auto_disables_are_repaired_once(self):
        text = MONITOR.read_text(encoding="utf-8")
        self.assertIn("repairSameDayAutoDisablesIfNeeded", text)
        self.assertIn('"lx.health.repairedSameDayDisables.v1"', text)

    def test_records_are_published_once_per_sweep(self):
        text = MONITOR.read_text(encoding="utf-8")
        self.assertIn("var stagedRecords = records", text)
        self.assertIn("records = stagedRecords", text)
        # The old per-source publish re-rendered the 71-row list 71 times.
        self.assertNotIn("private func record(_ entry: Record, for id: String)", text)

    def test_probe_material_uses_real_played_tracks(self):
        service = (SOURCES / "Core" / "API" / "LXUserAPIService.swift").read_text(encoding="utf-8")
        self.assertIn("sourceCheckProbeTrack(for:", service)
        self.assertIn("LocalPlaylistStore.shared.recentTracks.first(where: belongs)", service)
        self.assertIn("PlayerService.shared.queue.first(where: belongs)", service)

    def test_batch_remove_is_single_pass(self):
        store = STORE.read_text(encoding="utf-8")
        self.assertIn("func remove(ids: Set<String>)", store)
        self.assertIn("sources.removeAll { ids.contains($0.id) }", store)

    def test_source_list_is_lazy_and_has_select_all(self):
        text = MANAGER.read_text(encoding="utf-8")
        self.assertIn("LazyVStack(spacing: 10)", text)
        self.assertIn("isSelecting", text)
        self.assertIn('allSourcesSelected ? "取消全选" : "全选"', text)
        self.assertIn("lxStore.remove(ids: selectedSourceIDs)", text)
        # DateFormatter must be shared, not rebuilt per row per render.
        self.assertIn("private static let shortDateFormatter", text)
        self.assertEqual(text.count("DateFormatter()"), 1,
                         "只允许静态共享的那个 DateFormatter")

    def test_checks_use_the_isolated_context_entry_point(self):
        text = MONITOR.read_text(encoding="utf-8")
        # checkSource builds a dedicated LXUserAPIService per probe, so the
        # shared playback context is never touched by the nightly run.
        self.assertIn("service.checkSource(source)", text)
        self.assertNotIn("shared.load(", text)

    def test_probe_has_an_external_timeout(self):
        text = MONITOR.read_text(encoding="utf-8")
        self.assertIn("func checkWithTimeout", text)
        self.assertIn("work.cancel()", text)
        self.assertLess(
            self._number(self, text, "perSourceTimeout"), 30,
            "单个音源探测外部超时必须小于 BG 后台窗口的生存期上限",
        )

    @staticmethod
    def _number(testcase, text: str, name: str) -> float:
        match = re.search(rf"let {name}: TimeInterval = ([0-9.]+)", text)
        testcase.assertIsNotNone(match, f"missing constant {name}")
        return float(match.group(1))

    def test_demote_happens_before_disable_and_never_empties_the_list(self):
        store = STORE.read_text(encoding="utf-8")
        self.assertIn("func demoteToLast", store)
        self.assertIn("func autoDisableIfAllowed", store)
        # Both policies refuse to leave the user with zero enabled sources.
        self.assertIn("enabledIDs.count > 1 else { return false }", store)
        # Auto-disable must never silently remove the user's preferred source.
        disable = store.split("func autoDisableIfAllowed", 1)[1]
        self.assertIn("selectedID != id", disable)

    def test_auto_disable_requires_repeated_failures(self):
        text = MONITOR.read_text(encoding="utf-8")
        self.assertIn("static let autoDisableThreshold = 3", text)
        self.assertIn("failures >= Self.autoDisableThreshold", text)

    def test_settings_default_to_demote_only(self):
        text = MONITOR.read_text(encoding="utf-8")
        self.assertIn('object(forKey: Self.autoCheckEnabledKey) as? Bool ?? true', text)
        self.assertIn('object(forKey: Self.autoDemoteEnabledKey) as? Bool ?? true', text)
        self.assertIn('object(forKey: Self.autoDisableEnabledKey) as? Bool ?? false', text)

    def test_foreground_catch_up_hook_is_present(self):
        text = MAIN_WINDOW.read_text(encoding="utf-8")
        self.assertIn("LXSourceHealthMonitor.shared.runIfDue", text)
        # The catch-up runs after the scene is active, never during launch.
        self.assertIn('guard phase == .active else { return }', text)

    def test_background_window_aligns_to_the_three_am_anchor(self):
        text = APP_DELEGATE.read_text(encoding="utf-8")
        self.assertIn("LXSourceHealthMonitor.shared.runIfDue", text)
        self.assertIn("LXSourceHealthMonitor.secondsUntilNextAnchor()", text)
        # The fixed 12-hour request must be gone: it can never line up with
        # 03:00 on every device.
        self.assertNotIn("12 * 60 * 60", text)

    def test_manager_page_exposes_the_health_dashboard(self):
        text = MANAGER.read_text(encoding="utf-8")
        self.assertIn("音源自动体检", text)
        self.assertIn("立即体检全部音源", text)
        self.assertIn("每天凌晨 3 点自动检测", text)
        self.assertIn("失败的音源自动移到最后", text)
        self.assertIn("连续 3 次失败自动禁用", text)
        self.assertIn("healthMonitor.records[source.id]", text)

    def test_monitor_does_not_touch_protected_surfaces(self):
        text = MONITOR.read_text(encoding="utf-8")
        for forbidden in ("NowPlayingManager", "CarPlay", "AVPlayer", "lockscreen"):
            self.assertNotIn(forbidden, text)

    def test_version_is_bumped_to_2_1_7(self):
        text = XCCONFIG.read_text(encoding="utf-8")
        self.assertIn("MARKETING_VERSION = 2.1.7", text)
        self.assertIn("CURRENT_PROJECT_VERSION = 217", text)


if __name__ == "__main__":
    unittest.main()
