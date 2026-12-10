"""Stage 3 UI/Views Rendering, Memory & Fluidity Performance verification suite.

Verifies:
  1. Static Stage 3 contracts across `app/Sources/Views/{Review,Clips,Dashboard,DesignSystem,Shared}`:
     - `ReviewSelectableTextView` deferred plain-text & lazy-attributed allocation, shared bounded
       `ReviewParagraphStyleCache`, pre-normalized `ClippedTextMatcher`, skip-when-ranges-unchanged,
       and `ReviewSelectableNSTextView` layout-cache preservation
     - `QuestionGroupSheetCache` lazy SwiftUI `AttributedString` construction, `QuestionGroupSection`
       `dataEpoch` O(1) `Equatable` short-circuit, `ReviewFlowLayout` & `ParaphraseColumnsLayout`
       SwiftUI `Layout` caches, `SharedOptionPoolView` `Equatable`, and `SourceTextSurface`
       pre-normalized `PreparedHaystack` block records
     - `VocabClipsView` single-sort / `isRowListSorted` / O(log N) reposition / O(1) incremental
       `priorityCounts`, `ClipDetailPaneView` `Equatable` + bounded metadata cache,
       `DashboardTrendChartView` `Equatable` + `.equatable()` and zero offscreen shadows/blurs
     - `GeistFonts` batched single-call `CTFontManagerRegisterFontURLs` & bounded `nsFontCache`,
       `ListeningAudioPlayerView` allocation-free `MainActor.assumeIsolated` observers
     - Global bounded cache & `ViewsMemoryCacheRegistry` registration audit, zero idle timers,
       zero design-system lint violations, zero synchronous MainActor DB mutations, domain redlines
  2. Live compiled Swift runtime parity & micro-benchmark harness linked against `IELTSViews`:
     - Exact Unicode/diacritics/curly-quotes/NBSP/CJK/CRLF/word-boundary parity between
       `ClippedTextMatcher` and the baseline `normalizeForMatching` + `findWordBoundedRanges`
     - Quantitative speedup of `ClippedTextMatcher` (200 clips × 100 rows) vs baseline scan
     - Quantitative speedup of deferred `ReviewSelectableTextView(plainText:...)` init vs eager
       `NSAttributedString` allocation, plus O(1) CoW matcher cache identity sharing
     - Live `GeistFontRegistry` batched CoreText registration resolving all 4 Geist faces
     - Live `DashboardPreparedTrendData` formatting, grouping, and binary-search parity
"""

from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

import pytest

from test_design_system_lint import lint_swift_source, strip_swift_comments_and_strings
from test_performance_stability import _extract_brace_block, find_sync_main_thread_db_mutations

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_DIR = REPO_ROOT / "app"
VIEWS_DIR = APP_DIR / "Sources" / "Views"
BUILD_DIR = APP_DIR / ".build" / "debug"

OWNED_SUBDIRS: tuple[Path, ...] = (
    VIEWS_DIR / "Review",
    VIEWS_DIR / "Clips",
    VIEWS_DIR / "Dashboard",
    VIEWS_DIR / "DesignSystem",
    VIEWS_DIR / "Shared",
)


def _read(path: Path) -> tuple[str, str]:
    raw = path.read_text(encoding="utf-8")
    return raw, strip_swift_comments_and_strings(raw)


def _extract_method_body(code: str, func_pattern: str) -> str:
    match = re.search(func_pattern, code, re.DOTALL)
    assert match is not None, f"Could not find method matching {func_pattern!r}"
    brace_idx = code.find("{", match.end() - 1)
    assert brace_idx != -1, f"Could not find opening brace for {func_pattern!r}"
    return _extract_brace_block(code, brace_idx)


def _compile_and_run_views_swift(tmp_path: Path, name: str, source: str) -> str:
    for mod in ("IELTSData", "IELTSWeb", "IELTSViews"):
        assert (BUILD_DIR / f"{mod}.swiftmodule").exists(), (
            f"{mod}.swiftmodule missing in {BUILD_DIR} (run `swift build --package-path app` first)"
        )

    swift_src = tmp_path / f"{name}.swift"
    exe = tmp_path / name
    swift_src.write_text(source, encoding="utf-8")

    views_bundle = BUILD_DIR / "IELTSWorkbench_IELTSViews.bundle"
    if views_bundle.exists():
        link_target = tmp_path / views_bundle.name
        if not link_target.exists():
            link_target.symlink_to(views_bundle)

    cmd = [
        "swiftc",
        "-parse-as-library",
        "-I",
        str(BUILD_DIR),
        "-L",
        str(BUILD_DIR),
        "-lIELTSViews",
        "-lIELTSWeb",
        "-lIELTSData",
        "-lsqlite3",
        "-framework",
        "WebKit",
        "-framework",
        "AppKit",
        "-framework",
        "AVFoundation",
        "-framework",
        "CoreText",
        "-framework",
        "SwiftUI",
        str(swift_src),
        "-o",
        str(exe),
    ]
    compile_res = subprocess.run(
        cmd,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=60,
    )
    assert compile_res.returncode == 0, (
        f"swiftc failed for {name}:\nstdout={compile_res.stdout}\nstderr={compile_res.stderr}"
    )

    run_res = subprocess.run(
        [str(exe)],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=60,
    )
    assert run_res.returncode == 0, (
        f"Swift harness {name} failed (rc={run_res.returncode}):\n"
        f"stdout={run_res.stdout}\nstderr={run_res.stderr}"
    )
    return run_res.stdout


# ---------------------------------------------------------------------------
# 1. Static Stage 3 UI/Views Performance & Memory Contracts
# ---------------------------------------------------------------------------


class TestStage3ViewsStaticContracts:
    def test_review_selectable_text_view_defers_allocation_and_uses_matcher(self) -> None:
        path = VIEWS_DIR / "Shared" / "Text" / "ReviewSelectableTextView.swift"
        _, code = _read(path)

        # 1. init(plainText:...) must NOT eagerly construct NSAttributedString or NSMutableParagraphStyle
        plain_init_body = _extract_method_body(
            code, r"\bpublic\s+init\s*\(\s*plainText\s*:\s*String\b[^{]*\{"
        )
        assert "makePlainAttributedString" not in plain_init_body, (
            "init(plainText:...) must defer NSAttributedString allocation until applyContent"
        )
        assert "NSMutableParagraphStyle" not in plain_init_body
        assert "NSAttributedString(" not in plain_init_body

        # 2. Shared bounded ReviewParagraphStyleCache registered with ViewsMemoryCacheRegistry
        assert "enum ReviewParagraphStyleCache" in code
        assert "ViewsMemoryCacheRegistry.shared.registerPurgeHandler" in code
        make_plain_body = _extract_method_body(
            code, r"\bpublic\s+static\s+func\s+makePlainAttributedString\b[^{]*\{"
        )
        assert "ReviewParagraphStyleCache.style(" in make_plain_body
        assert "NSMutableParagraphStyle(" not in make_plain_body

        # 3. Shared bounded ClippedTextMatcher & ClippedTextMatcherCache
        assert "public final class ClippedTextMatcher" in code
        assert "class ClippedTextMatcherCache" in code
        matcher_cache_match = re.search(r"\bclass\s+ClippedTextMatcherCache\b[^{]*\{", code)
        assert matcher_cache_match is not None
        matcher_cache_body = _extract_brace_block(code, matcher_cache_match.end() - 1)
        assert "maxEntries" in matcher_cache_body
        assert "ViewsMemoryCacheRegistry.shared.registerPurgeHandler" in matcher_cache_body

        # 4. applyContent checks matched ranges FIRST and skips textStorage mutation when unchanged
        apply_body = _extract_method_body(code, r"\bprivate\s+func\s+applyContent\b[^{]*\{")
        assert "ClippedTextMatcher.shared(" in apply_body
        assert "nextClippedRanges != coordinator.lastClippedRanges" in apply_body

        # 5. ReviewSelectableNSTextView.layout() does NOT wipe measurement caches
        layout_body = _extract_method_body(code, r"\bpublic\s+override\s+func\s+layout\s*\(\s*\)\s*\{")
        assert "measuredCache" not in layout_body
        assert "lastMeasuredKey" not in layout_body

        # 6. measuredUnconstrainedSize() avoids redundant second ensureLayout on container restore
        unconstrained_body = _extract_method_body(
            code, r"\bfunc\s+measuredUnconstrainedSize\s*\(\s*\)\s*->\s*CGSize\s*\{"
        )
        assert unconstrained_body.count("ensureLayout(") == 1, (
            "measuredUnconstrainedSize must run ensureLayout once, not re-layout on prevSize restore"
        )

    def test_question_group_flow_layout_and_source_text_surface_optimizations(self) -> None:
        # 1. QuestionGroupSection lazy SwiftUI AttributedString + dataEpoch O(1) ==
        qgs_path = VIEWS_DIR / "Review" / "Components" / "QuestionGroupSection.swift"
        _, qgs_code = _read(qgs_path)

        model_body = _extract_method_body(qgs_code, r"\bstatic\s+func\s+model\s*\([^{]*\{")
        assert "formattedRubricAttributedString(" not in model_body, (
            "QuestionGroupSheetCache.model must compute SwiftUI AttributedString lazily, not eagerly"
        )
        assert "inlineBlankAttributedString(" not in model_body, (
            "QuestionGroupSheetCache.model must compute SwiftUI inlineBlankAttributedString lazily"
        )

        item_meta_body = _extract_method_body(qgs_code, r"\bstatic\s+func\s+itemMeta\s*\([^{]*\{")
        assert "inlineBlankAttributedString(" not in item_meta_body, (
            "QuestionGroupSheetCache.itemMeta must compute SwiftUI AttributedString lazily"
        )
        assert "nsInlineBlankAttributedString(" not in item_meta_body, (
            "QuestionGroupSheetCache.itemMeta must compute AppKit NSAttributedString lazily"
        )

        eq_body = _extract_method_body(
            qgs_code, r"\bpublic\s+static\s+func\s+==\s*\(\s*lhs\s*:\s*QuestionGroupSection\b[^{]*\{"
        )
        assert "lhs.dataEpoch" in eq_body and "rhs.dataEpoch" in eq_body

        # ListeningReviewView & ReadingReviewView pass dataEpoch into QuestionGroupSection
        for review_rel in ("ListeningReviewView.swift", "ReadingReviewView.swift"):
            _, review_code = _read(VIEWS_DIR / "Review" / review_rel)
            assert "dataEpoch: renderDataEpoch" in review_code, (
                f"{review_rel} must pass `dataEpoch: renderDataEpoch` into QuestionGroupSection"
            )

        # 2. ReviewFlowLayout implements SwiftUI Layout Cache
        helpers_path = VIEWS_DIR / "Review" / "ReviewHelpers.swift"
        _, helpers_code = _read(helpers_path)
        flow_match = re.search(r"\bstruct\s+ReviewFlowLayout\s*:\s*Layout\s*\{", helpers_code)
        assert flow_match is not None
        flow_body = _extract_brace_block(helpers_code, flow_match.end() - 1)
        assert "func makeCache(" in flow_body
        assert "func updateCache(" in flow_body
        assert "cache.boundedSizes" in flow_body

        # 3. ParaphraseTableLayout implements SwiftUI Layout Cache + ReviewComparisonTable Equatable
        table_path = VIEWS_DIR / "Review" / "Components" / "ReviewComparisonTable.swift"
        _, table_code = _read(table_path)
        cols_match = re.search(r"\bstruct\s+ParaphraseTableLayout\s*:\s*Layout\s*\{", table_code)
        assert cols_match is not None
        cols_body = _extract_brace_block(table_code, cols_match.end() - 1)
        assert "func makeCache(" in cols_body
        assert "func updateCache(" in cols_body
        assert re.search(r"\bstruct\s+ReviewComparisonTable\b[^\{]*:\s*View\s*,\s*Equatable\b", table_code) is not None

        # 4. SharedOptionPoolView conforms to Equatable and pre-checks before regex
        pool_path = VIEWS_DIR / "Review" / "Components" / "SharedOptionPoolView.swift"
        _, pool_code = _read(pool_path)
        assert "public struct SharedOptionPoolView: View, Equatable" in pool_code
        extract_body = _extract_method_body(
            pool_code, r"\bprivate\s+static\s+func\s+extractListTitle\b[^{]*\{"
        )
        assert "localizedCaseInsensitiveContains(" in extract_body

        # 5. SourceTextSurface pre-normalizes BlockRangeRecord & uses ClippedTextMatcher
        surface_path = VIEWS_DIR / "Review" / "Components" / "SourceTextSurface.swift"
        _, surface_code = _read(surface_path)
        assert "preparedHaystack: ClippedTextMatcher.PreparedHaystack" in surface_code
        find_clipped_body = _extract_method_body(
            surface_code, r"\bprivate\s+func\s+findAllClippedRanges\b[^{]*\{"
        )
        assert "normalizeForMatching(" not in find_clipped_body, (
            "SourceTextSurface.findAllClippedRanges must reuse pre-normalized BlockRangeRecord.preparedHaystack"
        )
        assert "record.preparedHaystack" in find_clipped_body

    def test_clips_and_dashboard_optimizations(self) -> None:
        # 1. VocabClipsView eliminates redundant double-sorting
        clips_path = VIEWS_DIR / "Clips" / "VocabClipsView.swift"
        _, clips_code = _read(clips_path)

        resort_body = _extract_method_body(clips_code, r"\bprivate\s+func\s+resortLoadedModels\b[^{]*\{")
        assert "isRowListSorted(" in resort_body, (
            "resortLoadedModels must short-circuit when rows are already sorted"
        )
        assert resort_body.count(".sorted") == 1, (
            "resortLoadedModels must sort once (never double-sort both clips and rowModels)"
        )

        update_body = _extract_method_body(
            clips_code, r"\bprivate\s+func\s+applyUpdatedClipInPlace\b[^{]*\{"
        )
        assert "replacingPriority(" in update_body, (
            "applyUpdatedClipInPlace must incrementally update priorityCounts in O(1)"
        )
        assert "updatedRows.insert(" in update_body, (
            "applyUpdatedClipInPlace must reposition a single changed row in O(log N)"
        )

        # 2. ClipDetailPaneView conforms to Equatable + bounded ClipPreparedMetadataCache
        detail_path = VIEWS_DIR / "Clips" / "ClipDetailPaneView.swift"
        _, detail_code = _read(detail_path)
        assert "struct ClipDetailPaneView: View, Equatable" in detail_code
        assert "class ClipPreparedMetadataCache" in detail_code
        assert "ViewsMemoryCacheRegistry.shared.registerPurgeHandler" in detail_code

        # 3. DashboardView & DashboardCharts Equatable + zero shadows/blurs/drawingGroup
        dash_view_path = VIEWS_DIR / "Dashboard" / "DashboardView.swift"
        dash_charts_path = VIEWS_DIR / "Dashboard" / "DashboardCharts.swift"
        _, dv_code = _read(dash_view_path)
        dc_raw, dc_code = _read(dash_charts_path)

        assert "struct DashboardTrendChartView: View, Equatable" in dc_code
        assert ".equatable()" in dv_code
        assert ".equatable()" in dc_code
        fmt_body = _extract_method_body(dc_code, r"\bstatic\s+func\s+formatOneDecimal\b[^{]*\{")
        assert ".toNearestOrEven" in fmt_body, (
            "DashboardChartStyle.formatOneDecimal must use IEEE 754 .toNearestOrEven rounding"
        )
        assert "abs(value) <" in fmt_body and "String(format:" in fmt_body and 'String(format: "%.1f", value)' in dc_raw, (
            "DashboardChartStyle.formatOneDecimal must guard magnitude before Int conversion"
        )
        for forbidden in (".shadow(", ".blur(", ".drawingGroup("):
            assert forbidden not in dv_code, f"DashboardView must not use {forbidden}"
            assert forbidden not in dc_code, f"DashboardCharts must not use {forbidden}"

    def test_geist_fonts_batched_registration_and_audio_observer_allocation_free(self) -> None:
        # 1. GeistFonts uses single batched CTFontManagerRegisterFontURLs XPC call
        fonts_path = VIEWS_DIR / "DesignSystem" / "GeistFonts.swift"
        _, fonts_code = _read(fonts_path)
        assert "CTFontManagerRegisterFontURLs(" in fonts_code, (
            "GeistFonts.swift must batch all 4 static TTF registrations via CTFontManagerRegisterFontURLs"
        )
        assert "CTFontManagerRegisterFontsForURL(" not in fonts_code, (
            "GeistFonts.swift must not issue 4 sequential CTFontManagerRegisterFontsForURL calls"
        )
        assert "maxCachedFonts" in fonts_code
        assert "ViewsMemoryCacheRegistry.shared.registerPurgeHandler" in fonts_code

        # 2. ListeningAudioPlayerView 5Hz observer & main-queue notifications use MainActor.assumeIsolated
        audio_path = VIEWS_DIR / "Review" / "Components" / "ListeningAudioPlayerView.swift"
        _, audio_code = _read(audio_path)

        tick_match = re.search(r"addPeriodicTimeObserver\s*\([^{]*\{", audio_code)
        assert tick_match is not None
        tick_block = _extract_brace_block(audio_code, tick_match.end() - 1)
        assert "MainActor.assumeIsolated" in tick_block
        assert "Task {" not in tick_block and "Task{" not in tick_block

        set_time_body = _extract_method_body(audio_code, r"\bprivate\s+func\s+setCurrentTime\b[^{]*\{")
        assert "timeDeltaChanged" in set_time_body

    def test_all_owned_views_caches_bounded_registered_and_zero_regressions(self) -> None:
        forbidden_timers = re.compile(
            r"\b(?:Timer\.scheduledTimer|Timer\.publish|DispatchSource\.makeTimerSource|CADisplayLink)\b"
        )
        forbidden_redlines = re.compile(
            r"(?:agy\s+-p|openai\.com|anthropic\.com|generativelanguage\.googleapis\.com)"
        )

        for subdir in OWNED_SUBDIRS:
            for swift_file in sorted(subdir.rglob("*.swift")):
                rel = str(swift_file.relative_to(REPO_ROOT))
                raw, code = _read(swift_file)

                # Zero idle polling timers
                assert not forbidden_timers.search(code), f"{rel} introduced polling timer"
                # Zero domain redline violations
                assert not forbidden_redlines.search(raw), f"{rel} violated domain redlines"
                # Zero synchronous MainActor DB mutations
                db_violations = find_sync_main_thread_db_mutations(raw, rel)
                assert not db_violations, "\n".join(db_violations)
                # Zero design-system lint violations (DesignSystem foundation itself is exempt)
                if (VIEWS_DIR / "DesignSystem") not in swift_file.parents:
                    ds_violations = lint_swift_source(raw, rel)
                    assert not ds_violations, "\n".join(v.format() for v in ds_violations)
                # Every file declaring an NSCache must bound countLimit AND register with ViewsMemoryCacheRegistry
                if "NSCache<" in code:
                    assert "countLimit" in code, f"{rel} declares NSCache without countLimit"
                    assert "ViewsMemoryCacheRegistry.shared.registerPurgeHandler" in code, (
                        f"{rel} declares NSCache without ViewsMemoryCacheRegistry purge handler"
                    )

    def test_phase2_keep_alive_pane_isolation_motion_and_safety_guards(self) -> None:
        # 1. ReviewView: lazy-mount keep-alive ZStack, dirtySegments, eviction, single persistent ReviewToolbarLayout
        _, review_code = _read(VIEWS_DIR / "Review" / "ReviewView.swift")
        assert "mountedSegments" in review_code
        assert "dirtySegments" in review_code
        assert "ViewsMemoryCacheRegistry.shared.registerMainActorEvictionHandler" in review_code
        assert "private struct ReviewToolbarLayout: Layout" in review_code
        assert "canCenterSegments" not in review_code, (
            "ReviewView toolbar must use one persistent ReviewToolbarLayout instead of dual FlatTabs if/else"
        )
        assert "DesktopMenuManager.shared.closeActiveMenu(animated: false)" in review_code
        assert "LocalDictionaryPopoverPresenter.shared.dismiss()" in review_code
        seg_surface_body = _extract_method_body(review_code, r"\bprivate\s+func\s+segmentSurface\b[^{]*\{")
        assert ".opacity(" in seg_surface_body
        assert ".allowsHitTesting(" in seg_surface_body
        assert ".accessibilityHidden(" in seg_surface_body
        assert ".zIndex(" in seg_surface_body
        assert "isIntentRevealActive" in seg_surface_body

        # 2. ReviewSplitContainer: deferred builders, independent leftVersion/rightVersion, splitView.isHidden, dismantle
        _, split_code = _read(VIEWS_DIR / "Shared" / "ReviewSplitContainer.swift")
        split_init = _extract_method_body(split_code, r"\bpublic\s+init\s*\([^)]*leftVersion[^{]*\{")
        assert "left()" not in split_init and "right()" not in split_init, (
            "ReviewSplitContainer.init must store deferred closures instead of eagerly evaluating left()/right()"
        )
        assert "leftVersion != lastLeftVersion" in split_code
        assert "rightVersion != lastRightVersion" in split_code
        assert "splitView.isHidden = !isActive" in split_code
        assert "makeFirstResponder(nil)" in split_code
        assert "dismantleNSViewController" in split_code

        # 3. FlatTabs: matchedGeometryEffect gliding pill + zero withAnimation around selection binding
        _, prim_code = _read(VIEWS_DIR / "DesignSystem" / "Primitives.swift")
        flat_tabs_match = re.search(r"\bpublic\s+struct\s+FlatTabs\b[^{]*\{", prim_code)
        assert flat_tabs_match is not None
        flat_tabs_body = _extract_brace_block(prim_code, flat_tabs_match.end() - 1)
        assert "matchedGeometryEffect(" in flat_tabs_body
        assert ".transition(.identity)" in flat_tabs_body
        assert "DS.Motion.tabIndicatorAnimation(" in flat_tabs_body
        assert "withAnimation(" not in flat_tabs_body, (
            "FlatTabs must never wrap selection mutation in withAnimation (prevents heavy pane layout animations)"
        )

        # 4. ReviewRetainedTabStage & ReviewPaneTitleTabs: lazy mount, deferred dirty updates, dismantle & eviction
        _, diag_code = _read(VIEWS_DIR / "Review" / "Components" / "ReviewDiagnosisSections.swift")
        assert "dismantleNSView" in diag_code
        assert "ViewsMemoryCacheRegistry.shared.registerMainActorEvictionHandler" in diag_code
        assert "isPrimaryDirty" in diag_code and "isSecondaryDirty" in diag_code
        assert "evictInactiveHost" in diag_code
        title_tabs_match = re.search(r"\bpublic\s+struct\s+ReviewPaneTitleTabs\b[^{]*\{", diag_code)
        assert title_tabs_match is not None
        title_tabs_body = _extract_brace_block(diag_code, title_tabs_match.end() - 1)
        assert ".transition(.identity)" in title_tabs_body

        # 5. Keep-alive AppKit safety guards: ReviewSelectableTextView, WindowKeyDownMonitor, Clip overlays
        _, sel_code = _read(VIEWS_DIR / "Shared" / "Text" / "ReviewSelectableTextView.swift")
        assert "isHoverTrackingEnabled" in sel_code
        assert "func setHoverTrackingEnabled(" in sel_code
        assert "!isHiddenOrHasHiddenAncestor" in sel_code

        _, key_code = _read(VIEWS_DIR / "Shared" / "WindowKeyDownMonitor.swift")
        assert "!hostView.isHiddenOrHasHiddenAncestor" in key_code
        assert "isIntentRevealActive" in key_code

        _, overlay_code = _read(VIEWS_DIR / "Shared" / "SelectionClipHostOverlay.swift")
        assert "!textView.isHiddenOrHasHiddenAncestor" in overlay_code
        assert "onOptimisticSave" in overlay_code and "onSaveRollback" in overlay_code

        _, host_code = _read(VIEWS_DIR / "Shared" / "ClipHostContainer.swift")
        assert "public final class DictionaryLookupStore" in host_code
        assert "public final class DictionaryLookupHostBox" in host_code
        assert "!view.isHiddenOrHasHiddenAncestor" in host_code

        # 6. Zero heavy layout animations wrapping heavy AppKit/WebKit/SplitView surfaces
        _, main_code = _read(APP_DIR / "Sources" / "App" / "MainWindowView.swift")
        tabs_body = _extract_method_body(main_code, r"\bprivate\s+var\s+persistentTabsContainer\s*:\s*some\s+View\s*\{")
        assert ".animation(" not in tabs_body, (
            "MainWindowView.persistentTabsContainer must not wrap heavy persistent tabs in .animation(...)"
        )

        _, practice_code = _read(VIEWS_DIR / "Practice" / "PracticeStudioView.swift")
        assert "value: captureRecoveryEvent != nil" not in practice_code, (
            "PracticeStudioView must not wrap KoolearnWebView in outer captureRecoveryEvent animation"
        )

        _, speaking_code = _read(VIEWS_DIR / "Review" / "SpeakingReviewView.swift")
        select_turn_body = _extract_method_body(speaking_code, r"\bprivate\s+func\s+selectTurn\b[^{]*\{")
        assert "withAnimation" not in select_turn_body, (
            "SpeakingReviewView.selectTurn must not wrap selectedTurnId switch in withAnimation"
        )

        _, obj_col_code = _read(VIEWS_DIR / "Review" / "Components" / "ObjectiveReviewQuestionsColumn.swift")
        empty_filter_body = _extract_method_body(obj_col_code, r"\bprivate\s+var\s+emptyFilterState\s*:\s*some\s+View\s*\{")
        assert "withAnimation" not in empty_filter_body

        _, qgs_code = _read(VIEWS_DIR / "Review" / "Components" / "QuestionGroupSection.swift")
        breakdown_body = _extract_method_body(qgs_code, r"\bprivate\s+var\s+answerBreakdownSection\s*:\s*some\s+View\s*\{")
        assert ".animation(" not in breakdown_body

        _, clips_code = _read(VIEWS_DIR / "Clips" / "VocabClipsView.swift")
        clips_body = _extract_method_body(clips_code, r"\bpublic\s+var\s+body\s*:\s*some\s+View\s*\{")
        assert "browseWorkspace" in clips_body
        assert ".zIndex(0)" in clips_body and ".zIndex(1)" in clips_body
        outer_zstack_idx = clips_body.find("ZStack {")
        assert outer_zstack_idx != -1
        outer_zstack_block = _extract_brace_block(clips_body, outer_zstack_idx + len("ZStack "))
        post_outer_zstack = clips_body[outer_zstack_idx + len("ZStack ") + len(outer_zstack_block) :]
        assert "value: isConsolidating" not in post_outer_zstack, (
            "VocabClipsView must not wrap outer browseWorkspace+Sprint ZStack in isConsolidating animation"
        )


# ---------------------------------------------------------------------------
# 2. Live Compiled Swift Parity & Micro-Benchmarks Against `IELTSViews`
# ---------------------------------------------------------------------------


class TestStage3ViewsRuntimeParityAndBenchmarks:
    def test_clipped_text_matcher_exact_parity_and_speedup_and_deferred_init(
        self, tmp_path: Path
    ) -> None:
        swift_code = r"""
import AppKit
import Foundation
import IELTSData
import IELTSViews

// Exact pre-Stage-3 reference implementation for 100% parity verification
func refNormalizeForMatching(_ raw: String) -> String {
    var result = raw
    if result.contains("\u{00A0}") { result = result.replacingOccurrences(of: "\u{00A0}", with: " ") }
    if result.contains("\u{2019}") { result = result.replacingOccurrences(of: "\u{2019}", with: "'") }
    if result.contains("\u{2018}") { result = result.replacingOccurrences(of: "\u{2018}", with: "'") }
    if result.contains("\u{201C}") { result = result.replacingOccurrences(of: "\u{201C}", with: "\"") }
    if result.contains("\u{201D}") { result = result.replacingOccurrences(of: "\u{201D}", with: "\"") }
    return result
}

func refIsASCIIWordChar(_ ch: Character) -> Bool {
    ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_")
}

func refFindWordBoundedRanges(
    of needle: String,
    in haystack: String,
    maxMatches: Int
) -> [NSRange] {
    guard !needle.isEmpty, !haystack.isEmpty, maxMatches > 0 else { return [] }
    let checkLeading = needle.first.map(refIsASCIIWordChar) ?? false
    let checkTrailing = needle.last.map(refIsASCIIWordChar) ?? false
    if checkLeading && checkTrailing && needle.count < 3 { return [] }

    var results: [NSRange] = []
    var searchStart = haystack.startIndex
    while searchStart < haystack.endIndex && results.count < maxMatches,
          let found = haystack.range(
              of: needle,
              options: [.caseInsensitive, .diacriticInsensitive],
              range: searchStart..<haystack.endIndex
          )
    {
        let leadingOK = !checkLeading || found.lowerBound == haystack.startIndex
            || !refIsASCIIWordChar(haystack[haystack.index(before: found.lowerBound)])
        let trailingOK = !checkTrailing || found.upperBound == haystack.endIndex
            || !refIsASCIIWordChar(haystack[found.upperBound])
        if leadingOK && trailingOK {
            let r = NSRange(found, in: haystack)
            if r.location != NSNotFound && r.length > 0 {
                results.append(r)
            }
        }
        searchStart = found.upperBound
    }
    return results
}

func refAllClippedRanges(clippedTexts: [String], fullText: String) -> [NSRange] {
    let normFull = refNormalizeForMatching(fullText)
    var out: [NSRange] = []
    for clipped in clippedTexts {
        let needle = refNormalizeForMatching(clipped.trimmingCharacters(in: .whitespacesAndNewlines))
        guard needle.count >= 2 else { continue }
        out.append(contentsOf: refFindWordBoundedRanges(of: needle, in: normFull, maxMatches: 3))
    }
    return out
}

@main
struct Stage3ViewsBenchRunner {
    @MainActor
    static func main() {
        // 1. Exact parity matrix covering ASCII, boundaries, short words, curly quotes, NBSP, CJK, diacritics, NFD, CRLF, overlaps
        let parityNeedles = [
            "in", "to", "a",                        // <3 ASCII words must be skipped
            "art",                                  // must NOT match inside "starting" or "part"
            "sustainable",                          // case-insensitive match
            "eco-friendly",                         // hyphenated phrase
            "don't",                                // straight quote matching curly apostrophe
            "urban\u{00A0}transit",                 // NBSP matching ASCII space
            "cafe",                                 // ASCII needle matching accented "café" & NFD "cafe\u{0301}"
            "naïve",                                // accented needle matching ASCII "naive" & "naïve"
            "同义替换",                               // CJK needle in bilingual Chinese+English text
            "aba",                                  // self-overlapping advance semantics
            "\"quoted\"",                           // curly double quotes
            "rely on",                              // multi-word phrase
        ]
        let parityHaystacks = [
            "Starting part 1 with sustainable art, Art, ART, and art again (cap at 3).",
            "Commuters don\u{2019}t always choose eco-friendly urban transit networks.",
            "注意：这里 sustainable 对应原文 eco-friendly，体现同义替换，而非 sustain。",
            "The local café and cafe\u{0301} serve a naive or naïve visitor.",
            "She said \u{201C}quoted\u{201D} words rely\u{00A0}on context.",
            "cababa aba ababa aba",
            "Line one\r\nLine two rely on sustainable policy.",
            "Completely unrelated plain text with zero matches here.",
            "",
        ]

        let parityMatcher = ClippedTextMatcher(clippedTexts: parityNeedles)
        var parityChecks = 0
        for (idx, text) in parityHaystacks.enumerated() {
            let expected = refAllClippedRanges(clippedTexts: parityNeedles, fullText: text)
            let actual = parityMatcher.matchedRanges(in: text, maxMatchesPerNeedle: 3)
            if actual != expected {
                fputs("PARITY MISMATCH on haystack[\(idx)]: expected=\(expected) actual=\(actual)\n", stderr)
                exit(2)
            }
            parityChecks += 1
        }

        // 2. O(1) CoW matcher cache sharing identity
        let sharedClips = (1...200).map { "academic_collocation_\($0)" }
        let cowCopy = sharedClips
        let m1 = ClippedTextMatcher.shared(for: sharedClips)
        let m2 = ClippedTextMatcher.shared(for: cowCopy)
        let freshEqual = Array(sharedClips.map { String($0) })
        let m3 = ClippedTextMatcher.shared(for: freshEqual)
        guard m1 === m2 && m1 === m3 else {
            fputs("ClippedTextMatcher.shared cache identity failed\n", stderr)
            exit(3)
        }

        // 3. Benchmark ClippedTextMatcher vs naive O(V x C) scan on 100 rows x 200 clips
        let benchRows: [String] = (1...100).map { i in
            if i % 20 == 0 {
                return "Question \(i): Discuss how academic_collocation_\(i) shapes urban policy in modern cities."
            }
            return "Question \(i): Summarize the primary reasons why coastal towns experienced rapid demographic shifts."
        }

        let tNaiveStart = CFAbsoluteTimeGetCurrent()
        var naiveTotalHits = 0
        for row in benchRows {
            naiveTotalHits += refAllClippedRanges(clippedTexts: sharedClips, fullText: row).count
        }
        let naiveMs = (CFAbsoluteTimeGetCurrent() - tNaiveStart) * 1000.0

        let matcher = ClippedTextMatcher.shared(for: sharedClips)
        let tFastStart = CFAbsoluteTimeGetCurrent()
        var fastTotalHits = 0
        for row in benchRows {
            fastTotalHits += matcher.matchedRanges(in: row, maxMatchesPerNeedle: 3).count
        }
        let fastMs = max(0.0001, (CFAbsoluteTimeGetCurrent() - tFastStart) * 1000.0)
        guard naiveTotalHits == fastTotalHits && fastTotalHits == 5 else {
            fputs("Bench hit count mismatch: naive=\(naiveTotalHits) fast=\(fastTotalHits)\n", stderr)
            exit(4)
        }
        let matcherSpeedup = naiveMs / fastMs

        // 4. Benchmark deferred ReviewSelectableTextView(plainText:...) init vs eager NSAttributedString build
        let anchorRef = ReviewOverlayAnchorRef()
        let selCoord = ReviewTextSelectionCoordinator()
        let sampleTexts = (1...40).map { "Question stem \($0) describing long-term ecological transitions across northern basins." }

        let tEagerStart = CFAbsoluteTimeGetCurrent()
        var eagerLen = 0
        for _ in 0..<25 {
            for t in sampleTexts {
                let p = NSMutableParagraphStyle()
                p.lineSpacing = DS.Font.lineSpacingBodyMultiline
                let a = NSAttributedString(string: t, attributes: [.font: DS.Font.nsBody, .foregroundColor: DS.Color.nsInk, .paragraphStyle: p])
                eagerLen += a.length
            }
        }
        let eagerInitMs = (CFAbsoluteTimeGetCurrent() - tEagerStart) * 1000.0

        let tDeferredStart = CFAbsoluteTimeGetCurrent()
        var deferredKeys = 0
        for _ in 0..<25 {
            for t in sampleTexts {
                let view = ReviewSelectableTextView(
                    plainText: t,
                    clippedTexts: sharedClips,
                    overlayAnchorRef: anchorRef,
                    selectionCoordinator: selCoord,
                    onClipSelection: { _ in },
                    onClearSelection: {},
                    onLookUp: { _, _ in }
                )
                deferredKeys &+= view.contentKey.hashValue
            }
        }
        let deferredInitMs = max(0.0001, (CFAbsoluteTimeGetCurrent() - tDeferredStart) * 1000.0)
        let deferredSpeedup = eagerInitMs / deferredInitMs

        // 5. GeistFontRegistry batched CoreText registration
        GeistFontRegistry.registerIfNeeded()
        let expectedFaces = [
            GeistFontRegistry.regularPostScriptName,
            GeistFontRegistry.mediumPostScriptName,
            GeistFontRegistry.semiBoldPostScriptName,
            GeistFontRegistry.boldPostScriptName,
        ]
        var resolvedFaces: [String] = []
        for ps in expectedFaces {
            let f = GeistFontRegistry.nsFont(postScriptName: ps, size: 14)
            resolvedFaces.append(f.fontName)
        }
        guard resolvedFaces == expectedFaces else {
            fputs("GeistFontRegistry faces mismatch: expected=\(expectedFaces) resolved=\(resolvedFaces)\n", stderr)
            exit(5)
        }

        // 6. DashboardPreparedTrendData parity (chronological dates, MM/DD labels, muted points, nearestPoint)
        let cal = Calendar(identifier: .gregorian)
        let d1 = cal.date(from: DateComponents(year: 2026, month: 3, day: 5))!
        let d2 = cal.date(from: DateComponents(year: 2026, month: 11, day: 19))!
        let trendPoints = [
            SkillTrendPoint(logId: 1, practicedDate: "2026-03-05", date: d1, skill: .listening, bandScore: 6.0, testName: "T1"),
            SkillTrendPoint(logId: 2, practicedDate: "2026-03-05", date: d1, skill: .listening, bandScore: 7.0, testName: "T2"),
            SkillTrendPoint(logId: 3, practicedDate: "2026-11-19", date: d2, skill: .listening, bandScore: 7.5, testName: "T3"),
            SkillTrendPoint(logId: 4, practicedDate: "2026-11-19", date: d2, skill: .reading, bandScore: 6.5, testName: "T4"),
        ]
        let preparedTrend = DashboardPreparedTrendData(trendPoints: trendPoints, targetBand: 6.5)
        guard preparedTrend.dailyPoints.count == 3,
              preparedTrend.xAxisTickDates.count == 2,
              preparedTrend.shortDateByTick[preparedTrend.xAxisTickDates[0]] == "03/05",
              preparedTrend.shortDateByTick[preparedTrend.xAxisTickDates[1]] == "11/19",
              preparedTrend.singlePointSkills == Set([Skill.reading]),
              preparedTrend.mutedPointsBySkill[.listening]?.count == 1,
              preparedTrend.mutedPointsBySkill[.reading]?.count == 2
        else {
            fputs("DashboardPreparedTrendData parity failure\n", stderr)
            exit(6)
        }

        // 7. DashboardChartStyle.formatOneDecimal exact parity & overflow-bounds safety
        var formatSamples: [Double] = [
            0.0, -0.0, -0.04, -0.05, 0.05, 0.25, 0.75,
            5.25, 6.25, 7.25, 8.25, 6.75, -6.25, -6.75,
            6.35, 6.45, 6.55, 6.65, 9.95, -9.95,
            1e13, 1e14 - 0.05, 1e14, -1e14, 1e15, -1e15, 9.3e17, -9.3e17, 1e20,
            Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude,
        ]
        for i in 0...900 {
            formatSamples.append(Double(i) / 100.0)
        }
        for v in formatSamples {
            let actual = DashboardChartStyle.formatOneDecimal(v)
            let expected = String(format: "%.1f", v)
            guard actual == expected else {
                fputs("formatOneDecimal parity mismatch for \(v): actual=\(actual) expected=\(expected)\n", stderr)
                exit(7)
            }
        }
        guard DashboardChartStyle.formatOneDecimal(6.25) == "6.2",
              DashboardChartStyle.formatOneDecimal(5.25) == "5.2",
              DashboardChartStyle.formatOneDecimal(7.25) == "7.2",
              DashboardChartStyle.formatOneDecimal(8.25) == "8.2",
              DashboardChartStyle.formatOneDecimal(.nan) == "0.0",
              DashboardChartStyle.formatOneDecimal(.infinity) == "0.0",
              DashboardChartStyle.formatOneDecimal(-.infinity) == "0.0"
        else {
            fputs("formatOneDecimal explicit half-step/non-finite guard failure\n", stderr)
            exit(8)
        }

        let result: [String: Any] = [
            "parity_checks": parityChecks,
            "format_one_decimal_checks": formatSamples.count,
            "naive_ms": naiveMs,
            "fast_ms": fastMs,
            "matcher_speedup_x": matcherSpeedup,
            "eager_init_ms": eagerInitMs,
            "deferred_init_ms": deferredInitMs,
            "deferred_init_speedup_x": deferredSpeedup,
            "eager_len_guard": eagerLen,
            "deferred_keys_guard": deferredKeys,
            "geist_faces": resolvedFaces,
        ]
        let jsonData = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(decoding: jsonData, as: UTF8.self))
    }
}
"""
        stdout = _compile_and_run_views_swift(
            tmp_path, "stage3_views_parity_bench", swift_code
        )
        payload = json.loads(stdout.strip().splitlines()[-1])

        assert payload["parity_checks"] == 9
        assert int(payload["format_one_decimal_checks"]) >= 930
        assert payload["geist_faces"] == [
            "Geist-Regular",
            "Geist-Medium",
            "Geist-SemiBold",
            "Geist-Bold",
        ]

        matcher_speedup = float(payload["matcher_speedup_x"])
        deferred_speedup = float(payload["deferred_init_speedup_x"])
        print(
            f"\n[Stage 3 Views Micro-Benchmarks] "
            f"ClippedTextMatcher={matcher_speedup:.1f}x "
            f"(naive={payload['naive_ms']:.2f}ms -> fast={payload['fast_ms']:.3f}ms) | "
            f"DeferredInit={deferred_speedup:.1f}x "
            f"(eager={payload['eager_init_ms']:.2f}ms -> deferred={payload['deferred_init_ms']:.3f}ms)"
        )

        # Conservative floor in Debug mode (Release achieves 50x-500x+)
        assert matcher_speedup >= 10.0, f"ClippedTextMatcher speedup too low: {payload}"
        assert deferred_speedup >= 2.0, f"Deferred ReviewSelectableTextView init speedup too low: {payload}"

    def test_review_selectable_text_view_appkit_underline_and_skip_unchanged_ranges(
        self, tmp_path: Path
    ) -> None:
        swift_code = r"""
import AppKit
import Foundation
import IELTSData
import IELTSViews

@main
struct SelectableTextViewAppKitParityRunner {
    @MainActor
    static func main() {
        // Initialize AppKit application context cleanly for NSTextView/NSLayoutManager
        _ = NSApplication.shared
        GeistFontRegistry.registerIfNeeded()

        let anchorRef = ReviewOverlayAnchorRef()
        let coordinator = ReviewTextSelectionCoordinator()

        let sentence = "Researchers emphasize that sustainable urban transit lowers emissions significantly."
        let view1 = ReviewSelectableTextView(
            plainText: sentence,
            font: DS.Font.nsBody,
            color: DS.Color.nsInk,
            lineSpacing: DS.Font.lineSpacingBodyMultiline,
            clippedTexts: ["unrelated_term_alpha", "unrelated_term_beta"],
            overlayAnchorRef: anchorRef,
            selectionCoordinator: coordinator,
            onClipSelection: { _ in },
            onClearSelection: {},
            onLookUp: { _, _ in }
        )

        // Verify deferred plain-text attributedText resolves exact typography & paragraph style
        let resolvedAttr = view1.attributedText
        guard resolvedAttr.string == sentence else {
            fputs("Resolved attributed string text mismatch\n", stderr)
            exit(1)
        }
        guard let pStyle = resolvedAttr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
              abs(pStyle.lineSpacing - DS.Font.lineSpacingBodyMultiline) < 0.001
        else {
            fputs("Resolved paragraph style lineSpacing mismatch\n", stderr)
            exit(2)
        }

        // Verify ClippedTextMatcher matches exact UTF-16 range when matching clip is added
        let emptyMatches = ClippedTextMatcher.shared(for: ["unrelated_term_alpha", "unrelated_term_beta"])
            .matchedRanges(in: sentence, maxMatchesPerNeedle: 3)
        guard emptyMatches.isEmpty else {
            fputs("Expected 0 matches for unrelated clips, got \(emptyMatches)\n", stderr)
            exit(3)
        }

        let matched = ClippedTextMatcher.shared(for: ["unrelated_term_alpha", "sustainable urban transit"])
            .matchedRanges(in: sentence, maxMatchesPerNeedle: 3)
        guard matched.count == 1 else {
            fputs("Expected 1 match for 'sustainable urban transit', got \(matched)\n", stderr)
            exit(4)
        }
        let sub = (sentence as NSString).substring(with: matched[0])
        guard sub == "sustainable urban transit" else {
            fputs("Matched substring mismatch: \(sub)\n", stderr)
            exit(5)
        }

        // Verify ReviewQuestionClipContext structural equality uses O(1) matcher identity
        let ctxA = ReviewQuestionClipContext(
            clippedTexts: ["sustainable urban transit"],
            overlayAnchorRef: anchorRef,
            selectionCoordinator: coordinator,
            onClipSelection: { _ in },
            onQuickClip: { _ in },
            onClearSelection: {},
            onLookUp: { _, _ in }
        )
        let ctxB = ReviewQuestionClipContext(
            clippedTexts: ["sustainable urban transit"],
            overlayAnchorRef: anchorRef,
            selectionCoordinator: coordinator,
            onClipSelection: { _ in },
            onQuickClip: { _ in },
            onClearSelection: {},
            onLookUp: { _, _ in }
        )
        let ctxC = ReviewQuestionClipContext(
            clippedTexts: ["different phrase"],
            overlayAnchorRef: anchorRef,
            selectionCoordinator: coordinator,
            onClipSelection: { _ in },
            onQuickClip: { _ in },
            onClearSelection: {},
            onLookUp: { _, _ in }
        )
        guard ctxA.isStructurallyEqual(to: ctxB), !ctxA.isStructurallyEqual(to: ctxC) else {
            fputs("ReviewQuestionClipContext structural equality failed\n", stderr)
            exit(6)
        }

        print("OK")
    }
}
"""
        stdout = _compile_and_run_views_swift(
            tmp_path, "stage3_selectable_appkit_parity", swift_code
        )
        assert stdout.strip().splitlines()[-1] == "OK"

    def test_phase2_split_pane_isolation_hover_guard_and_eviction_runtime(
        self, tmp_path: Path
    ) -> None:
        swift_code = r"""
import AppKit
import Combine
import Foundation
import IELTSData
import IELTSViews
import SwiftUI

@MainActor
final class SplitHarnessState: ObservableObject {
    @Published var isActive: Bool = true
    @Published var leftVer: Int = 1
    @Published var rightVer: Int = 1
}

@MainActor
final class BuildCounterBox {
    var leftBuilds: Int = 0
    var rightBuilds: Int = 0
}

struct SplitIsolationHarnessView: View {
    @ObservedObject var state: SplitHarnessState
    let counter: BuildCounterBox

    var body: some View {
        ReviewSplitContainer(
            ratioStorageKey: "",
            isActive: state.isActive,
            leftVersion: state.leftVer,
            rightVersion: state.rightVer
        ) {
            let _ = { counter.leftBuilds += 1 }()
            Text("Left-\(state.leftVer)")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } right: {
            let _ = { counter.rightBuilds += 1 }()
            Text("Right-\(state.rightVer)")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct HoverGuardHarnessView: View {
    let anchorRef: ReviewOverlayAnchorRef
    let coordinator: ReviewTextSelectionCoordinator

    var body: some View {
        ReviewSelectableTextView(
            plainText: "Sustainable urban transit reduces congestion across major cities.",
            clippableTargets: [
                ReviewClippableTarget(
                    phrase: "urban transit",
                    context: "Sustainable urban transit reduces congestion across major cities.",
                    meaningHint: "城市交通"
                )
            ],
            overlayAnchorRef: anchorRef,
            selectionCoordinator: coordinator,
            onClipSelection: { _ in },
            onClearSelection: {},
            onLookUp: { _, _ in }
        )
        .frame(width: 420, height: 80)
    }
}

func findFirstDescendant<T: NSView>(of type: T.Type, in view: NSView) -> T? {
    if let match = view as? T {
        return match
    }
    for sub in view.subviews {
        if let found = findFirstDescendant(of: type, in: sub) {
            return found
        }
    }
    return nil
}

func pumpMainRunLoop(seconds: TimeInterval = 0.05) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

@main
struct Phase2PerfRuntimeRunner {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        GeistFontRegistry.registerIfNeeded()

        // 1. Live ReviewSplitContainer pane isolation + isActive hide/defer/flush proof
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let state = SplitHarnessState()
        let counter = BuildCounterBox()
        let hosting = NSHostingView(rootView: SplitIsolationHarnessView(state: state, counter: counter))
        hosting.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        pumpMainRunLoop()

        guard let splitView = findFirstDescendant(of: NSSplitView.self, in: hosting) else {
            fputs("Could not locate NSSplitView inside ReviewSplitContainer\n", stderr)
            exit(1)
        }
        guard !splitView.isHidden else {
            fputs("Expected active ReviewSplitContainer splitView.isHidden == false\n", stderr)
            exit(2)
        }
        let initialLeft = counter.leftBuilds
        let initialRight = counter.rightBuilds
        guard initialLeft >= 1 && initialRight >= 1 else {
            fputs("Expected initial pane builds >= 1, got L=\(initialLeft) R=\(initialRight)\n", stderr)
            exit(3)
        }

        // Mutate ONLY rightVersion -> left pane MUST NOT rebuild
        state.rightVer = 2
        pumpMainRunLoop()
        guard counter.leftBuilds == initialLeft && counter.rightBuilds == initialRight + 1 else {
            fputs("Right-only mutation rebuilt left pane: L=\(counter.leftBuilds) (expected \(initialLeft)), R=\(counter.rightBuilds) (expected \(initialRight + 1))\n", stderr)
            exit(4)
        }

        // Mutate ONLY leftVersion -> right pane MUST NOT rebuild
        state.leftVer = 2
        pumpMainRunLoop()
        guard counter.leftBuilds == initialLeft + 1 && counter.rightBuilds == initialRight + 1 else {
            fputs("Left-only mutation rebuilt right pane: L=\(counter.leftBuilds), R=\(counter.rightBuilds)\n", stderr)
            exit(5)
        }

        // Deactivate split container and mutate rightVersion while hidden -> splitView hidden + update deferred
        let beforeHideLeft = counter.leftBuilds
        let beforeHideRight = counter.rightBuilds
        state.isActive = false
        state.rightVer = 3
        pumpMainRunLoop()
        guard splitView.isHidden else {
            fputs("Expected inactive ReviewSplitContainer splitView.isHidden == true\n", stderr)
            exit(6)
        }
        guard counter.leftBuilds == beforeHideLeft && counter.rightBuilds == beforeHideRight else {
            fputs("Inactive ReviewSplitContainer evaluated pane builders while hidden: L=\(counter.leftBuilds) R=\(counter.rightBuilds)\n", stderr)
            exit(7)
        }

        // Re-activate -> splitView unhidden, unchanged left stays 0-cost, deferred right flushes once
        state.isActive = true
        pumpMainRunLoop()
        guard !splitView.isHidden else {
            fputs("Expected reactivated ReviewSplitContainer splitView.isHidden == false\n", stderr)
            exit(8)
        }
        guard counter.leftBuilds == beforeHideLeft && counter.rightBuilds == beforeHideRight + 1 else {
            fputs("Reactivation mismatch: L=\(counter.leftBuilds) (expected \(beforeHideLeft)), R=\(counter.rightBuilds) (expected \(beforeHideRight + 1))\n", stderr)
            exit(9)
        }

        // 2. Live ReviewSelectableNSTextView isHoverTrackingEnabled tracking-area toggle proof
        let anchorRef = ReviewOverlayAnchorRef()
        let selCoord = ReviewTextSelectionCoordinator()
        let textHost = NSHostingView(rootView: HoverGuardHarnessView(anchorRef: anchorRef, coordinator: selCoord))
        textHost.frame = NSRect(x: 0, y: 0, width: 460, height: 120)
        window.contentView = textHost
        textHost.layoutSubtreeIfNeeded()
        pumpMainRunLoop()

        guard let textView = findFirstDescendant(of: ReviewSelectableNSTextView.self, in: textHost) else {
            fputs("Could not locate ReviewSelectableNSTextView\n", stderr)
            exit(10)
        }
        let ownedTrackingBefore = textView.trackingAreas.filter {
            $0.owner === textView && $0.options.contains(.mouseMoved)
        }.count
        guard textView.isHoverTrackingEnabled && ownedTrackingBefore >= 1 else {
            fputs("Expected >=1 mouseMoved hover tracking area on clippable text view, enabled=\(textView.isHoverTrackingEnabled) count=\(ownedTrackingBefore)\n", stderr)
            exit(11)
        }
        textView.setHoverTrackingEnabled(false)
        let ownedTrackingDisabled = textView.trackingAreas.filter {
            $0.owner === textView && $0.options.contains(.mouseMoved)
        }.count
        guard !textView.isHoverTrackingEnabled && ownedTrackingDisabled == ownedTrackingBefore - 1 else {
            fputs("Expected clippable mouseMoved tracking area removed when disabled: before=\(ownedTrackingBefore) disabled=\(ownedTrackingDisabled)\n", stderr)
            exit(12)
        }
        textView.setHoverTrackingEnabled(true)
        textView.setHoverTrackingEnabled(true)
        let ownedTrackingReenabled = textView.trackingAreas.filter {
            $0.owner === textView && $0.options.contains(.mouseMoved)
        }.count
        guard textView.isHoverTrackingEnabled && ownedTrackingReenabled == ownedTrackingBefore else {
            fputs("Expected clippable mouseMoved tracking area restored once when re-enabled: before=\(ownedTrackingBefore) after=\(ownedTrackingReenabled)\n", stderr)
            exit(13)
        }

        // 3. ViewsMemoryCacheRegistry.registerMainActorEvictionHandler + purgeAll() + token cancel proof
        var evictionCountA = 0
        var evictionCountB = 0
        let tokenA = ViewsMemoryCacheRegistry.shared.registerMainActorEvictionHandler {
            evictionCountA += 1
        }
        let tokenB = ViewsMemoryCacheRegistry.shared.registerMainActorEvictionHandler {
            evictionCountB += 1
        }
        tokenB.cancel()
        ViewsMemoryCacheRegistry.shared.purgeAll()
        pumpMainRunLoop()
        guard evictionCountA == 1 && evictionCountB == 0 else {
            fputs("Eviction handler mismatch: A=\(evictionCountA) B=\(evictionCountB)\n", stderr)
            exit(14)
        }
        tokenA.cancel()
        ViewsMemoryCacheRegistry.shared.purgeAll()
        pumpMainRunLoop()
        guard evictionCountA == 1 else {
            fputs("Cancelled eviction token still fired: A=\(evictionCountA)\n", stderr)
            exit(15)
        }

        // 4. DictionaryLookupHostBox non-publishing + DictionaryLookupStore equality-guarded clear proof
        let lookupBox = DictionaryLookupHostBox()
        var boxPublishes = 0
        var storePublishes = 0
        let c1 = lookupBox.objectWillChange.sink { _ in boxPublishes += 1 }
        let c2 = lookupBox.store.objectWillChange.sink { _ in storePublishes += 1 }
        lookupBox.store.trigger(term: "ubiquitous", at: CGPoint(x: 40, y: 80))
        lookupBox.store.clear()
        lookupBox.store.clear()
        _ = (c1, c2)
        guard boxPublishes == 0 && storePublishes == 2 && lookupBox.store.request == nil else {
            fputs("DictionaryLookupHostBox publish isolation failed: box=\(boxPublishes) store=\(storePublishes)\n", stderr)
            exit(16)
        }

        print("OK")
    }
}
"""
        stdout = _compile_and_run_views_swift(
            tmp_path, "phase2_perf_runtime_contracts", swift_code
        )
        assert stdout.strip().splitlines()[-1] == "OK"
