from __future__ import annotations

import json
import re
from typing import Any

from conftest import APP_SOURCES, REPO_ROOT, run_cli_json
from test_design_system_lint import strip_css_and_swift_comments, strip_swift_comments_and_strings


def _parse_dict(
    definition: str,
    queried_term: str,
    accent: str = "en-GB",
    menu_title: str | None = None,
) -> dict[str, Any]:
    body: dict[str, Any] = {"definition": definition, "queried_term": queried_term, "accent": accent}
    if menu_title is not None:
        body["menu_title"] = menu_title
    return run_cli_json("dictionary-parse", payload=body, timeout=15.0)


class TestOxfordBilingualParsing:
    def test_deliberate_lettered_sections_and_per_section_pronunciations(self) -> None:
        raw = (
            "deliberate "
            "A. adjective | BrE dɪˈlɪb(ə)rət, AmE dəˈlɪb(ə)rət | "
            "① (intentional) 故意的 gùyì de ‹mistake, insult, lie, act›"
            "② (measured) 慎重的 shènzhòng de ‹decision, judgement, reasoning›; 从容的 cóngróng de ‹manner›"
            "▸ she has a deliberate way of talking 她说起话来不紧不慢的 "
            "B. intransitive verb | BrE dɪˈlɪbəreɪt, AmE dəˈlɪbəˌreɪt | "
            "① (discuss) 仔细讨论 zǐxì tǎolùn▸ to deliberate on or about or over sth; 仔细讨论某事 "
            "② (reflect) 认真考虑 rènzhēn kǎolǜ▸ to deliberate on or about or over sth; 仔细考虑某事 "
            "C. transitive verb | BrE dɪˈlɪbəreɪt, AmE dəˈlɪbəˌreɪt | "
            "① (discuss) 仔细讨论 zǐxì tǎolùn "
            "② (consider) 反复思考 fǎnfù sīkǎo▸ to deliberate what to do/whether to do sth; 认真考虑做什么/是否做某事"
        )
        entry = _parse_dict(raw, "deliberate", accent="en-GB")["entry"]
        assert entry is not None
        assert entry["format"] == "oxford_bilingual"
        assert entry["headword"] == "deliberate"
        assert entry.get("pronunciation") is None
        assert [s["label"] for s in entry["sections"]] == ["adjective", "intransitive verb", "transitive verb"]
        assert entry["sections"][0]["pronunciation"] == "BrE /dɪˈlɪb(ə)rət/ · AmE /dəˈlɪb(ə)rət/"
        assert entry["sections"][1]["pronunciation"] == "BrE /dɪˈlɪbəreɪt/ · AmE /dəˈlɪbəˌreɪt/"
        assert len(entry["sections"][0]["senses"]) == 2
        assert entry["sections"][0]["senses"][0]["marker"] == "①"
        assert "故意的" in entry["sections"][0]["senses"][0]["definition"]
        assert entry["sections"][0]["senses"][1]["marker"] == "②"
        assert entry["sections"][0]["senses"][1]["examples"] == [
            "she has a deliberate way of talking 她说起话来不紧不慢的"
        ]
        assert (
            _parse_dict(
                raw,
                "deliberate",
                accent="en-US",
            )["entry"]["sections"][0]["pronunciation"]
            == "AmE /dəˈlɪb(ə)rət/ · BrE /dɪˈlɪb(ə)rət/"
        )

    def test_workforce_deterred_compromise_and_identical_ipa_dedup(self) -> None:
        wf = _parse_dict(
            "workforce | BrE ˈwəːkfɔːs, AmE ˈwərkˌfɔrs | noun "
            "① plus singular or plural verb (total number of workers employed) 全体员工 quántǐ yuángōng "
            "② (total number of people available for work) 劳动力 láodònglì",
            "workforce",
        )["entry"]
        assert wf["format"] == "oxford_bilingual" and wf["headword"] == "workforce"
        assert wf["pronunciation"] == "BrE /ˈwəːkfɔːs/ · AmE /ˈwərkˌfɔrs/"
        assert len(wf["sections"]) == 1
        assert wf["sections"][0]["label"] == "noun"
        assert len(wf["sections"][0]["senses"]) == 2

        dt = _parse_dict(
            "deter | BrE dɪˈtəː, AmE dəˈtər | transitive verb "
            "present participle deterring past tense, past participle deterred "
            "① (dissuade) 威慑 wēishè▸ to deter sb from sth/doing sth; 吓得某人不敢做某事 ② (prevent) 防止 fángzhǐ",
            "deterred",
        )["entry"]
        assert dt["headword"] == "deter" and dt["sections"][0]["label"] == "transitive verb"
        assert "deterring" in (dt["sections"][0].get("grammar_note") or "")
        assert len(dt["sections"][0]["senses"]) == 2

        cp = _parse_dict(
            "compromise | BrE ˈkɒmprəmʌɪz, AmE ˈkɑmprəˌmaɪz | "
            "A. noun ① countable (settlement) 妥协 tuǒxié "
            "B. intransitive verb 妥协 tuǒxié▸ to compromise on sth; 在某事上作出让步 "
            "C. transitive verb ① (threaten) 危及 wēijí "
            "D. to compromise oneself reflexive verb 使自己受到损害 shǐ zìjǐ shòudào sǔnhài",
            "compromise",
        )["entry"]
        assert [s["label"] for s in cp["sections"]] == [
            "noun",
            "intransitive verb",
            "transitive verb",
            "reflexive verb",
        ]
        assert cp["sections"][3]["grammar_note"] == "to compromise oneself"

        assert (
            _parse_dict(
                "instinct | BrE ˈɪnstɪŋ(k)t, AmE ˈɪnstɪŋ(k)t | noun ① 本能 běnnéng",
                "instinct",
            )["entry"]["pronunciation"]
            == "/ˈɪnstɪŋ(k)t/"
        )
        sched = _parse_dict("schedule BrE /ˈʃɛdjuːl/ NAmE /ˈskɛdʒuːl/ noun 时间表", "schedule")["entry"]
        assert sched["format"] == "oxford_bilingual"
        assert sched["pronunciation"] == "BrE /ˈʃɛdjuːl/ · AmE /ˈskɛdʒuːl/"

    def test_bilingual_phrasal_verb_promotion_ignores_examples(self) -> None:
        padding = "① (move) 去 qù▸ to go on holiday 去度假▸ we went to London 我们去了伦敦 " * 16
        raw = (
            f"go | BrE ɡəʊ, AmE ɡoʊ | A. intransitive verb {padding}"
            "go on A. intransitive verb ① (continue onwards) 继续行进 jìxù xíngjìn▸ you go on, we'll follow 你先走，我们随后就来 "
            "B. transitive verb [go on sth] ① (fit) 安装到…上 ānzhuāng dào… shang "
            "go out intransitive verb ① (leave) 出去 chūqù"
        )
        entry = _parse_dict(raw, "go on")["entry"]
        assert entry is not None
        assert entry["format"] == "oxford_bilingual"
        assert entry["headword"] == "go on"
        assert len(entry["sections"]) == 2 and all(sec["is_promoted_match"] for sec in entry["sections"])
        assert entry["sections"][0]["label"] == "intransitive verb"
        assert "继续行进" in entry["sections"][0]["senses"][0]["definition"]
        assert entry["sections"][1]["label"] == "transitive verb"
        assert entry["sections"][1]["grammar_note"] == "[go on sth]"
        assert "出去" not in json.dumps(entry["sections"], ensure_ascii=False)


class TestOxfordEnglishParsing:
    def test_noad_glued_syllabified_headword_and_multi_pos(self) -> None:
        raw = (
            "deliberate de·lib·er·ateadjective | dəˈlib(ə)rət | "
            "done consciously and intentionally: a deliberate attempt to provoke conflict. "
            "• fully considered; not impulsive: a deliberate decision. "
            "verb [no object] | dəˈlibəˌrāt | engage in long and careful consideration: she deliberated over the menu. "
            "• [with object] consider (a question) carefully: jurors deliberated the fate of those charged. "
            "DERIVATIVES deliberator | dəˈlibəˌrādər | noun "
            "ORIGIN late Middle English (as an adjective): from Latin deliberatus."
        )
        entry = _parse_dict(raw, "deliberate")["entry"]
        assert entry is not None
        assert entry["format"] == "oxford_english"
        assert entry["headword"] == "deliberate"
        assert entry["pronunciation"] == "/dəˈlɪb(ə)rət/"
        assert [s["label"] for s in entry["sections"]] == ["adjective", "verb", "DERIVATIVES", "ORIGIN"]
        assert entry["sections"][0]["senses"][0]["definition"] == "done consciously and intentionally"
        assert entry["sections"][0]["senses"][0]["examples"] == ["a deliberate attempt to provoke conflict."]
        assert entry["sections"][1]["pronunciation"] == "/dəˈlɪbəˌreɪt/"
        assert entry["sections"][1]["grammar_note"] == "[no object]"

    def test_noad_instinct_and_ode_british_ipa(self) -> None:
        inst = _parse_dict(
            "instinct in·stinctnoun | ˈinstiNG(k)t | "
            "an innate, typically fixed pattern of behavior: birds have an instinct to build nests | maternal instincts. "
            "(instinct with) adjective [predicative] formal | inˈstiNGkt | "
            "imbued or filled with (a quality): these canvases are instinct with passion. "
            "ORIGIN late Middle English: from Latin instinctus.",
            "instinct",
        )["entry"]
        assert inst["headword"] == "instinct" and inst["pronunciation"] == "/ˈɪnstɪŋ(k)t/"
        assert [s["label"] for s in inst["sections"]] == ["noun", "adjective", "ORIGIN"]
        assert inst["sections"][0]["senses"][0]["examples"] == [
            "birds have an instinct to build nests",
            "maternal instincts.",
        ]
        assert inst["sections"][1]["pronunciation"] == "/ɪnˈstɪŋkt/"

        nov = _parse_dict("novice | ˈnɒvɪs | noun a person new to and inexperienced in a job or situation.", "novice")[
            "entry"
        ]
        assert nov["format"] == "oxford_english"
        assert nov["pronunciation"] == "/ˈnɒvɪs/"
        assert nov["sections"][0]["label"] == "noun"

    def test_noad_phrases_promotion_is_focused_and_bounded(self) -> None:
        raw = (
            "term | tərm | noun 1 a word or phrase used to describe a thing. 2 a fixed or limited period. "
            "PHRASES come to terms with | ˌkəm tə ˈtərmz wiTH | come to accept (a painful event). "
            "in terms of | ˌin ˈtərmz əv | (also in — terms) with regard to the particular aspect specified: "
            "replacing the printers is difficult to justify in terms of cost. "
            "in the long term (also over the long term) over or for a long period of time: "
            "rates are deemed to be unsustainable in the long term. "
            "DERIVATIVES termless | ˈtərmləs | adjective ORIGIN Middle English."
        )
        entry = _parse_dict(raw, "in terms of")["entry"]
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


class TestFallbackAndQueryUtilities:
    def test_lossless_generic_fallback_and_empty_input(self) -> None:
        entry = _parse_dict("刻意 kèyì\n用尽心思；故意地。\n例：刻意追求完美。", "刻意")["entry"]
        assert entry is not None
        assert entry["format"] == "generic"
        assert entry["headword"] == "刻意"
        assert len(entry["sections"]) == 1 and len(entry["sections"][0]["senses"]) == 3
        joined = "\n".join(s["definition"] for s in entry["sections"][0]["senses"])
        assert "用尽心思" in joined and "刻意追求完美" in joined
        assert _parse_dict("   \n\t  ", "nonexistent")["entry"] is None

    def test_query_normalization_fallbacks_and_dict_urls(self) -> None:
        r1 = _parse_dict("", "  “student’s”  ")
        assert r1["normalized_query"] == "student's"
        assert "student" in r1["fallback_candidates"]
        assert r1["dictionary_url"] == "dict://student's"

        r2 = _parse_dict("", "give   up.")
        assert r2["normalized_query"] == "give up"
        assert "give-up" in r2["fallback_candidates"]
        assert r2["dictionary_url"] == "dict://give%20up"

        r3 = _parse_dict("", "well-known")
        assert r3["normalized_query"] == "well-known" and "well known" in r3["fallback_candidates"]

        assert _parse_dict("", "The deliberate choice was made.")["fallback_candidates"] == []

        r5 = _parse_dict("", "   ...  ")
        assert r5["normalized_query"] == "" and r5["dictionary_url"] is None

    def test_extract_term_from_webkit_lookup_menu_titles(self) -> None:
        for title, expected in (
            ("查询“deliberate”", "deliberate"),
            ("Look Up “give up”", "give up"),
            ('Look Up "workforce"', "workforce"),
            ("查询「刻意」", "刻意"),
            ("Look Up", None),
            ("查询", None),
        ):
            assert _parse_dict("", "", menu_title=title)["menu_title_term"] == expected


class TestLocalDictionaryPopoverContracts:
    def test_zero_show_definition_calls_remain_anywhere_in_app_sources(self) -> None:
        offenders = [
            str(p.relative_to(REPO_ROOT))
            for p in sorted(APP_SOURCES.rglob("*.swift"))
            if re.search(r"\bshowDefinition\s*\(", strip_swift_comments_and_strings(p.read_text(encoding="utf-8")))
        ]
        assert offenders == [], f"Found forbidden `showDefinition(` calls in {offenders}"

    def test_practice_webview_routes_lookup_and_overrides_webkit_context_menu(self) -> None:
        webview_raw = (APP_SOURCES / "Web" / "KoolearnWebView.swift").read_text(encoding="utf-8")
        webview_code = strip_swift_comments_and_strings(webview_raw)

        for token in (
            "var onPresentLocalDictionaryLookup",
            "onPresentLocalDictionaryLookup = nil",
            "LocalDictionaryFormatter.extractTermFromLookupMenuTitle",
            "handleLocalDictionaryLookUpMenuItem",
        ):
            assert token in webview_code
        assert "IELTSLocalDictionaryLookUp" in webview_raw

        ctx_idx = webview_raw.index("func triggerLocalDictionaryLookupFromContextMenu(")
        ctx_body = webview_raw[ctx_idx : webview_raw.index("private func webViewAnchorRect(", ctx_idx)]
        assert "Double(webView.pageZoom)" in ctx_body
        assert "cssX * zoom" in ctx_body
        assert "cssY * zoom" in ctx_body
        assert "anchorRect = fallbackClickRect" in ctx_body

        will_open_idx = webview_raw.index("override func willOpenMenu(")
        will_open_tail = webview_raw[will_open_idx : will_open_idx + 2200]
        lookup_pos = will_open_tail.index("IELTSLocalDictionaryLookUp")
        pure_guard_pos = will_open_tail.index("guard controller.isPureModeEnabled else { return }")
        assert lookup_pos < pure_guard_pos

        practice_path = APP_SOURCES / "Views" / "Practice" / "PracticeStudioView.swift"
        practice_code = strip_swift_comments_and_strings(practice_path.read_text(encoding="utf-8"))
        for token in (
            "controller.onPresentLocalDictionaryLookup =",
            "LocalDictionaryPopoverPresenter.shared.present(",
            "LocalDictionaryPopoverPresenter.shared.dismiss()",
            "controller.onPresentLocalDictionaryLookup = nil",
        ):
            assert token in practice_code

    def test_local_dictionary_popover_offline_and_lifecycle_contracts(self) -> None:
        raw = (APP_SOURCES / "Views" / "Shared" / "LocalDictionaryPopover.swift").read_text(encoding="utf-8")
        uncommented = strip_css_and_swift_comments(raw)
        code = strip_swift_comments_and_strings(raw)

        for token in (
            "DCSCopyTextDefinition",
            "LocalDictionaryFormatter.dictionaryAppURL",
            "NSWorkspace.shared.open",
            "lookupQueue.async",
            "ViewsMemoryCacheRegistry.shared.registerPurgeHandler",
            ".transient",
            "popoverDidClose",
            "removeEscapeMonitor()",
            "NSEvent.removeMonitor",
            "DSChip(",
            "HangingIconRow(",
        ):
            assert token in code
        for forbidden in ("URLSession", "WKWebView", "wikipedia", "维基百科", "https://", "http://"):
            assert forbidden.lower() not in uncommented.lower(), (
                f"LocalDictionaryPopover.swift must not reference `{forbidden}`"
            )
        for forbidden_code in ("Picker(", "FlatTabs(", "DS.Color.hairline", "class ObservabilityLifecycleBridge"):
            assert forbidden_code not in code

        bridge_path = APP_SOURCES / "Views" / "Shared" / "ObservabilityLifecycleBridge.swift"
        assert bridge_path.is_file()
        bridge_code = strip_swift_comments_and_strings(bridge_path.read_text(encoding="utf-8"))
        assert "public final class ObservabilityLifecycleBridge" in bridge_code

        clip_host_path = APP_SOURCES / "Views" / "Shared" / "ClipHostContainer.swift"
        assert clip_host_path.is_file()
        clip_host_code = strip_swift_comments_and_strings(clip_host_path.read_text(encoding="utf-8"))
        for token in (
            "public struct ClipHostContainer",
            "public struct DictionaryLookupRequest",
            "CGPoint(x: 180, y: 180)",
        ):
            assert token in clip_host_code
