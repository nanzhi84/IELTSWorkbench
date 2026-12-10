"""Tests for offline local macOS dictionary parsing, formatting, and Phase A popover contracts.

Covers:
  1. Black-box `ielts-cli dictionary-parse` tests for `LocalDictionaryFormatter`:
     - Oxford Simplified Chinese–English bilingual entries (macOS `zh-Hans` default)
     - New Oxford American Dictionary (NOAD) & Oxford Dictionary of English (ODE) entries
     - Multi-word phrasal verb / idiom promotion (`give up`, `go on`, `take for granted`, `in terms of`)
     - Lossless generic fallback for arbitrary local macOS dictionaries
     - Query normalization, fallback candidates, and safe `dict://` URL encoding
  2. Static Phase A architecture & AGENTS.md redline contracts:
     - Zero `showDefinition` calls in Clips & Review surfaces
     - Zero external network / Wikipedia / private API calls in `LocalDictionaryPopover.swift`
     - Proper off-MainActor lookup queue, memory-pressure cache cleanup, and transient Esc monitor lifecycle
"""

from __future__ import annotations

import json
import os
import re
import subprocess
from pathlib import Path
from typing import Any

import pytest

from test_design_system_lint import strip_css_and_swift_comments, strip_swift_comments_and_strings

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_SOURCES = REPO_ROOT / "app" / "Sources"
CLI_BIN = Path(
    os.environ.get("IELTS_CLI_BIN")
    or (REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli")
)


def _invoke_dictionary_parse(
    definition: str,
    queried_term: str,
    accent: str = "en-GB",
    menu_title: str | None = None,
) -> dict[str, Any]:
    if not CLI_BIN.is_file():
        pytest.fail(
            f"Missing compiled ielts-cli binary at {CLI_BIN}; "
            "run `swift build --package-path app` first."
        )
    body: dict[str, Any] = {
        "definition": definition,
        "queried_term": queried_term,
        "accent": accent,
    }
    if menu_title is not None:
        body["menu_title"] = menu_title
    payload = json.dumps(body, ensure_ascii=False)
    proc = subprocess.run(
        [str(CLI_BIN), "dictionary-parse"],
        input=payload,
        text=True,
        capture_output=True,
        timeout=15,
        check=False,
    )
    assert proc.returncode == 0, (
        f"ielts-cli dictionary-parse failed (exit={proc.returncode}):\n"
        f"stdout={proc.stdout}\nstderr={proc.stderr}"
    )
    return json.loads(proc.stdout)


# ---------------------------------------------------------------------------
# 1. Oxford Simplified Chinese-English Bilingual Parsing
# ---------------------------------------------------------------------------


class TestOxfordBilingualParsing:
    def test_deliberate_lettered_sections_and_per_section_pronunciations(self) -> None:
        raw = (
            "deliberate "
            "A. adjective | BrE dɪˈlɪb(ə)rət, AmE dəˈlɪb(ə)rət | "
            "① (intentional) 故意的 gùyì de ‹mistake, insult, lie, act›"
            "② (measured) 慎重的 shènzhòng de ‹decision, judgement, reasoning›; "
            "从容的 cóngróng de ‹manner›"
            "▸ she has a deliberate way of talking 她说起话来不紧不慢的 "
            "B. intransitive verb | BrE dɪˈlɪbəreɪt, AmE dəˈlɪbəˌreɪt | "
            "① (discuss) 仔细讨论 zǐxì tǎolùn"
            "▸ to deliberate on or about or over sth; 仔细讨论某事 "
            "② (reflect) 认真考虑 rènzhēn kǎolǜ"
            "▸ to deliberate on or about or over sth; 仔细考虑某事 "
            "C. transitive verb | BrE dɪˈlɪbəreɪt, AmE dəˈlɪbəˌreɪt | "
            "① (discuss) 仔细讨论 zǐxì tǎolùn "
            "② (consider) 反复思考 fǎnfù sīkǎo"
            "▸ to deliberate what to do/whether to do sth; 认真考虑做什么/是否做某事"
        )

        uk = _invoke_dictionary_parse(raw, "deliberate", accent="en-GB")
        entry = uk["entry"]
        assert entry is not None
        assert entry["format"] == "oxford_bilingual"
        assert entry["headword"] == "deliberate"
        # Different pronunciations across adj vs verb remain per-section
        assert entry.get("pronunciation") is None
        assert [s["label"] for s in entry["sections"]] == [
            "adjective",
            "intransitive verb",
            "transitive verb",
        ]
        assert entry["sections"][0]["pronunciation"] == "BrE /dɪˈlɪb(ə)rət/ · AmE /dəˈlɪb(ə)rət/"
        assert entry["sections"][1]["pronunciation"] == "BrE /dɪˈlɪbəreɪt/ · AmE /dəˈlɪbəˌreɪt/"
        assert len(entry["sections"][0]["senses"]) == 2
        assert entry["sections"][0]["senses"][0]["marker"] == "①"
        assert "故意的" in entry["sections"][0]["senses"][0]["definition"]
        assert entry["sections"][0]["senses"][1]["marker"] == "②"
        assert entry["sections"][0]["senses"][1]["examples"] == [
            "she has a deliberate way of talking 她说起话来不紧不慢的"
        ]

        # American accent puts AmE first
        us = _invoke_dictionary_parse(raw, "deliberate", accent="en-US")
        assert us["entry"]["sections"][0]["pronunciation"] == "AmE /dəˈlɪb(ə)rət/ · BrE /dɪˈlɪb(ə)rət/"

    def test_workforce_deterred_compromise_and_identical_ipa_dedup(self) -> None:
        workforce_raw = (
            "workforce | BrE ˈwəːkfɔːs, AmE ˈwərkˌfɔrs | noun "
            "① plus singular or plural verb (total number of workers employed) 全体员工 quántǐ yuángōng "
            "② (total number of people available for work) 劳动力 láodònglì"
        )
        wf = _invoke_dictionary_parse(workforce_raw, "workforce", accent="en-GB")["entry"]
        assert wf["format"] == "oxford_bilingual"
        assert wf["headword"] == "workforce"
        assert wf["pronunciation"] == "BrE /ˈwəːkfɔːs/ · AmE /ˈwərkˌfɔrs/"
        assert len(wf["sections"]) == 1
        assert wf["sections"][0]["label"] == "noun"
        assert len(wf["sections"][0]["senses"]) == 2

        deter_raw = (
            "deter | BrE dɪˈtəː, AmE dəˈtər | transitive verb "
            "present participle deterring past tense, past participle deterred "
            "① (dissuade) 威慑 wēishè▸ to deter sb from sth/doing sth; 吓得某人不敢做某事 "
            "② (prevent) 防止 fángzhǐ"
        )
        dt = _invoke_dictionary_parse(deter_raw, "deterred", accent="en-GB")["entry"]
        assert dt["headword"] == "deter"
        assert dt["sections"][0]["label"] == "transitive verb"
        assert "deterring" in (dt["sections"][0].get("grammar_note") or "")
        assert len(dt["sections"][0]["senses"]) == 2

        compromise_raw = (
            "compromise | BrE ˈkɒmprəmʌɪz, AmE ˈkɑmprəˌmaɪz | "
            "A. noun ① countable (settlement) 妥协 tuǒxié "
            "B. intransitive verb 妥协 tuǒxié▸ to compromise on sth; 在某事上作出让步 "
            "C. transitive verb ① (threaten) 危及 wēijí "
            "D. to compromise oneself reflexive verb 使自己受到损害 shǐ zìjǐ shòudào sǔnhài"
        )
        cp = _invoke_dictionary_parse(compromise_raw, "compromise", accent="en-GB")["entry"]
        assert [s["label"] for s in cp["sections"]] == [
            "noun",
            "intransitive verb",
            "transitive verb",
            "reflexive verb",
        ]
        assert cp["sections"][3]["grammar_note"] == "to compromise oneself"

        # Identical BrE and AmE collapses to a single clean IPA string
        instinct_raw = "instinct | BrE ˈɪnstɪŋ(k)t, AmE ˈɪnstɪŋ(k)t | noun ① 本能 běnnéng"
        inst = _invoke_dictionary_parse(instinct_raw, "instinct", accent="en-GB")["entry"]
        assert inst["pronunciation"] == "/ˈɪnstɪŋ(k)t/"

        # Slash-delimited bilingual IPA variant
        sched_raw = "schedule BrE /ˈʃɛdjuːl/ NAmE /ˈskɛdʒuːl/ noun 时间表"
        sched = _invoke_dictionary_parse(sched_raw, "schedule", accent="en-GB")["entry"]
        assert sched["format"] == "oxford_bilingual"
        assert sched["pronunciation"] == "BrE /ˈʃɛdjuːl/ · AmE /ˈskɛdʒuːl/"

    def test_bilingual_phrasal_verb_promotion_ignores_examples(self) -> None:
        # Simulate a >900-char `go` entry where "go on" appears early inside an example (`▸ to go on holiday`)
        # before the real phrasal verb sub-entry `go on A. intransitive verb ...` followed by `go out`.
        padding = "① (move) 去 qù▸ to go on holiday 去度假▸ we went to London 我们去了伦敦 " * 16
        raw = (
            f"go | BrE ɡəʊ, AmE ɡoʊ | A. intransitive verb {padding}"
            "go on A. intransitive verb ① (continue onwards) 继续行进 jìxù xíngjìn"
            "▸ you go on, we'll follow 你先走，我们随后就来 "
            "B. transitive verb [go on sth] ① (fit) 安装到…上 ānzhuāng dào… shang "
            "go out intransitive verb ① (leave) 出去 chūqù"
        )
        res = _invoke_dictionary_parse(raw, "go on", accent="en-GB")
        entry = res["entry"]
        assert entry is not None
        assert entry["format"] == "oxford_bilingual"
        assert entry["headword"] == "go on"
        assert len(entry["sections"]) == 2
        assert all(sec["is_promoted_match"] for sec in entry["sections"])
        assert entry["sections"][0]["label"] == "intransitive verb"
        assert "继续行进" in entry["sections"][0]["senses"][0]["definition"]
        assert entry["sections"][1]["label"] == "transitive verb"
        assert entry["sections"][1]["grammar_note"] == "[go on sth]"
        # Must NOT bleed into the sibling `go out` phrasal verb
        combined_text = json.dumps(entry["sections"], ensure_ascii=False)
        assert "出去" not in combined_text


# ---------------------------------------------------------------------------
# 2. Oxford English (NOAD / ODE) Parsing & Phrase Promotion
# ---------------------------------------------------------------------------


class TestOxfordEnglishParsing:
    def test_noad_glued_syllabified_headword_and_multi_pos(self) -> None:
        raw = (
            "deliberate de·lib·er·ateadjective | dəˈlib(ə)rət | "
            "done consciously and intentionally: a deliberate attempt to provoke conflict. "
            "• fully considered; not impulsive: a deliberate decision. "
            "verb [no object] | dəˈlibəˌrāt | engage in long and careful consideration: "
            "she deliberated over the menu. "
            "• [with object] consider (a question) carefully: jurors deliberated the fate of those charged. "
            "DERIVATIVES deliberator | dəˈlibəˌrādər | noun "
            "ORIGIN late Middle English (as an adjective): from Latin deliberatus."
        )
        entry = _invoke_dictionary_parse(raw, "deliberate", accent="en-GB")["entry"]
        assert entry is not None
        assert entry["format"] == "oxford_english"
        assert entry["headword"] == "deliberate"
        assert entry["pronunciation"] == "/dəˈlɪb(ə)rət/"
        assert [s["label"] for s in entry["sections"]] == [
            "adjective",
            "verb",
            "DERIVATIVES",
            "ORIGIN",
        ]
        assert entry["sections"][0]["senses"][0]["definition"] == "done consciously and intentionally"
        assert entry["sections"][0]["senses"][0]["examples"] == [
            "a deliberate attempt to provoke conflict."
        ]
        assert entry["sections"][1]["pronunciation"] == "/dəˈlɪbəˌreɪt/"
        assert entry["sections"][1]["grammar_note"] == "[no object]"

    def test_noad_instinct_and_ode_british_ipa(self) -> None:
        instinct_raw = (
            "instinct in·stinctnoun | ˈinstiNG(k)t | "
            "an innate, typically fixed pattern of behavior: birds have an instinct to build nests | maternal instincts. "
            "(instinct with) adjective [predicative] formal | inˈstiNGkt | "
            "imbued or filled with (a quality): these canvases are instinct with passion. "
            "ORIGIN late Middle English: from Latin instinctus."
        )
        inst = _invoke_dictionary_parse(instinct_raw, "instinct", accent="en-GB")["entry"]
        assert inst["headword"] == "instinct"
        assert inst["pronunciation"] == "/ˈɪnstɪŋ(k)t/"
        assert [s["label"] for s in inst["sections"]] == ["noun", "adjective", "ORIGIN"]
        assert inst["sections"][0]["senses"][0]["examples"] == [
            "birds have an instinct to build nests",
            "maternal instincts.",
        ]
        assert inst["sections"][1]["pronunciation"] == "/ɪnˈstɪŋkt/"

        ode_raw = "novice | ˈnɒvɪs | noun a person new to and inexperienced in a job or situation."
        nov = _invoke_dictionary_parse(ode_raw, "novice", accent="en-GB")["entry"]
        assert nov["format"] == "oxford_english"
        assert nov["pronunciation"] == "/ˈnɒvɪs/"
        assert nov["sections"][0]["label"] == "noun"

    def test_noad_phrases_promotion_is_focused_and_bounded(self) -> None:
        raw = (
            "term | tərm | noun 1 a word or phrase used to describe a thing. "
            "2 a fixed or limited period. "
            "PHRASES come to terms with | ˌkəm tə ˈtərmz wiTH | come to accept (a painful event). "
            "in terms of | ˌin ˈtərmz əv | (also in — terms) with regard to the particular aspect specified: "
            "replacing the printers is difficult to justify in terms of cost. "
            "in the long term (also over the long term) over or for a long period of time: "
            "rates are deemed to be unsustainable in the long term. "
            "DERIVATIVES termless | ˈtərmləs | adjective "
            "ORIGIN Middle English."
        )
        entry = _invoke_dictionary_parse(raw, "in terms of", accent="en-GB")["entry"]
        assert entry is not None
        assert entry["format"] == "oxford_english"
        assert entry["headword"] == "in terms of"
        assert entry["pronunciation"] == "/ˌɪn ˈtɜːrmz ʌv/"
        assert len(entry["sections"]) == 1
        assert entry["sections"][0]["is_promoted_match"] is True
        assert entry["sections"][0]["label"] == "PHRASE"
        combined = json.dumps(entry["sections"], ensure_ascii=False)
        assert "with regard to the particular aspect specified" in combined
        assert "in the long term" not in combined


# ---------------------------------------------------------------------------
# 3. Lossless Generic Fallback, Query Normalization & dict:// URL Builder
# ---------------------------------------------------------------------------


class TestFallbackAndQueryUtilities:
    def test_lossless_generic_fallback_and_empty_input(self) -> None:
        custom_raw = "刻意 kèyì\n用尽心思；故意地。\n例：刻意追求完美。"
        res = _invoke_dictionary_parse(custom_raw, "刻意", accent="en-GB")
        entry = res["entry"]
        assert entry is not None
        assert entry["format"] == "generic"
        assert entry["headword"] == "刻意"
        assert len(entry["sections"]) == 1
        assert len(entry["sections"][0]["senses"]) == 3
        joined = "\n".join(s["definition"] for s in entry["sections"][0]["senses"])
        assert "用尽心思" in joined and "刻意追求完美" in joined

        empty_res = _invoke_dictionary_parse("   \n\t  ", "nonexistent", accent="en-GB")
        assert empty_res["entry"] is None

    def test_query_normalization_fallbacks_and_dict_urls(self) -> None:
        r1 = _invoke_dictionary_parse("", "  “student’s”  ")
        assert r1["normalized_query"] == "student's"
        assert "student" in r1["fallback_candidates"]
        assert r1["dictionary_url"] == "dict://student's"

        r2 = _invoke_dictionary_parse("", "give   up.")
        assert r2["normalized_query"] == "give up"
        assert "give-up" in r2["fallback_candidates"]
        assert r2["dictionary_url"] == "dict://give%20up"

        r3 = _invoke_dictionary_parse("", "well-known")
        assert r3["normalized_query"] == "well-known"
        assert "well known" in r3["fallback_candidates"]

        # Full sentence must never invent single-stopword fallback candidates
        r4 = _invoke_dictionary_parse("", "The deliberate choice was made.")
        assert r4["fallback_candidates"] == []

        # Punctuation-only query yields no dict:// URL
        r5 = _invoke_dictionary_parse("", "   ...  ")
        assert r5["normalized_query"] == ""
        assert r5["dictionary_url"] is None

    def test_extract_term_from_webkit_lookup_menu_titles(self) -> None:
        cases = [
            ("查询“deliberate”", "deliberate"),
            ("Look Up “give up”", "give up"),
            ('Look Up "workforce"', "workforce"),
            ("查询「刻意」", "刻意"),
            ("Look Up", None),
            ("查询", None),
        ]
        for title, expected in cases:
            resp = _invoke_dictionary_parse("", "", menu_title=title)
            assert resp["menu_title_term"] == expected, (
                f"title={title!r}: expected {expected!r}, got {resp['menu_title_term']!r}"
            )


# ---------------------------------------------------------------------------
# 4. Static Phase A + Phase B Architecture & Redline Contracts
# ---------------------------------------------------------------------------


class TestLocalDictionaryPopoverContracts:
    def test_zero_show_definition_calls_remain_anywhere_in_app_sources(self) -> None:
        offenders: list[str] = []
        for swift_file in sorted(APP_SOURCES.rglob("*.swift")):
            code = strip_swift_comments_and_strings(swift_file.read_text(encoding="utf-8"))
            if re.search(r"\bshowDefinition\s*\(", code):
                offenders.append(str(swift_file.relative_to(REPO_ROOT)))
        assert offenders == [], (
            f"Found forbidden `showDefinition(` calls in {offenders}; "
            "all lookup surfaces must route through `LocalDictionaryPopoverPresenter`"
        )

    def test_practice_webview_routes_lookup_and_overrides_webkit_context_menu(self) -> None:
        webview_raw = (APP_SOURCES / "Web" / "KoolearnWebView.swift").read_text(encoding="utf-8")
        webview_code = strip_swift_comments_and_strings(webview_raw)

        assert "var onPresentLocalDictionaryLookup" in webview_code
        assert "onPresentLocalDictionaryLookup = nil" in webview_code
        assert "LocalDictionaryFormatter.extractTermFromLookupMenuTitle" in webview_code
        assert "handleLocalDictionaryLookUpMenuItem" in webview_code
        assert "IELTSLocalDictionaryLookUp" in webview_raw

        # Context-menu DOM rect lookup must scale CSS pixels by webView.pageZoom and fall back
        # to fallbackClickRect (AppKit coords) when DOM x/y is absent instead of inverting clickPoint.y.
        ctx_idx = webview_raw.index("func triggerLocalDictionaryLookupFromContextMenu(")
        ctx_end = webview_raw.index("private func webViewAnchorRect(", ctx_idx)
        ctx_body = webview_raw[ctx_idx:ctx_end]
        assert "Double(webView.pageZoom)" in ctx_body
        assert "cssX * zoom" in ctx_body and "cssY * zoom" in ctx_body
        assert "anchorRect = fallbackClickRect" in ctx_body

        # WKMenuItemIdentifierLookUp replacement must happen BEFORE the `isPureModeEnabled` guard
        # inside `willOpenMenu(_:with:)` so right-click lookup never leaks Wikipedia even with Pure Mode off.
        will_open_idx = webview_raw.index("override func willOpenMenu(")
        will_open_tail = webview_raw[will_open_idx : will_open_idx + 2200]
        replace_idx = will_open_tail.index("IELTSLocalDictionaryLookUp")
        pure_guard_idx = will_open_tail.index("guard controller.isPureModeEnabled else { return }")
        assert replace_idx < pure_guard_idx, (
            "WKMenuItemIdentifierLookUp replacement must execute before the isPureModeEnabled guard"
        )

        practice_code = strip_swift_comments_and_strings(
            (APP_SOURCES / "Views" / "Practice" / "PracticeStudioView.swift").read_text(encoding="utf-8")
        )
        assert "controller.onPresentLocalDictionaryLookup =" in practice_code
        assert "LocalDictionaryPopoverPresenter.shared.present(" in practice_code
        assert "LocalDictionaryPopoverPresenter.shared.dismiss()" in practice_code
        assert "controller.onPresentLocalDictionaryLookup = nil" in practice_code

    def test_local_dictionary_popover_offline_and_lifecycle_contracts(self) -> None:
        popover_path = APP_SOURCES / "Views" / "Shared" / "LocalDictionaryPopover.swift"
        raw = popover_path.read_text(encoding="utf-8")
        uncommented = strip_css_and_swift_comments(raw)
        code = strip_swift_comments_and_strings(raw)

        # Must use Apple's public local DictionaryServices API + dict:// open only
        assert "DCSCopyTextDefinition" in code
        assert "LocalDictionaryFormatter.dictionaryAppURL" in code
        assert "NSWorkspace.shared.open" in code

        # Zero network APIs, zero Wikipedia UI, zero external URLs (in code or string literals)
        for forbidden in ("URLSession", "WKWebView", "wikipedia", "维基百科", "https://", "http://"):
            assert forbidden.lower() not in uncommented.lower(), (
                f"LocalDictionaryPopover.swift must not reference `{forbidden}`"
            )
        assert "Picker(" not in code and "FlatTabs(" not in code

        # Performance & memory hygiene: off-MainActor lookup queue, memory pressure purge,
        # transient NSPopover, and Esc monitor cleaned up on close & deinit.
        assert "lookupQueue.async" in code
        assert "ViewsMemoryCacheRegistry.shared.registerPurgeHandler" in code
        assert ".transient" in code
        assert "popoverDidClose" in code
        assert "removeEscapeMonitor()" in code
        assert "NSEvent.removeMonitor" in code

        # WS5 UI polish & separation contracts:
        # - No hairline dividers inside the dictionary popover (spacing-separated sections)
        # - Uses DSChip for POS labels and HangingIconRow for examples
        # - ObservabilityLifecycleBridge extracted into Shared/ObservabilityLifecycleBridge.swift
        assert "DS.Color.hairline" not in code
        assert "DSChip(" in code
        assert "HangingIconRow(" in code
        assert "class ObservabilityLifecycleBridge" not in code

        bridge_path = APP_SOURCES / "Views" / "Shared" / "ObservabilityLifecycleBridge.swift"
        assert bridge_path.is_file()
        bridge_code = strip_swift_comments_and_strings(bridge_path.read_text(encoding="utf-8"))
        assert "public final class ObservabilityLifecycleBridge" in bridge_code

        clip_host_path = APP_SOURCES / "Views" / "Shared" / "ClipHostContainer.swift"
        assert clip_host_path.is_file()
        clip_host_code = strip_swift_comments_and_strings(clip_host_path.read_text(encoding="utf-8"))
        assert "public struct ClipHostContainer" in clip_host_code
        assert "public struct DictionaryLookupRequest" in clip_host_code
        assert "CGPoint(x: 180, y: 180)" in clip_host_code
