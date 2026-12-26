import json
import re
import shutil
import subprocess
from pathlib import Path

import pytest

from conftest import APP_SOURCES, WEBVIEW_SWIFT

pytestmark = pytest.mark.linux_fast


def _extract_coalesced_script_template(source: str) -> str:
    fn_start = source.index("public static func makeCoalescedNavigationSyncScript(")
    fn_end = source.index("private func applyCoalescedLoginSignal(", fn_start)
    fn_body = source[fn_start:fn_end]
    m = re.search(r'"""\n(.*?)\n([ \t]*)"""', fn_body, flags=re.DOTALL)
    assert m is not None, "Could not find multiline JS literal in makeCoalescedNavigationSyncScript"
    indent = len(m.group(2))
    lines = m.group(1).split("\n")
    return "\n".join(line[indent:] if len(line) >= indent else line for line in lines)


def _render_coalesced_script(
    template: str,
    *,
    url: str,
    sync_route: bool,
    sync_highlights: bool,
    detect_login: bool,
) -> str:
    return (
        template.replace(r"\(routeFlag)", "true" if sync_route else "false")
        .replace(r"\(highlightsFlag)", "true" if sync_highlights else "false")
        .replace(r"\(loginFlag)", "true" if detect_login else "false")
        .replace(r"\(urlLiteral)", json.dumps(url))
    )


class TestCoalescedNavigationIPCContract:
    def test_coalesced_navigation_sync_script_executes_in_single_hop_in_node(self) -> None:
        source = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        template = _extract_coalesced_script_template(source)

        node_bin = shutil.which("node")
        assert node_bin is not None, "node executable not found"

        result_url = "https://liuxue.koolearn.com/ielts/read/result/?id=1234"
        full_script = _render_coalesced_script(
            template,
            url=result_url,
            sync_route=True,
            sync_highlights=True,
            detect_login=True,
        )
        route_only_script = _render_coalesced_script(
            template,
            url=result_url,
            sync_route=True,
            sync_highlights=False,
            detect_login=False,
        )
        normal_page_script = _render_coalesced_script(
            template,
            url="https://liuxue.koolearn.com/ielts/read/1234.html",
            sync_route=False,
            sync_highlights=True,
            detect_login=True,
        )

        probe_js = r"""
const vm = require("vm");
const input = JSON.parse(process.argv[1]);

function runCase(script, bridge) {
  const ctx = { window: { __ieltsWorkbenchBridge: bridge } };
  const raw = vm.runInNewContext(script, ctx);
  return JSON.parse(raw);
}

// Case 1: Full auto-capture result route with bridge installed
const calls1 = [];
const out1 = runCase(input.fullScript, {
  __installed: true,
  syncRouteFromHost(href) { calls1.push(["syncRouteFromHost", href]); return true; },
  renderHighlights() { calls1.push(["renderHighlights"]); },
  getPageHighlightState() { calls1.push(["getPageHighlightState"]); return { count: 3, rendered_count: 3 }; },
  detectLoginState() { calls1.push(["detectLoginState"]); return { logged_in: true, confidence: "dom_positive", reason: "dom_logged_in" }; },
});

// Case 2: Normal highlight-eligible page (no route sync)
const calls2 = [];
const out2 = runCase(input.normalScript, {
  __installed: true,
  syncRouteFromHost(href) { calls2.push(["syncRouteFromHost", href]); return true; },
  renderHighlights() { calls2.push(["renderHighlights"]); },
  getPageHighlightState() { calls2.push(["getPageHighlightState"]); return { count: 2, rendered_count: 2 }; },
  detectLoginState() { calls2.push(["detectLoginState"]); return { logged_in: null, confidence: "none", reason: "dom_loading" }; },
});

// Case 3: Route-only sync (e.g. SPA leaving result route to practice index)
const calls3 = [];
const out3 = runCase(input.routeOnlyScript, {
  __installed: true,
  syncRouteFromHost(href) { calls3.push(["syncRouteFromHost", href]); return true; },
  renderHighlights() { calls3.push(["renderHighlights"]); },
  getPageHighlightState() { calls3.push(["getPageHighlightState"]); return { count: 9 }; },
  detectLoginState() { calls3.push(["detectLoginState"]); return { logged_in: true }; },
});

// Case 4: Bridge missing
const out4 = runCase(input.fullScript, undefined);

// Case 5: Bridge throws in renderHighlights but still syncs route and detects login
const calls5 = [];
const out5 = runCase(input.fullScript, {
  __installed: true,
  syncRouteFromHost(href) { calls5.push(["syncRouteFromHost", href]); return true; },
  renderHighlights() { throw new Error("dom transient"); },
  getPageHighlightState() { return { count: 1 }; },
  detectLoginState() { calls5.push(["detectLoginState"]); return { logged_in: false, confidence: "dom_header_logout", reason: "dom_logged_out" }; },
});

console.log(JSON.stringify({
  case1: { out: out1, calls: calls1 },
  case2: { out: out2, calls: calls2 },
  case3: { out: out3, calls: calls3 },
  case4: { out: out4 },
  case5: { out: out5, calls: calls5 },
}));
"""
        proc = subprocess.run(
            [
                node_bin,
                "-e",
                probe_js,
                json.dumps(
                    {
                        "fullScript": full_script,
                        "normalScript": normal_page_script,
                        "routeOnlyScript": route_only_script,
                    }
                ),
            ],
            capture_output=True,
            text=True,
            check=True,
            timeout=15,
        )
        data = json.loads(proc.stdout)

        assert data["case1"]["out"] == {
            "installed": True,
            "route_synced": True,
            "highlights": {"count": 3, "rendered_count": 3},
            "login": {"logged_in": True, "confidence": "dom_positive", "reason": "dom_logged_in"},
        }
        assert data["case1"]["calls"] == [
            ["syncRouteFromHost", result_url],
            ["renderHighlights"],
            ["getPageHighlightState"],
            ["detectLoginState"],
        ]

        assert data["case2"]["out"] == {
            "installed": True,
            "highlights": {"count": 2, "rendered_count": 2},
            "login": {"logged_in": None, "confidence": "none", "reason": "dom_loading"},
        }
        assert [c[0] for c in data["case2"]["calls"]] == [
            "renderHighlights",
            "getPageHighlightState",
            "detectLoginState",
        ]

        assert data["case3"]["out"] == {"installed": True, "route_synced": True}
        assert data["case3"]["calls"] == [["syncRouteFromHost", result_url]]

        assert data["case4"]["out"] == {"installed": False}

        assert data["case5"]["out"] == {
            "installed": True,
            "route_synced": True,
            "login": {"logged_in": False, "confidence": "dom_header_logout", "reason": "dom_logged_out"},
        }
        assert data["case5"]["calls"] == [
            ["syncRouteFromHost", result_url],
            ["detectLoginState"],
        ]

    def test_pure_mode_guard_coalesced_navigation_and_single_fallback_login_poll_invariants(self) -> None:
        source = WEBVIEW_SWIFT.read_text(encoding="utf-8")

        # Requirement 1: Commit-time Pure Mode guard checks lastInstalledPureMode, installed user scripts, and BFCache toggle flag.
        sync_pure_start = source.index("private func syncPureModeStateIfNeeded(")
        sync_pure_end = source.index("private static func shouldSyncPageHighlights(", sync_pure_start)
        sync_pure_body = source[sync_pure_start:sync_pure_end]
        assert "lastInstalledPureMode == enabled" in sync_pure_body
        assert "!webView.configuration.userContentController.userScripts.isEmpty" in sync_pure_body
        assert "!hasToggledPureModeInSession" in sync_pure_body

        # Requirement 2: applyPureModeToWebView marks session toggle, updates scripts, and runs togglePureModeJS immediately.
        apply_pure_start = source.index("internal func applyPureModeToWebView(")
        apply_pure_end = source.index("public func applyPureModeForTesting(", apply_pure_start)
        apply_pure_body = source[apply_pure_start:apply_pure_end]
        assert "hasToggledPureModeInSession = true" in apply_pure_body
        assert "installUserScripts(on: ucc, pureModeEnabled: enabled)" in apply_pure_body
        assert "KoolearnPurifier.togglePureModeJS(enabled: enabled)" in apply_pure_body

        # Requirement 3, 4, 5: Navigation finish uses one coalesced sync call instead of separate calls.
        finish_start = source.index("internal func handleNavigationFinished(")
        finish_end = source.index("public static func isAutoCaptureResultURL(", finish_start)
        finish_body = source[finish_start:finish_end]
        assert "coalesceNavigationSync(" in finish_body
        for legacy in ("syncHighlightsIfNeeded(", "ensureCaptureBridgeInstalledIfNeeded(", "syncPageHighlightState("):
            assert legacy not in source

        # Requirement 6: SPA handleObservedURLChange reuses coalesceNavigationSync.
        url_change_start = source.index("internal func handleObservedURLChange(")
        url_change_end = source.index("private func attachKVO(", url_change_start)
        url_change_body = source[url_change_start:url_change_end]
        assert "coalesceNavigationSync(" in url_change_body
        assert "syncBridgeRouteFromHost(" not in source

        # Requirement 7: Login poll delays distinguish piggybacked vs non-piggybacked callers while keeping ~3.7-4.0s deadline.
        delays_start = source.index("public static func loginStateCheckDelays(")
        delays_end = source.index("private func scheduleLoginStateChecks(", delays_start)
        delays_body = source[delays_start:delays_end]
        assert "[.zero, .milliseconds(600), .milliseconds(1200), .milliseconds(1700)]" in delays_body
        assert "[.milliseconds(600), .milliseconds(1200), .milliseconds(1700)]" in delays_body
        assert "[.milliseconds(1200), .milliseconds(2500)]" in delays_body
        assert "[.milliseconds(250), .milliseconds(1250), .milliseconds(2500)]" in delays_body

        # Guardrail: No legacy nanoseconds Task.sleep calls.
        legacy_sleep_call = "Task.sleep(" + "nanoseconds:"
        for swift_file in (APP_SOURCES / "Web").glob("*.swift"):
            assert legacy_sleep_call not in swift_file.read_text(encoding="utf-8")
