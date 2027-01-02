from __future__ import annotations

import json
import re
from pathlib import Path

import pytest

from conftest import (
    APP_DIR,
    REPO_ROOT,
    VIEWS_DIR,
    compile_and_run_swift,
    extract_brace_block,
    extract_method_body,
)
from test_design_system_lint import strip_swift_comments_and_strings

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

def _compile_and_run_views_swift(tmp_path: Path, name: str, source: str) -> str:
    return compile_and_run_swift(
        tmp_path,
        name,
        source,
        modules=("IELTSViews", "IELTSWeb", "IELTSData"),
        frameworks=("WebKit", "AppKit", "AVFoundation", "CoreText", "SwiftUI"),
        parse_as_library=True,
        symlink_views_bundle=True,
        compile_timeout=60.0,
        run_timeout=60.0,
    )

class TestStage3ViewsStaticContracts:
    def test_review_selectable_text_view_defers_allocation_and_uses_matcher(self) -> None:
        _, code = _read(VIEWS_DIR / "Shared" / "Text" / "ReviewSelectableTextView.swift")

        plain_init = extract_method_body(code, r"\bpublic\s+init\s*\(\s*plainText\s*:\s*String\b[^{]*\{")
        for forbidden in ("makePlainAttributedString", "NSMutableParagraphStyle", "NSAttributedString("):
            assert forbidden not in plain_init

        assert "enum ReviewParagraphStyleCache" in code
        assert "ViewsMemoryCacheRegistry.shared.registerPurgeHandler" in code
        make_plain = extract_method_body(code, r"\bpublic\s+static\s+func\s+makePlainAttributedString\b[^{]*\{")
        assert "ReviewParagraphStyleCache.style(" in make_plain
        assert "NSMutableParagraphStyle(" not in make_plain

        assert "public final class ClippedTextMatcher" in code and "class ClippedTextMatcherCache" in code
        assert "nonWhitespaceMask" in code and "normalizedTokens" in code
        assert "func appendFlexibleWhitespaceMatches(" in code
        mc_match = re.search(r"\bclass\s+ClippedTextMatcherCache\b[^{]*\{", code)
        assert mc_match is not None
        mc_body = extract_brace_block(code, mc_match.end() - 1)
        assert "maxEntries" in mc_body and "ViewsMemoryCacheRegistry.shared.registerPurgeHandler" in mc_body

        apply_body = extract_method_body(code, r"\bprivate\s+func\s+applyContent\b[^{]*\{")
        assert "ClippedTextMatcher.shared(" in apply_body
        assert "nextClippedRanges != coordinator.lastClippedRanges" in apply_body

        layout_body = extract_method_body(code, r"\bpublic\s+override\s+func\s+layout\s*\(\s*\)\s*\{")
        assert "measuredCache" not in layout_body and "lastMeasuredKey" not in layout_body

        unconstrained = extract_method_body(code, r"\bfunc\s+measuredUnconstrainedSize\s*\(\s*\)\s*->\s*CGSize\s*\{")
        assert unconstrained.count("ensureLayout(") == 1

    def test_question_group_flow_layout_and_source_text_surface_optimizations(self) -> None:
        _, qgs_code = _read(VIEWS_DIR / "Review" / "Components" / "QuestionGroupSection.swift")
        model_body = extract_method_body(qgs_code, r"\bstatic\s+func\s+model\s*\([^{]*\{")
        assert "formattedRubricAttributedString(" not in model_body
        assert "inlineBlankAttributedString(" not in model_body

        meta_body = extract_method_body(qgs_code, r"\bstatic\s+func\s+itemMeta\s*\([^{]*\{")
        assert "inlineBlankAttributedString(" not in meta_body
        assert "nsInlineBlankAttributedString(" not in meta_body

        eq_body = extract_method_body(qgs_code, r"\bpublic\s+static\s+func\s+==\s*\(\s*lhs\s*:\s*QuestionGroupSection\b[^{]*\{")
        assert "lhs.dataEpoch" in eq_body and "rhs.dataEpoch" in eq_body
        for rel in ("ListeningReviewView.swift", "ReadingReviewView.swift"):
            assert "dataEpoch: renderDataEpoch" in _read(VIEWS_DIR / "Review" / rel)[1]

        _, helpers_code = _read(VIEWS_DIR / "Review" / "ReviewHelpers.swift")
        flow_match = re.search(r"\bstruct\s+ReviewFlowLayout\s*:\s*Layout\s*\{", helpers_code)
        assert flow_match is not None
        flow_body = extract_brace_block(helpers_code, flow_match.end() - 1)
        assert all(t in flow_body for t in ("func makeCache(", "func updateCache(", "cache.boundedSizes"))

        _, table_code = _read(VIEWS_DIR / "Review" / "Components" / "ReviewComparisonTable.swift")
        cols_match = re.search(r"\bstruct\s+ParaphraseTableLayout\s*:\s*Layout\s*\{", table_code)
        assert cols_match is not None
        cols_body = extract_brace_block(table_code, cols_match.end() - 1)
        assert "func makeCache(" in cols_body and "func updateCache(" in cols_body
        assert "struct StructuralSignature: Equatable" in cols_body
        assert "guard cache.signature != nextSignature else { return }" in cols_body
        assert re.search(r"\bstruct\s+ReviewComparisonTable\b[^\{]*:\s*View\s*,\s*Equatable\b", table_code)
        assert "@State private var hoveredRowId" not in table_code
        for token in (
            "class ComparisonRowHoverState: ObservableObject",
            "class ComparisonRowHoverStore",
            "private struct ComparisonRowArrowLeaf: View",
            "private struct ComparisonRowRightCellLeaf: View",
            "private struct ComparisonRowAccessoryLeaf<Accessory: View>: View",
            "hoverStore.clearAll()",
            "lazyAttributed:",
        ):
            assert token in table_code

        _, fix_list_code = _read(VIEWS_DIR / "Review" / "Components" / "ReviewSentenceFixList.swift")
        fix_layout_match = re.search(r"\bstruct\s+ReviewFixRowLayout\s*:\s*Layout\s*\{", fix_list_code)
        assert fix_layout_match is not None
        fix_layout_body = extract_brace_block(fix_list_code, fix_layout_match.end() - 1)
        assert "struct StructuralSignature: Equatable" in fix_layout_body
        assert "guard cache.signature != nextSignature else { return }" in fix_layout_body
        assert "@State private var hoveredItemId" not in fix_list_code
        assert "private struct ReviewSentenceFixRowView: View" in fix_list_code
        assert "if showsClip {" in fix_list_code

        _, clippable_code = _read(VIEWS_DIR / "Shared" / "Text" / "ClippableText.swift")
        assert re.search(
            r"lazyAttributed:\s*@escaping\s*\(\)\s*->\s*NSAttributedString[\s\S]*?onTap:\s*\(\(\)\s*->\s*Void\)\?\s*=\s*nil",
            clippable_code,
        )

        _, pool_code = _read(VIEWS_DIR / "Review" / "Components" / "SharedOptionPoolView.swift")
        assert "public struct SharedOptionPoolView: View, Equatable" in pool_code
        assert "localizedCaseInsensitiveContains(" in extract_method_body(
            pool_code, r"\bprivate\s+static\s+func\s+extractListTitle\b[^{]*\{"
        )

        _, surface_code = _read(VIEWS_DIR / "Review" / "Components" / "SourceTextSurface.swift")
        assert "preparedHaystack: ClippedTextMatcher.PreparedHaystack" in surface_code
        find_clipped = extract_method_body(surface_code, r"\bprivate\s+func\s+findAllClippedRanges\b[^{]*\{")
        assert "normalizeForMatching(" not in find_clipped and "record.preparedHaystack" in find_clipped
        assert "SourceTextRegexCache" not in find_clipped
        assert "flexibleWhitespaceRegex(" not in find_clipped
        assert "NSRegularExpression" not in find_clipped
        assert "matcher.appendFlexibleWhitespaceMatches(" in find_clipped
        find_substr = extract_method_body(surface_code, r"\bprivate\s+static\s+func\s+findSubstringRange\b[^{]*\{")
        assert "SourceTextRegexCache.flexibleWhitespaceRegex(" in find_substr

    def test_clips_and_dashboard_optimizations(self) -> None:
        clips_raw, clips_code = _read(VIEWS_DIR / "Clips" / "VocabClipsView.swift")
        for store_ctor in (
            "ClipsDetailCommandBox()",
            "ClipsSearchRevealState()",
            "ClipsBrowseCallbackBox()",
            "ClipsBrowseObsBox()",
            "ClipNoteFlushCoordinator()",
            "ClipSpeechPlayer()",
        ):
            assert re.search(
                rf"@StateObject\s+private\s+var\s+\w+\s*=\s*UnobservedBox\({re.escape(store_ctor)}\)",
                clips_code,
            ), f"VocabClipsView must own {store_ctor} via @StateObject UnobservedBox"
            assert not re.search(
                rf"@State\s+private\s+var\s+\w+\s*=\s*(?:UnobservedBox\()?{re.escape(store_ctor)}",
                clips_code,
            ), f"VocabClipsView must not eagerly allocate {store_ctor} via @State"
        assert re.search(
            r"\bprivate\s+static\s+let\s+initialSprintMode\s*=\s*ClipsHelpers\.parseSprintMode\(\s*"
            r"ProcessInfo\.processInfo\.environment\[",
            clips_code,
        ), "VocabClipsView must cache IELTS_INITIAL_CLIPS_SPRINT in a private static let"
        assert '"IELTS_INITIAL_CLIPS_SPRINT"' in clips_raw
        clips_init = extract_method_body(clips_code, r"\bpublic\s+init\s*\([\s\S]*?\n\s*\)\s*\{")
        assert "ProcessInfo.processInfo.environment" not in clips_init
        assert "Self.initialSprintMode" in clips_init

        resort_body = extract_method_body(clips_code, r"\bprivate\s+func\s+resortLoadedModels\b[^{]*\{")
        assert "isRowListSorted(" in resort_body and resort_body.count(".sorted") == 1

        update_body = extract_method_body(clips_code, r"\bprivate\s+func\s+applyUpdatedClipInPlace\b[^{]*\{")
        assert "replacingPriority(" in update_body and "updatedRows.insert(" in update_body

        _, detail_code = _read(VIEWS_DIR / "Clips" / "ClipDetailPaneView.swift")
        for token in (
            "struct ClipDetailPaneView: View, Equatable",
            "class ClipPreparedMetadataCache",
            "ViewsMemoryCacheRegistry.shared.registerPurgeHandler",
        ):
            assert token in detail_code

        _, dv_code = _read(VIEWS_DIR / "Dashboard" / "DashboardView.swift")
        assert "@StateObject private var edgeStateBox = UnobservedBox(Set<String>())" in dv_code
        assert "@State private var edgeStateBox" not in dv_code
        dc_raw, dc_code = _read(VIEWS_DIR / "Dashboard" / "DashboardCharts.swift")
        assert "struct DashboardTrendChartView: View, Equatable" in dc_code
        assert ".equatable()" in dv_code and ".equatable()" in dc_code
        fmt_body = extract_method_body(dc_code, r"\bstatic\s+func\s+formatOneDecimal\b[^{]*\{")
        assert ".toNearestOrEven" in fmt_body
        assert "abs(value) <" in fmt_body
        assert "String(format:" in fmt_body
        assert 'String(format: "%.1f", value)' in dc_raw
        for forbidden in (".shadow(", ".blur(", ".drawingGroup("):
            assert forbidden not in dv_code and forbidden not in dc_code
        bar_row_match = re.search(r"\bprivate\s+struct\s+DashboardHorizontalBarRow\s*:\s*View\s*\{", dc_code)
        assert bar_row_match is not None
        bar_row_body = extract_brace_block(dc_code, bar_row_match.end() - 1)
        for removed in ("DSPressableButton", "chevronRight", "dsTrackHover", "dsInteractiveFill", "isHovered", "isEngaged"):
            assert removed not in bar_row_body
        assert "row.isTopItem ? DS.Color.accent : DS.Color.chartMuted" in bar_row_body
        assert ".accessibilityElement(children: .combine)" in bar_row_body
        assert "onSelect" not in dc_code and "actionKey" not in dc_code
        seg_body = extract_method_body(dc_code, r"\bprivate\s+static\s+func\s+segmentIntersectsRect\b[^{]*\{")
        assert "let edges:" not in seg_body and "[(CGFloat, CGFloat)]" not in seg_body
        assert "clipLiangBarskyEdge(" in seg_body
        assert "segMaxX < rect.minX" in seg_body and "segMaxY < rect.minY" in seg_body

        resolve_body = extract_method_body(dc_code, r"\bpublic\s+static\s+func\s+resolve\b[^{]*\{")
        assert "isMonotonicX" in resolve_body
        assert "queryBox" in resolve_body
        assert "let startIdx = lo" in resolve_body and "let endExclusive = lo2" in resolve_body

        pair_body = extract_method_body(dv_code, r"\bprivate\s+func\s+diagnosticChartPair\b[^{]*\{")
        for removed in ("onSelect", "onSelectListeningError", "onSelectReadingError", "onSelectSkillReview"):
            assert removed not in pair_body

    def test_geist_fonts_batched_registration_and_audio_observer_allocation_free(self) -> None:
        _, fonts_code = _read(VIEWS_DIR / "DesignSystem" / "GeistFonts.swift")
        assert "CTFontManagerRegisterFontURLs(" in fonts_code
        assert "CTFontManagerRegisterFontsForURL(" not in fonts_code
        assert "maxCachedFonts" in fonts_code
        assert "ViewsMemoryCacheRegistry.shared.registerPurgeHandler" in fonts_code

        _, audio_code = _read(VIEWS_DIR / "Review" / "Components" / "ListeningAudioPlayerView.swift")
        tick_match = re.search(r"addPeriodicTimeObserver\s*\([^{]*\{", audio_code)
        assert tick_match is not None
        tick_block = extract_brace_block(audio_code, tick_match.end() - 1)
        assert "MainActor.assumeIsolated" in tick_block
        assert "Task {" not in tick_block
        assert "Task{" not in tick_block
        assert "timeDeltaChanged" in extract_method_body(audio_code, r"\bprivate\s+func\s+setCurrentTime\b[^{]*\{")

    def test_all_owned_views_caches_bounded_registered_and_zero_regressions(self) -> None:
        forbidden_timers = re.compile(
            r"\b(?:Timer\.scheduledTimer|Timer\.publish|DispatchSource\.makeTimerSource|CADisplayLink)\b"
        )
        forbidden_redlines = re.compile(r"(?:agy\s+-p|openai\.com|anthropic\.com|generativelanguage\.googleapis\.com)")

        for subdir in OWNED_SUBDIRS:
            for swift_file in sorted(subdir.rglob("*.swift")):
                rel = str(swift_file.relative_to(REPO_ROOT))
                raw, code = _read(swift_file)
                assert not forbidden_timers.search(code), f"{rel} introduced polling timer"
                assert not forbidden_redlines.search(raw), f"{rel} violated domain redlines"
                if "NSCache<" in code:
                    assert "countLimit" in code, f"{rel} declares NSCache without countLimit"
                    assert "ViewsMemoryCacheRegistry.shared.registerPurgeHandler" in code, (
                        f"{rel} declares NSCache without ViewsMemoryCacheRegistry purge handler"
                    )

    def test_phase2_keep_alive_pane_isolation_motion_and_safety_guards(self) -> None:
        _, review_code = _read(VIEWS_DIR / "Review" / "ReviewView.swift")
        for token in (
            "mountedSegments", "dirtySegments", "ViewsMemoryCacheRegistry.shared.registerMainActorEvictionHandler",
            "private struct ReviewToolbarLayout: Layout", "DesktopMenuManager.shared.closeActiveMenu(animated: false)",
            "LocalDictionaryPopoverPresenter.shared.dismiss()",
        ):
            assert token in review_code
        assert "canCenterSegments" not in review_code
        toolbar_layout = extract_method_body(review_code, r"\bstruct\s+ReviewToolbarLayout\b[^{]*\{")
        assert "place(1, x: bounds.midX, anchor: .center" in toolbar_layout, "Skill tabs must stay centred for every skill"
        assert "fetchNextPendingReviewRecordId(skill: skill)" in review_code, "复盘 must open the dashboard queue's next record"
        _, benchmark_code = _read(VIEWS_DIR / "Review" / "Writing" / "WritingBenchmarkPaperView.swift")
        assert "score: criterionScore(for: $0)" in benchmark_code, "整场诊断 must show the scores a narrow toolbar drops"
        seg_surface = extract_method_body(review_code, r"\bprivate\s+func\s+segmentSurface\b[^{]*\{")
        for token in (".opacity(", ".allowsHitTesting(", ".accessibilityHidden(", ".zIndex(", "isIntentRevealActive"):
            assert token in seg_surface

        _, split_code = _read(VIEWS_DIR / "Shared" / "ReviewSplitContainer.swift")
        split_init = extract_method_body(split_code, r"\bpublic\s+init\s*\([^)]*leftVersion[^{]*\{")
        assert "left()" not in split_init and "right()" not in split_init
        for token in (
            "leftVersion != lastLeftVersion",
            "rightVersion != lastRightVersion",
            "splitView.isHidden = !isActive",
            "makeFirstResponder(nil)",
            "dismantleNSViewController",
        ):
            assert token in split_code

        _, prim_code = _read(VIEWS_DIR / "DesignSystem" / "Primitives.swift")
        ft_match = re.search(r"\bpublic\s+struct\s+FlatTabs\b[^{]*\{", prim_code)
        assert ft_match is not None
        ft_body = extract_brace_block(prim_code, ft_match.end() - 1)
        assert all(t in ft_body for t in ("matchedGeometryEffect(", ".transition(.identity)", "DS.Motion.tabIndicatorAnimation("))
        assert "withAnimation(" not in ft_body

        _, diag_code = _read(VIEWS_DIR / "Review" / "Components" / "ReviewDiagnosisSections.swift")
        for token in (
            "dismantleNSView",
            "ViewsMemoryCacheRegistry.shared.registerMainActorEvictionHandler",
            "isPrimaryDirty",
            "isSecondaryDirty",
            "evictInactiveHost",
        ):
            assert token in diag_code
        tt_match = re.search(r"\bpublic\s+struct\s+ReviewPaneTitleTabs\b[^{]*\{", diag_code)
        assert tt_match is not None
        assert ".transition(.identity)" in extract_brace_block(diag_code, tt_match.end() - 1)

        _, sel_code = _read(VIEWS_DIR / "Shared" / "Text" / "ReviewSelectableTextView.swift")
        assert all(t in sel_code for t in ("isHoverTrackingEnabled", "func setHoverTrackingEnabled(", "!isHiddenOrHasHiddenAncestor"))
        _, key_code = _read(VIEWS_DIR / "Shared" / "WindowKeyDownMonitor.swift")
        assert "!hostView.isHiddenOrHasHiddenAncestor" in key_code and "isIntentRevealActive" in key_code
        _, overlay_code = _read(VIEWS_DIR / "Shared" / "SelectionClipHostOverlay.swift")
        assert all(t in overlay_code for t in ("!textView.isHiddenOrHasHiddenAncestor", "onBeginOptimisticSave", "onSaveRollback"))
        _, host_code = _read(VIEWS_DIR / "Shared" / "ClipHostContainer.swift")
        assert all(
            t in host_code
            for t in (
                "public final class DictionaryLookupStore",
                "public final class DictionaryLookupHostBox",
                "!view.isHiddenOrHasHiddenAncestor",
            )
        )

        _, main_code = _read(APP_DIR / "Sources" / "App" / "MainWindowView.swift")
        assert ".animation(" not in extract_method_body(
            main_code, r"\bprivate\s+var\s+persistentTabsContainer\s*:\s*some\s+View\s*\{"
        )
        assert "value: captureRecoveryEvent != nil" not in _read(VIEWS_DIR / "Practice" / "PracticeStudioView.swift")[1]
        assert "withAnimation" not in extract_method_body(
            _read(VIEWS_DIR / "Review" / "SpeakingReviewView.swift")[1],
            r"\bprivate\s+func\s+selectTurn\b[^{]*\{",
        )
        assert "withAnimation" not in extract_method_body(
            _read(VIEWS_DIR / "Review" / "Components" / "ObjectiveReviewQuestionsColumn.swift")[1],
            r"\bprivate\s+var\s+emptyFilterState\s*:\s*some\s+View\s*\{",
        )
        assert ".animation(" not in extract_method_body(
            _read(VIEWS_DIR / "Review" / "Components" / "QuestionGroupSection.swift")[1],
            r"\bprivate\s+var\s+answerBreakdownSection\s*:\s*some\s+View\s*\{",
        )

        _, clips_code = _read(VIEWS_DIR / "Clips" / "VocabClipsView.swift")
        clips_body = extract_method_body(clips_code, r"\bpublic\s+var\s+body\s*:\s*some\s+View\s*\{")
        assert "browseWorkspace" in clips_body
        assert ".zIndex(0)" in clips_body
        assert ".zIndex(1)" in clips_body
        z_idx = clips_body.find("ZStack {")
        assert z_idx != -1
        z_block = extract_brace_block(clips_body, z_idx + len("ZStack "))
        assert "value: isConsolidating" not in clips_body[z_idx + len("ZStack ") + len(z_block) :]

    def test_review_and_shared_stage3_perf_isolation_and_caching_contracts(self) -> None:
        _, rec_code = _read(VIEWS_DIR / "Shared" / "LocalAudioRecorder.swift")
        assert "@Observable\n@MainActor\npublic final class LocalAudioRecorderMeterState {" in rec_code
        assert "ObservableObject" not in rec_code
        rec_class = extract_brace_block(rec_code, re.search(r"\bpublic\s+final\s+class\s+LocalAudioRecorder\b[^{]*\{", rec_code).end() - 1)
        assert "public let meterState = LocalAudioRecorderMeterState()" in rec_class
        assert "@Published public private(set) var inputLevel" not in rec_class
        assert "@Published public private(set) var elapsedSeconds" not in rec_class

        _, spoken_code = _read(VIEWS_DIR / "Review" / "Verification" / "SpokenDrillStageView.swift")
        assert "SpokenLiveRecordingMeterLeaf(" in spoken_code
        assert "recorder.meterState" in spoken_code

        _, session_code = _read(VIEWS_DIR / "Review" / "Verification" / "ReviewVerificationSessionModel.swift")
        assert "final class ClozeDraftInputStore {" in session_code
        assert "let clozeInputStore = ClozeDraftInputStore()" in session_code
        assert "@Published var clozeInputs" not in session_code
        assert "let orderedClozeBlanks: [ClozeBlank]" in session_code
        assert "let pretokenizedClozeTokens: [InlineClozeToken]" in session_code

        _, cloze_code = _read(VIEWS_DIR / "Review" / "Verification" / "ClozeDrillStageView.swift")
        for token in (
            "struct ClozePassageStimulusView: View, Equatable",
            "struct ClozeAudioStimulusView: View",
            "struct ClozeListeningSubtitleDisplayRow: Identifiable, Equatable",
            "struct ClozeListeningSubtitleList: View, Equatable",
            "struct ClozeListeningSubtitleRow: View, Equatable",
            "struct ClozeEditorInputLeaf: View",
            "struct ClozeSubmitActionLeaf: View",
            "drill.orderedClozeBlanks",
            "drill.pretokenizedClozeTokens",
        ):
            assert token in cloze_code
        assert "@ObservedObject var audioController" not in extract_brace_block(
            cloze_code, re.search(r"\bstruct\s+ClozeDrillStageView\b[^{]*\{", cloze_code).end() - 1
        )
        subtitle_leaf = extract_brace_block(
            cloze_code, re.search(r"\bstruct\s+ClozeListeningSubtitleLeaf\b[^{]*\{", cloze_code).end() - 1
        )
        assert "ClozeListeningSubtitleList(" in subtitle_leaf and ".equatable()" in subtitle_leaf
        assert "AudioPlayerFormatting.formatTime(" not in subtitle_leaf
        subtitle_list = extract_brace_block(
            cloze_code, re.search(r"\bstruct\s+ClozeListeningSubtitleList\b[^{]*\{", cloze_code).end() - 1
        )
        assert "UnobservedBox(ClozeListeningSubtitleRowCache())" in subtitle_list
        assert "ClozeListeningSubtitleRow(" in subtitle_list and ".equatable()" in subtitle_list
        subtitle_row = extract_brace_block(
            cloze_code, re.search(r"\bstruct\s+ClozeListeningSubtitleRow\b[^{]*\{", cloze_code).end() - 1
        )
        assert "AttributedString(" not in subtitle_row and "AudioPlayerFormatting.formatTime(" not in subtitle_row
        active_cue_fn = extract_method_body(session_code, r"\bfunc\s+activeTranscriptCueId\b[^{]*\{")
        assert "partitionPoint" in active_cue_fn and "cues.last" in active_cue_fn

        _, table_code = _read(VIEWS_DIR / "Review" / "Components" / "ReviewComparisonTable.swift")
        for token in ("class TextKitStack", "reusableStack", "widthCache = BoundedValueCache<"):
            assert token in table_code

        assert not (VIEWS_DIR / "Review" / "Components" / "ReviewFlatMarkdownView.swift").exists()

        _, diag_fmt_code = _read(VIEWS_DIR / "Review" / "Components" / "Explanation" / "DiagnosisFormatter.swift")
        assert "runInCache = BoundedValueCache<" in diag_fmt_code and "diagnosisCache = BoundedValueCache<" in diag_fmt_code

        _, col_code = _read(VIEWS_DIR / "Review" / "Components" / "ObjectiveReviewQuestionsColumn.swift")
        assert "final class ObjectiveReviewActionBox" in col_code and "let actionBox = ObjectiveReviewActionBox()" in col_code
        assert "hosts.surfaceController.updateActions(" in col_code
        left_ver_block = extract_brace_block(col_code, re.search(r"\bstruct\s+ObjectiveLeftPaneVersion\b[^{]*\{", col_code).end() - 1)
        assert "onlyWrong" in left_ver_block and "errorType" in left_ver_block and "dataEpoch" in left_ver_block

        _, surf_code = _read(VIEWS_DIR / "Review" / "Components" / "SourceTextSurface.swift")
        for token in (
            "final class SourceTextSurfaceActionBox",
            "let actions = SourceTextSurfaceActionBox()",
            "func updateActions(",
        ):
            assert token in surf_code
        surf_eq = extract_method_body(surf_code, r"\bstatic\s+func\s+==\s*\([^)]*Self[^)]*\)\s*->\s*Bool\s*\{")
        assert "!= nil" not in surf_eq
        assert "fallbackSurfaceController.updateActions(" in _read(VIEWS_DIR / "Review" / "Writing" / "WritingDraftPaperView.swift")[1]

        for rel, decl in (
            ("Review/Components/SourceTextSurface.swift", "struct SourceTextSurface: NSViewRepresentable, Equatable"),
            ("Review/Writing/WritingDraftPaperView.swift", "struct WritingDraftPaperView: View, Equatable"),
            ("Review/Writing/WritingBenchmarkPaperView.swift", "struct WritingBenchmarkPaperView: View, Equatable"),
            ("Review/Speaking/SpeakingUserAttemptPaneView.swift", "struct SpeakingUserAttemptPaneView: View, Equatable"),
            ("Review/Speaking/SpeakingModelAndDiagnosisPaneView.swift", "struct SpeakingModelAndDiagnosisPaneView: View, Equatable"),
        ):
            assert decl in _read(VIEWS_DIR / rel)[1], f"{rel} missing {decl}"

        for rel in (
            "Review/ListeningReviewView.swift",
            "Review/ReadingReviewView.swift",
            "Review/Components/ListeningAudioPlayerView.swift",
        ):
            assert "sortedByKeyIfNeeded(" in _read(VIEWS_DIR / rel)[1], f"{rel} missing sortedByKeyIfNeeded("

    def test_review_pane_hover_isolation_and_o1_writing_cache_keys_contracts(self) -> None:
        _, intent_code = _read(VIEWS_DIR / "DesignSystem" / "IntentReveal.swift")
        assert "public final class PaneHoverState: ObservableObject" in intent_code
        assert "public let paneHoverState = PaneHoverState()" in intent_code

        _, helpers_code = _read(VIEWS_DIR / "Review" / "ReviewHelpers.swift")
        assert "func reviewPaneHover(isSurfaceActive: Bool, hoverState: ScrollReadingFocusCoordinator.PaneHoverState)" in helpers_code
        assert "reviewPaneHover(isSurfaceActive: Bool, isHovered: Binding<Bool>)" not in helpers_code

        for rel, leaf_tok in (
            ("Review/Writing/WritingDraftPaperView.swift", "private struct WritingCollapseAllButton: View"),
            ("Review/Speaking/SpeakingUserAttemptPaneView.swift", "private struct SpeakingCollapseAllButton: View"),
            ("Review/Speaking/SpeakingModelAndDiagnosisPaneView.swift", "@ObservedObject var paneHoverState: ScrollReadingFocusCoordinator.PaneHoverState"),
        ):
            _, code = _read(VIEWS_DIR / rel)
            assert "@State private var isPaneHovered" not in code, f"{rel} must not hold pane-level @State isPaneHovered"
            assert ".reviewPaneHover(isSurfaceActive: isSurfaceActive, hoverState: readingFocusCoordinator.paneHoverState)" in code
            assert leaf_tok in code, f"{rel} missing hover observer leaf {leaf_tok}"

        _, draft_code = _read(VIEWS_DIR / "Review" / "Writing" / "WritingDraftPaperView.swift")
        draft_key = extract_brace_block(
            draft_code,
            re.search(r"\bprivate\s+struct\s+CacheKey\s*:\s*Hashable\s*\{", draft_code).end() - 1,
        )
        assert "let submissionId: Int64" in draft_key
        assert "let contentRevision: UInt64" in draft_key
        assert "WritingSentenceReview" not in draft_key

        _, bench_code = _read(VIEWS_DIR / "Review" / "Writing" / "WritingBenchmarkPaperView.swift")
        bench_key = extract_brace_block(
            bench_code,
            re.search(r"\bprivate\s+struct\s+CacheKey\s*:\s*Hashable\s*\{", bench_code).end() - 1,
        )
        assert "let submissionId: Int64" in bench_key
        assert "let contentRevision: UInt64" in bench_key
        assert "WritingReviewPayload" not in bench_key

        _, writing_review_code = _read(VIEWS_DIR / "Review" / "WritingReviewView.swift")
        assert "contentRevision: nextContentRevision()" in writing_review_code
        assert "initPayloadCache.getOrInsert(SubmissionCacheSignature(submission))" in writing_review_code

    def test_stage2_review_and_shared_observability_wiring_contracts(self) -> None:
        checks = {
            "Review/ReviewView.swift": (
                "recordScreenImpression(",
                "telemetryCoordinator.",
                "recordFunnelTransition(",
                "recordEdgeState(",
                ".environment(\\.observabilityRecorder, observabilityRecorder)",
            ),
            "Review/ReviewHelpers.swift": (
                "recordViewRender(",
                "recordNavigationLatency(",
                "recordErrorAndRecovery(",
                "recordCacheHitRate(",
                "recordPerfSample(",
            ),
            "Review/Components/ObjectiveReviewQuestionsColumn.swift": (
                "recordOptimisticUpdate(",
                "recordEdgeState(",
                "recordErrorAndRecovery(",
            ),
            "Shared/SelectionClipHostOverlay.swift": ("recordOptimisticUpdate(",),
            "Shared/ReviewSplitContainer.swift": (".environment(\\.observabilityRecorder,",),
            "Review/Verification/ReviewVerificationSessionModel.swift": (
                "startTrace(",
                "startSpan(",
                "recordOptimisticUpdate(",
                "recordEdgeState(",
                "recordErrorAndRecovery(",
            ),
            "Review/Verification/SpokenDrillStageView.swift": ("recordErrorAndRecovery(",),
            "Review/Verification/DrillClipAudioController.swift": ("recordEdgeState(",),
            "Review/ListeningReviewView.swift": ("recordEdgeState(", "recordErrorAndRecovery("),
            "Review/Components/ListeningAudioPlayerView.swift": ("onAudioRetry",),
            "Review/SpeakingReviewView.swift": ("recordEdgeState(",),
            "Review/Components/SpeakingAudioPlayerBar.swift": ("recordEdgeState(", "recordErrorAndRecovery("),
            "Review/WritingReviewView.swift": ("recordEdgeState(",),
            "Review/Components/ReviewImagePreview.swift": ("recordEdgeState(", "recordErrorAndRecovery("),
        }
        for rel, tokens in checks.items():
            _, code = _read(VIEWS_DIR / rel)
            for token in tokens:
                assert token in code, f"{rel} missing Stage 2 observability hook {token}"

class TestStage3ViewsRuntimeParityAndBenchmarks:
    @pytest.mark.requires_macos
    def test_clipped_text_matcher_exact_parity_and_speedup_and_deferred_init(self, tmp_path: Path) -> None:
        swift_code = r"""
import AppKit
import Foundation
import IELTSData
import IELTSViews

func refNormalizeForMatching(_ raw: String) -> String {
    raw.replacingOccurrences(of: "\u{00A0}", with: " ")
        .replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
        .replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
}
func refIsASCIIWordChar(_ ch: Character) -> Bool { ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_") }
func refFindWordBoundedRanges(of needle: String, in haystack: String, maxMatches: Int) -> [NSRange] {
    guard !needle.isEmpty, !haystack.isEmpty, maxMatches > 0 else { return [] }
    let checkL = needle.first.map(refIsASCIIWordChar) ?? false, checkR = needle.last.map(refIsASCIIWordChar) ?? false
    if checkL && checkR && needle.count < 3 { return [] }
    var results: [NSRange] = [], start = haystack.startIndex
    while start < haystack.endIndex && results.count < maxMatches,
          let f = haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: start..<haystack.endIndex) {
        let lOK = !checkL || f.lowerBound == haystack.startIndex || !refIsASCIIWordChar(haystack[haystack.index(before: f.lowerBound)])
        let rOK = !checkR || f.upperBound == haystack.endIndex || !refIsASCIIWordChar(haystack[f.upperBound])
        if lOK && rOK {
            let r = NSRange(f, in: haystack)
            if r.location != NSNotFound && r.length > 0 { results.append(r) }
        }
        start = f.upperBound
    }
    return results
}
func refAllClippedRanges(clippedTexts: [String], fullText: String) -> [NSRange] {
    let normFull = refNormalizeForMatching(fullText)
    return clippedTexts.flatMap { c -> [NSRange] in
        let n = refNormalizeForMatching(c.trimmingCharacters(in: .whitespacesAndNewlines))
        return n.count >= 2 ? refFindWordBoundedRanges(of: n, in: normFull, maxMatches: 3) : []
    }
}

@main
struct Stage3ViewsBenchRunner {
    @MainActor
    static func main() {
        let parityNeedles = [
            "in", "to", "a", "art", "sustainable", "eco-friendly", "don't",
            "urban\u{00A0}transit", "cafe", "naïve", "同义替换", "aba", "\"quoted\"", "rely on",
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
        for (idx, text) in parityHaystacks.enumerated() {
            let expected = refAllClippedRanges(clippedTexts: parityNeedles, fullText: text)
            let actual = parityMatcher.matchedRanges(in: text, maxMatchesPerNeedle: 3)
            guard actual == expected else {
                fputs("PARITY MISMATCH[\(idx)]: \(expected) != \(actual)\n", stderr)
                exit(2)
            }
        }

        let sharedClips = (1...200).map { "academic_collocation_\($0)" }
        let m1 = ClippedTextMatcher.shared(for: sharedClips)
        let m2 = ClippedTextMatcher.shared(for: sharedClips)
        let m3 = ClippedTextMatcher.shared(for: sharedClips.map { String($0) })
        guard m1 === m2 && m1 === m3 else {
            fputs("shared cache identity failed\n", stderr)
            exit(3)
        }

        let benchRows = (1...100).map { i in
            i % 20 == 0
                ? "Question \(i): Discuss how academic_collocation_\(i) shapes urban policy in modern cities."
                : "Question \(i): Summarize the primary reasons why coastal towns experienced rapid demographic shifts."
        }
        let clock = ContinuousClock()
        let milliseconds: (Duration) -> Double = {
            (Double($0.components.seconds) + Double($0.components.attoseconds) * 1e-18) * 1000.0
        }

        let tN = clock.now
        let naiveHits = benchRows.reduce(0) { $0 + refAllClippedRanges(clippedTexts: sharedClips, fullText: $1).count }
        let naiveMs = milliseconds(tN.duration(to: clock.now))
        let matcher = ClippedTextMatcher.shared(for: sharedClips)
        let tF = clock.now
        let fastHits = benchRows.reduce(0) { $0 + matcher.matchedRanges(in: $1, maxMatchesPerNeedle: 3).count }
        let fastMs = max(0.0001, milliseconds(tF.duration(to: clock.now)))
        guard naiveHits == fastHits && fastHits == 5 else {
            fputs("Bench hit mismatch\n", stderr)
            exit(4)
        }

        let anchorRef = ReviewOverlayAnchorRef()
        let selCoord = ReviewTextSelectionCoordinator()
        let sampleTexts = (1...40).map { "Question stem \($0) describing long-term ecological transitions across northern basins." }
        let tE = clock.now
        var eagerLen = 0
        for _ in 0..<25 {
            for t in sampleTexts {
                let p = NSMutableParagraphStyle()
                p.lineSpacing = DS.Font.lineSpacingBodyMultiline
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: DS.Font.nsBody,
                    .foregroundColor: DS.Color.nsInk,
                    .paragraphStyle: p,
                ]
                eagerLen += NSAttributedString(string: t, attributes: attrs).length
            }
        }
        let eagerInitMs = milliseconds(tE.duration(to: clock.now))

        let tD = clock.now
        var deferredKeys = 0
        for _ in 0..<25 {
            for t in sampleTexts {
                let v = ReviewSelectableTextView(
                    plainText: t,
                    clippedTexts: sharedClips,
                    overlayAnchorRef: anchorRef,
                    selectionCoordinator: selCoord,
                    onClipSelection: { _ in },
                    onClearSelection: {},
                    onLookUp: { _, _ in }
                )
                deferredKeys &+= v.contentKey.hashValue
            }
        }
        let deferredInitMs = max(0.0001, milliseconds(tD.duration(to: clock.now)))

        GeistFontRegistry.registerIfNeeded()
        let expectedFaces = [
            GeistFontRegistry.regularPostScriptName,
            GeistFontRegistry.mediumPostScriptName,
            GeistFontRegistry.semiBoldPostScriptName,
            GeistFontRegistry.boldPostScriptName,
        ]
        let resolvedFaces = expectedFaces.map { GeistFontRegistry.nsFont(postScriptName: $0, size: 14).fontName }
        guard resolvedFaces == expectedFaces else {
            fputs("Geist faces mismatch: \(resolvedFaces)\n", stderr)
            exit(5)
        }

        let cal = Calendar(identifier: .gregorian)
        let d1 = cal.date(from: DateComponents(year: 2026, month: 3, day: 5))!
        let d2 = cal.date(from: DateComponents(year: 2026, month: 11, day: 19))!
        let preparedTrend = DashboardPreparedTrendData(trendPoints: [
            SkillTrendPoint(logId: 1, practicedDate: "2026-03-05", date: d1, skill: .listening, bandScore: 6.0, testName: "T1"),
            SkillTrendPoint(logId: 2, practicedDate: "2026-03-05", date: d1, skill: .listening, bandScore: 7.0, testName: "T2"),
            SkillTrendPoint(logId: 3, practicedDate: "2026-11-19", date: d2, skill: .listening, bandScore: 7.5, testName: "T3"),
            SkillTrendPoint(logId: 4, practicedDate: "2026-11-19", date: d2, skill: .reading, bandScore: 6.5, testName: "T4"),
        ], targetBand: 6.5)
        guard preparedTrend.dailyPoints.count == 3, preparedTrend.uniqueDates.count == 2,
              preparedTrend.shortDateByTick[preparedTrend.uniqueDates[0]] == "03/05",
              preparedTrend.shortDateByTick[preparedTrend.uniqueDates[1]] == "11/19",
              preparedTrend.singlePointSkills == Set([Skill.reading])
        else {
            fputs("DashboardPreparedTrendData parity failure\n", stderr)
            exit(6)
        }

        let formatSamples: [Double] = [
            0.0, -0.0, -0.04, -0.05, 0.05, 0.25, 0.75, 5.25, 6.25, 7.25, 8.25, 6.75, -6.25, -6.75,
            6.35, 6.45, 6.55, 6.65, 9.95, -9.95, 1e13, 1e14 - 0.05, 1e14, -1e14, 1e15, -1e15,
            9.3e17, -9.3e17, 1e20, Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude,
        ] + (0...900).map { Double($0) / 100.0 }
        for v in formatSamples {
            let a = DashboardChartStyle.formatOneDecimal(v)
            let e = String(format: "%.1f", v)
            guard a == e else {
                fputs("formatOneDecimal mismatch \(v): \(a) != \(e)\n", stderr)
                exit(7)
            }
        }
        guard DashboardChartStyle.formatOneDecimal(6.25) == "6.2", DashboardChartStyle.formatOneDecimal(5.25) == "5.2",
              DashboardChartStyle.formatOneDecimal(7.25) == "7.2", DashboardChartStyle.formatOneDecimal(8.25) == "8.2",
              DashboardChartStyle.formatOneDecimal(.nan) == "0.0", DashboardChartStyle.formatOneDecimal(.infinity) == "0.0",
              DashboardChartStyle.formatOneDecimal(-.infinity) == "0.0"
        else {
            fputs("formatOneDecimal explicit guard failure\n", stderr)
            exit(8)
        }

        let out: [String: Any] = [
            "parity_checks": parityHaystacks.count, "format_one_decimal_checks": formatSamples.count,
            "naive_ms": naiveMs, "fast_ms": fastMs, "matcher_speedup_x": naiveMs / fastMs,
            "eager_init_ms": eagerInitMs, "deferred_init_ms": deferredInitMs, "deferred_init_speedup_x": eagerInitMs / deferredInitMs,
            "eager_len_guard": eagerLen, "deferred_keys_guard": deferredKeys, "geist_faces": resolvedFaces,
        ]
        print(String(decoding: try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]), as: UTF8.self))
    }
}
"""
        payload = json.loads(_compile_and_run_views_swift(tmp_path, "stage3_views_parity_bench", swift_code).strip().splitlines()[-1])
        assert payload["parity_checks"] == 9
        assert int(payload["format_one_decimal_checks"]) >= 930
        assert payload["geist_faces"] == ["Geist-Regular", "Geist-Medium", "Geist-SemiBold", "Geist-Bold"]
        assert float(payload["matcher_speedup_x"]) >= 10.0, f"ClippedTextMatcher speedup too low: {payload}"
        assert float(payload["deferred_init_speedup_x"]) >= 2.0, f"Deferred init speedup too low: {payload}"

    @pytest.mark.requires_macos
    def test_review_selectable_text_view_appkit_underline_and_skip_unchanged_ranges(self, tmp_path: Path) -> None:
        swift_code = r"""
import AppKit
import Foundation
import IELTSData
import IELTSViews

@main
struct SelectableTextViewAppKitParityRunner {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        GeistFontRegistry.registerIfNeeded()
        let anchorRef = ReviewOverlayAnchorRef(), coordinator = ReviewTextSelectionCoordinator()
        let sentence = "Researchers emphasize that sustainable urban transit lowers emissions significantly."
        let view1 = ReviewSelectableTextView(
            plainText: sentence, font: DS.Font.nsBody, color: DS.Color.nsInk, lineSpacing: DS.Font.lineSpacingBodyMultiline,
            clippedTexts: ["unrelated_term_alpha", "unrelated_term_beta"], overlayAnchorRef: anchorRef,
            selectionCoordinator: coordinator, onClipSelection: { _ in }, onClearSelection: {}, onLookUp: { _, _ in }
        )
        let resolvedAttr = view1.attributedText
        guard resolvedAttr.string == sentence else { exit(1) }
        guard let pStyle = resolvedAttr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
              abs(pStyle.lineSpacing - DS.Font.lineSpacingBodyMultiline) < 0.001 else { exit(2) }
        let unmatched = ClippedTextMatcher.shared(for: ["unrelated_term_alpha", "unrelated_term_beta"])
            .matchedRanges(in: sentence, maxMatchesPerNeedle: 3)
        guard unmatched.isEmpty else { exit(3) }

        let matched = ClippedTextMatcher.shared(for: ["unrelated_term_alpha", "sustainable urban transit"])
            .matchedRanges(in: sentence, maxMatchesPerNeedle: 3)
        guard matched.count == 1 else { exit(4) }
        guard (sentence as NSString).substring(with: matched[0]) == "sustainable urban transit" else { exit(5) }

        func makeCtx(_ texts: [String]) -> ReviewQuestionClipContext {
            ReviewQuestionClipContext(
                clippedTexts: texts,
                overlayAnchorRef: anchorRef,
                selectionCoordinator: coordinator,
                onClipSelection: { _ in },
                onQuickClip: { _ in },
                onClearSelection: {},
                onLookUp: { _, _ in }
            )
        }
        let ctxA = makeCtx(["sustainable urban transit"])
        let ctxB = makeCtx(["sustainable urban transit"])
        let ctxC = makeCtx(["different phrase"])
        guard ctxA.isStructurallyEqual(to: ctxB), !ctxA.isStructurallyEqual(to: ctxC) else { exit(6) }
        print("OK")
    }
}
"""
        stdout = _compile_and_run_views_swift(tmp_path, "stage3_selectable_appkit_parity", swift_code)
        assert stdout.strip().splitlines()[-1] == "OK"

    @pytest.mark.requires_macos
    def test_phase2_split_pane_isolation_hover_guard_and_eviction_runtime(self, tmp_path: Path) -> None:
        swift_code = r"""
import AppKit
import Combine
import Foundation
import IELTSData
import IELTSViews
import Observation
import os
import SwiftUI

@MainActor
final class SplitHarnessState: ObservableObject {
    @Published var isActive = true
    @Published var leftVer = 1
    @Published var rightVer = 1
}

@MainActor
final class BuildCounterBox {
    var leftBuilds = 0
    var rightBuilds = 0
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
            Text("Left-\(state.leftVer)").frame(maxWidth: .infinity, maxHeight: .infinity)
        } right: {
            let _ = { counter.rightBuilds += 1 }()
            Text("Right-\(state.rightVer)").frame(maxWidth: .infinity, maxHeight: .infinity)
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
        ).frame(width: 420, height: 80)
    }
}

func findFirstDescendant<T: NSView>(of type: T.Type, in view: NSView) -> T? {
    if let match = view as? T { return match }
    for sub in view.subviews {
        if let found = findFirstDescendant(of: type, in: sub) { return found }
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

        guard let splitView = findFirstDescendant(of: NSSplitView.self, in: hosting) else { exit(1) }
        guard !splitView.isHidden else { exit(2) }
        let initL = counter.leftBuilds
        let initR = counter.rightBuilds
        guard initL >= 1 && initR >= 1 else { exit(3) }

        state.rightVer = 2
        pumpMainRunLoop()
        guard counter.leftBuilds == initL && counter.rightBuilds == initR + 1 else { exit(4) }
        state.leftVer = 2
        pumpMainRunLoop()
        guard counter.leftBuilds == initL + 1 && counter.rightBuilds == initR + 1 else { exit(5) }

        let preHideL = counter.leftBuilds
        let preHideR = counter.rightBuilds
        state.isActive = false
        state.rightVer = 3
        pumpMainRunLoop()
        guard splitView.isHidden else { exit(6) }
        guard counter.leftBuilds == preHideL && counter.rightBuilds == preHideR else { exit(7) }

        state.isActive = true
        pumpMainRunLoop()
        guard !splitView.isHidden else { exit(8) }
        guard counter.leftBuilds == preHideL && counter.rightBuilds == preHideR + 1 else { exit(9) }

        let textHost = NSHostingView(
            rootView: HoverGuardHarnessView(
                anchorRef: ReviewOverlayAnchorRef(),
                coordinator: ReviewTextSelectionCoordinator()
            )
        )
        textHost.frame = NSRect(x: 0, y: 0, width: 460, height: 120)
        window.contentView = textHost
        textHost.layoutSubtreeIfNeeded()
        pumpMainRunLoop()
        guard let tv = findFirstDescendant(of: ReviewSelectableNSTextView.self, in: textHost) else { exit(10) }
        let ownedMouseMoved = {
            tv.trackingAreas.filter { $0.owner === tv && $0.options.contains(.mouseMoved) }.count
        }
        let before = ownedMouseMoved()
        guard tv.isHoverTrackingEnabled && before >= 1 else { exit(11) }
        tv.setHoverTrackingEnabled(false)
        guard !tv.isHoverTrackingEnabled && ownedMouseMoved() == before - 1 else { exit(12) }
        tv.setHoverTrackingEnabled(true)
        tv.setHoverTrackingEnabled(true)
        guard tv.isHoverTrackingEnabled && ownedMouseMoved() == before else { exit(13) }

        var evictA = 0
        var evictB = 0
        let tokA = ViewsMemoryCacheRegistry.shared.registerMainActorEvictionHandler { evictA += 1 }
        let tokB = ViewsMemoryCacheRegistry.shared.registerMainActorEvictionHandler { evictB += 1 }
        tokB.cancel()
        ViewsMemoryCacheRegistry.shared.purgeAll()
        pumpMainRunLoop()
        guard evictA == 1 && evictB == 0 else { exit(14) }
        tokA.cancel()
        ViewsMemoryCacheRegistry.shared.purgeAll()
        pumpMainRunLoop()
        guard evictA == 1 else { exit(15) }

        let lookupBox = DictionaryLookupHostBox()
        var boxPub = 0
        let storePubLock = OSAllocatedUnfairLock(initialState: 0)
        let c1 = lookupBox.objectWillChange.sink { _ in boxPub += 1 }
        func observeLookupStoreChange(_ action: () -> Void) {
            withObservationTracking {
                _ = lookupBox.store.request
            } onChange: {
                storePubLock.withLock { $0 += 1 }
            }
            action()
        }
        observeLookupStoreChange {
            lookupBox.store.trigger(term: "ubiquitous", at: CGPoint(x: 40, y: 80))
        }
        let afterTriggerPub = storePubLock.withLock { $0 }
        guard afterTriggerPub == 1 && lookupBox.store.request?.term == "ubiquitous" else { exit(16) }
        observeLookupStoreChange {
            lookupBox.store.clear()
        }
        let afterFirstClearPub = storePubLock.withLock { $0 }
        guard afterFirstClearPub == 2 && lookupBox.store.request == nil else { exit(16) }
        observeLookupStoreChange {
            lookupBox.store.clear()
        }
        let storePub = storePubLock.withLock { $0 }
        _ = c1
        guard boxPub == 0 && storePub == 2 && lookupBox.store.request == nil else { exit(16) }

        let rec = LocalAudioRecorder(autoCancelOnLifecycleLoss: false)
        let recChanged = OSAllocatedUnfairLock(initialState: false)
        let meterChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = rec.state
        } onChange: {
            recChanged.withLock { $0 = true }
        }
        withObservationTracking {
            _ = rec.meterState.inputLevel
            _ = rec.meterState.elapsedSeconds
        } onChange: {
            meterChanged.withLock { $0 = true }
        }
        let recDidChange = recChanged.withLock { $0 }
        let meterDidChange = meterChanged.withLock { $0 }
        guard !recDidChange && !meterDidChange && rec.meterState.inputLevel == 0 && rec.meterState.elapsedSeconds == 0 else { exit(17) }
        print("OK")
    }
}
"""
        stdout = _compile_and_run_views_swift(tmp_path, "phase2_perf_runtime_contracts", swift_code)
        assert stdout.strip().splitlines()[-1] == "OK"

    def test_published_on_receive_pipelines_drop_first_and_guard_state_mutations(self) -> None:
        violations: list[str] = []
        for root in (APP_DIR / "Sources" / "Views", APP_DIR / "Sources" / "App"):
            for swift_file in sorted(root.rglob("*.swift")):
                _, code = _read(swift_file)
                for match in re.finditer(r"\.onReceive\(", code):
                    start = match.end() - 1
                    depth = 0
                    idx = start
                    while idx < len(code):
                        ch = code[idx]
                        if ch == "(":
                            depth += 1
                        elif ch == ")":
                            depth -= 1
                            if depth == 0:
                                break
                        idx += 1
                    expr = code[start + 1 : idx]
                    if re.search(r"\.\$[A-Za-z_]", expr) and ".dropFirst(" not in expr:
                        violations.append(f"{swift_file.name}: .onReceive({expr.strip()})")
        assert not violations, f"Inline @Published .onReceive without .dropFirst() risks re-subscription spin: {violations}"

        _, practice_code = _read(VIEWS_DIR / "Practice" / "PracticeStudioView.swift")
        studio_match = re.search(r"\bstruct\s+PracticeStudioView\b[^{]*\{", practice_code)
        assert studio_match is not None
        studio_struct_body = extract_brace_block(practice_code, studio_match.end() - 1)
        studio_view_body = extract_method_body(studio_struct_body, r"\bpublic\s+var\s+body\s*:\s*some\s+View\s*\{")
        assert ".onChange(of: controller.currentURL)" not in studio_view_body
        assert "controller.currentURL" not in studio_view_body
        assert "loadProgress.isLoading" not in studio_view_body

        host_match = re.search(r"\bstruct\s+PracticeOfflineFallbackHost\b[^{]*\{", practice_code)
        assert host_match is not None
        host_body = extract_brace_block(practice_code, host_match.end() - 1)
        assert "init(" not in host_body
        assert "self._hasObservedLoadStart = State(initialValue:" not in host_body
        assert "@State private var hasObservedLoadStart = false" in host_body
        assert ".onReceive(" not in host_body
        assert ".onAppear {" in host_body
        assert ".onChange(of: loadProgress.isLoading)" in host_body
        assert ".onChange(of: hasURL)" in host_body
        assert "if loading { hasObservedLoadStart = true }" not in host_body
        assert "if present { hasObservedLoadStart = false }" not in host_body

        recovery_match = re.search(r"\bstruct\s+PracticeCaptureRecoveryBar\b[^{]*\{", practice_code)
        assert recovery_match is not None
        recovery_body = extract_brace_block(practice_code, recovery_match.end() - 1)
        assert "let controller: KoolearnWebController" in recovery_body
        assert "let onRouteChangedDismiss: () -> Void" in recovery_body
        assert ".onChange(of: controller.currentURL)" in recovery_body
        assert "PracticeStudioView.normalizedRouteKey(" in recovery_body

        clip_host_match = re.search(r"\bstruct\s+PracticeSelectionClipHost\b[^{]*\{", practice_code)
        assert clip_host_match is not None
        clip_host_body = extract_brace_block(practice_code, clip_host_match.end() - 1)
        assert "@StateObject private var clipHostBox = SelectionClipHostBox()" in clip_host_body
        assert "@State private var clipHostController = SelectionClipHostController()" not in clip_host_body
        assert "private static let initialPreviewSelectionClip: SelectionClipDraft? = makePreviewSelectionClip()" in clip_host_body
        assert "@State private var previewSelectionClip: SelectionClipDraft? = Self.initialPreviewSelectionClip" in clip_host_body
        assert "@State private var previewSelectionClip: SelectionClipDraft? = Self.makePreviewSelectionClip()" not in clip_host_body
        assert "clipHostBox.controller" in clip_host_body
