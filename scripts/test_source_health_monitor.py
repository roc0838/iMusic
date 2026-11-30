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
        # The due gate must compare the last auto-run against the most
        # recent 03:00 anchor, so repeated foreground events cannot re-run
        # the check all day.
        self.assertIn('last.trigger == "auto"', text)
        self.assertIn("last.checkedAt < Self.lastAnchor(after: now)", text)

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

    def test_version_is_bumped_to_2_1_6(self):
        text = XCCONFIG.read_text(encoding="utf-8")
        self.assertIn("MARKETING_VERSION = 2.1.6", text)
        self.assertIn("CURRENT_PROJECT_VERSION = 216", text)


if __name__ == "__main__":
    unittest.main()
