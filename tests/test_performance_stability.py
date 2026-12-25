from __future__ import annotations

import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any

import pytest

from conftest import (
    APP_SOURCES,
    PURIFIER_SWIFT,
    REPO_ROOT,
    VIEWS_DIR,
    extract_brace_block,
    init_db,
    line_number_at,
    open_conn,
    run_cli_raw,
)
from test_design_system_lint import strip_swift_comments_and_strings

SYNC_FORBIDDEN_DB_MUTATIONS: tuple[str, ...] = (
    "updateStudyClipNote",
    "toggleStudyClipMastered",
    "resetStudyClipProgress",
    "deleteStudyClip",
    "recordStudyClipRecall",
    "toggleQuestionGuessed",
    "updateQuestionErrorType",
    "upsertStudyClip",
)
_DB_MUTATION_CALL_RE = re.compile(r"\.\s*(" + "|".join(SYNC_FORBIDDEN_DB_MUTATIONS) + r")\s*\(")
_OFF_MAIN_ACTOR_HEADER_RE = re.compile(
    r"(?:\bTask\s*\.\s*detached\b|\.\s*performAsync\b"
    r"|\b[A-Za-z0-9_]*AsyncWriteQueue\s*\.\s*shared\s*\.\s*enqueue(?:Detached)?\s*\(\s*$"
    r"|\bnonisolated\s+(?:(?:private|fileprivate|internal|public|static)\s+)*func\b"
    r"|\bactor\s+[A-Za-z_][A-Za-z0-9_]*\b"
    r"|(?:DispatchQueue\s*\.\s*global\b|[A-Za-z_][A-Za-z0-9_]*Queue\b)[^;\n{]*\.\s*async\b)",
    re.MULTILINE,
)
_MAIN_QUEUE_ASYNC_RE = re.compile(r"(?:\bDispatchQueue\s*\.\s*main\s*\.\s*async\b|\bonComplete\s*:\s*$)")

def _enclosing_brace_headers(code: str, target_offset: int) -> list[str]:
    stack: list[int] = []
    for idx in range(target_offset):
        ch = code[idx]
        if ch == "{":
            stack.append(idx)
        elif ch == "}" and stack:
            stack.pop()
    headers: list[str] = []
    for brace_idx in stack:
        snippet = code[max(0, brace_idx - 160) : brace_idx]
        for sep in ("}", ";"):
            pos = snippet.rfind(sep)
            if pos != -1:
                snippet = snippet[pos + 1 :]
        headers.append(snippet.strip())
    return headers

def find_sync_main_thread_db_mutations(source: str, rel_path: str) -> list[str]:
    code = strip_swift_comments_and_strings(source)
    raw_lines = source.splitlines()
    violations: list[str] = []
    for match in _DB_MUTATION_CALL_RE.finditer(code):
        is_offloaded = False
        for header in reversed(_enclosing_brace_headers(code, match.start())):
            if _MAIN_QUEUE_ASYNC_RE.search(header):
                is_offloaded = False
                break
            if _OFF_MAIN_ACTOR_HEADER_RE.search(header):
                is_offloaded = True
                break
        if not is_offloaded:
            line_no = line_number_at(code, match.start())
            snippet = raw_lines[line_no - 1].strip() if 1 <= line_no <= len(raw_lines) else ""
            violations.append(f"{rel_path}:{line_no} synchronous MainActor DB mutation `.{match.group(1)}(...)` -> {snippet}")
    return violations

def strip_js_comments_and_strings(source: str) -> str:
    n, out, i = len(source), [], 0

    def emit(text: str, step: int) -> int:
        out.append(text)
        return i + step

    while i < n:
        ch = source[i]
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            while i < n and source[i] != "\n":
                i = emit(" ", 1)
        elif ch == "/" and i + 1 < n and source[i + 1] == "*":
            i = emit("  ", 2)
            while i < n:
                if source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    i = emit("  ", 2)
                    break
                i = emit("\n" if source[i] == "\n" else " ", 1)
        elif ch in {"'", '"', "`"}:
            q = ch
            i = emit(q, 1)
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    i = emit(" " + ("\n" if source[i + 1] == "\n" else " "), 2)
                elif source[i] == q:
                    i = emit(q, 1)
                    break
                else:
                    i = emit("\n" if source[i] == "\n" else " ", 1)
        else:
            i = emit(ch, 1)
    return "".join(out)

def build_stress_sqlite_db(db_path: Path) -> dict[str, int]:
    init_db(db_path, timeout=15.0)
    with open_conn(db_path) as conn:
        error_types = ("lost_track", "distractor", "spelling_form", "single_miss", "locator_miss", "paraphrase_miss")
        writing_essay = (
            "The charts compare household appliance ownership and weekly housework hours from 1920 to 2019. "
            "Overall, adoption of refrigerators and vacuum cleaners rose rapidly while domestic chores declined sharply. "
            "In 1920, washing machines stood at 40 percent before climbing steadily to 75 percent by 2019."
        )
        writing_review_json = json.dumps({
            "overall_verdict": "Clear overview with accurate trend comparisons.",
            "criteria": [
                {"code": "TA", "score": 6.5, "summary": "Covers main trends accurately."},
                {"code": "CC", "score": 6.5, "summary": "Logical paragraph progression."},
                {"code": "LR", "score": 6.0, "summary": "Good range of trend verbs."},
                {"code": "GRA", "score": 6.0, "summary": "Mostly accurate complex sentences."},
            ],
            "paragraphs": [{
                "index": 1,
                "role": "overview",
                "original": writing_essay,
                "diagnosis": "Replace informal phrasing with precise academic collocations.",
                "inline_fixes": [],
                "revised": writing_essay,
                "upgraded": "The two line graphs illustrate the proportion of households owning three appliances.",
                "upgrade_highlights": ["proportion of households"],
            }],
            "model_essay": ["The two line graphs compare the proportion of households owning three electrical appliances."],
            "clippable_phrases": [],
            "next_rules": [{"title": "Agreement", "detail": "Check subject-verb agreement in complex clauses."}],
        }, ensure_ascii=False)
        speaking_review_json = json.dumps({
            "overall_verdict": "Fluent delivery with minor tense slips in Part 3.",
            "criteria": [
                {"code": "FC", "score": 7, "summary": "Fluent delivery."},
                {"code": "LR", "score": 7, "summary": "Appropriate vocabulary."},
                {"code": "GRA", "score": 6, "summary": "Minor tense slips."},
                {"code": "P", "score": 6, "summary": "Clear pronunciation."},
            ],
            "next_rules": [{"title": "Collocations", "detail": "Upgrade study phrases."}],
        }, ensure_ascii=False)
        speaking_turn_json = json.dumps({
            "verdict": "自然流畅；可将 study notes 升档为 consolidated revision notes。",
            "inline_fixes": [],
            "upgraded_transcript": "I rely on consolidated revision notes to review academic passages efficiently.",
            "upgrade_highlights": ["consolidated revision notes"],
            "clippable_phrases": [],
        }, ensure_ascii=False)

        for idx in range(1, 11):
            t_num = 1 if idx % 2 == 1 else 2
            t_name = f"剑16 Test {(idx - 1) % 4 + 1} Task {t_num}"
            conn.execute(
                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, "
                "duration_sec, status, tr_score, cc_score, lr_score, gra_score, "
                "review_json, capture_fingerprint) "
                "VALUES (?, ?, ?, ?, ?, ?, 1200, 'graded', 6, 7, 6, 6, ?, ?);",
                (
                    f"2026-10-{idx:02d}", f"task{t_num}", t_name,
                    "Summarize the information by selecting and reporting the main features.",
                    writing_essay, 186 + idx, writing_review_json, f"stress-writing-{idx}"
                ),
            )

        for idx in range(1, 11):
            day, crit, title = f"2026-10-{10 + idx:02d}", 6 + (idx % 3), f"话题演练 #{idx} / Technology & Work"
            sess_id = int(conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, status, fc_score, "
                "lr_score, gra_score, p_score, review_json) "
                "VALUES (?, ?, 'graded', ?, ?, 6, 6, ?);",
                (day, title, crit, crit, speaking_review_json),
            ).lastrowid)
            conn.executemany(
                "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript, "
                "analysis_json) VALUES (?, ?, 1, ?, ?, ?);",
                [(
                    sess_id,
                    p,
                    f"Part {p} prompt for session {idx}",
                    f"I rely on structured study notes to review academic passages efficiently in session {idx}.",
                    speaking_turn_json,
                ) for p in (1, 2, 3)],
            )

        sample_blocks = json.dumps(
            [{
                "id": f"p{b}",
                "label": chr(64 + b),
                "text": f"Paragraph {chr(64 + b)} examines sustainable urban transit networks and commuter habits.",
            } for b in range(1, 5)],
            ensure_ascii=False,
        )
        sample_groups = json.dumps(
            [{
                "index": 0,
                "title": "Questions 1–10",
                "instructions": "Complete the notes below. Write ONE WORD ONLY.",
                "question_numbers": list(range(1, 11)),
            }],
            ensure_ascii=False,
        )
        q_rows: list[tuple[Any, ...]] = []
        m_rows: list[tuple[Any, ...]] = []
        for idx in range(1, 41):
            skill = "listening" if idx <= 20 else "reading"
            s_idx = idx if idx <= 20 else idx - 20
            part_no = (s_idx % 4) + 1 if skill == "listening" else (s_idx % 3) + 1
            test_name = f"剑{15 + (s_idx % 5)} Test {(s_idx % 4) + 1} {'Part' if skill == 'listening' else 'Passage'} {part_no}"
            practiced_date = f"2026-{11 if idx <= 30 else 12:02d}-{idx if idx <= 30 else idx - 30:02d}"
            log_id = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, "
                "band_score, capture_fingerprint) VALUES (?, ?, ?, ?, ?, ?);",
                (practiced_date, skill, test_name, 26 + (idx % 12), 6.0 + (idx % 4) * 0.5, f"stress-{skill}-{idx}"),
            ).lastrowid)
            if idx <= 20:
                m_rows.append((log_id, part_no, f"Material Title for {test_name}", sample_blocks, sample_groups))
            for q in range(1, 51):
                is_ok = 1 if (q % 4 != 0) else 0
                err = "" if is_ok else error_types[(idx + q) % len(error_types)]
                q_part = ((q - 1) % (4 if skill == "listening" else 3)) + 1
                q_rows.append((
                    log_id, q, q_part, "gap_fill" if q % 2 == 0 else "mcq",
                    f"Question {q} stem regarding urban transit policy.",
                    f"ans{q}" if is_ok else f"wrong{q}", f"ans{q}", is_ok, 1 if (is_ok and q % 11 == 0) else 0,
                    err, err, "" if is_ok else f"Missed key paraphrase near item {q}.", 0,
                    '{"block_id":"p1","quote":"sustainable urban transit networks"}',
                ))

        conn.executemany(
            "INSERT INTO question_items (log_id, q_num, part, question_type, question_text, user_answer, "
            "correct_answer, is_correct, is_guessed, auto_error_type, agy_error_type, agy_diagnosis, group_index, "
            "evidence_anchor_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
            q_rows,
        )
        conn.executemany(
            "INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json) VALUES (?, ?, ?, ?, ?);",
            m_rows,
        )

        skills = ("listening", "reading", "writing", "speaking")
        clip_rows = []
        for idx in range(1, 501):
            term = f"collocation_{idx:03d}"
            sentence = f"Researchers emphasize that {term} significantly improves empirical accuracy in study {idx}."
            hs = sentence.index(term)
            clip_rows.append((
                term, sentence, hs, hs + len(term), f"Usage note for {term}" if idx % 3 == 0 else "",
                f"学术搭配 #{idx}（用于高频替换与精准表达）", skills[idx % 4],
                f"剑{15 + (idx % 5)} Test {(idx % 4) + 1} Passage {(idx % 3) + 1}",
                f"https://ielts.koolearn.com/practice/{idx}", 1 if idx % 5 == 0 else 0, idx % 3,
            ))
        conn.executemany(
            "INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, note, "
            "meaning, skill, source_test, source_url, is_mastered, recall_streak) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
            clip_rows,
        )

        conn.commit()
        assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []
        return {
            t: int(conn.execute(f"SELECT COUNT(*) FROM {t};").fetchone()[0])
            for t in (
                "practice_logs", "question_items", "practice_materials", "writing_submissions",
                "speaking_sessions", "speaking_turns", "study_clips",
            )
        }

class TestPerformanceStressFixtureBuilder:
    def test_sync_main_thread_mutation_analyzer_catches_sync_and_allows_offload(self) -> None:
        sample = """
        struct BadAndGoodView: View {
            func badSync() {
                _ = try? databaseManager.updateStudyClipNote(id: 1, note: "x")
            }
            func badMainActorTask() {
                Task { _ = try? databaseManager.deleteStudyClip(id: 1) }
            }
            func goodDetached() {
                Task.detached(priority: .userInitiated) {
                    _ = try? db.toggleQuestionGuessed(itemId: 1, isGuessed: true)
                }
            }
            func goodPerformAsync() {
                Task {
                    _ = try? await db.performAsync { manager in try manager.upsertStudyClip(draft: d) }
                }
            }
            nonisolated static func goodNonisolated(db: DatabaseManager) throws {
                _ = try db.recordStudyClipRecall(id: 1, remembered: true)
            }
            func badBackOnMainQueue() {
                Task.detached {
                    DispatchQueue.main.async { _ = try? db.resetStudyClipProgress(id: 1) }
                }
            }
        }
        """
        violations = find_sync_main_thread_db_mutations(sample, "SampleView.swift")
        assert len(violations) == 3, "\n".join(violations)
        assert "updateStudyClipNote" in violations[0]
        assert "deleteStudyClip" in violations[1]
        assert "resetStudyClipProgress" in violations[2]

    def test_stress_sqlite_fixture_builds_cleanly_without_touching_prod_db(self, tmp_path: Path) -> None:
        prod_db = REPO_ROOT / "data" / "ielts.db"
        prod_sha_before = hashlib.sha256(prod_db.read_bytes()).hexdigest() if prod_db.is_file() else None
        counts = build_stress_sqlite_db(tmp_path / "stress_ielts.db")
        assert counts == {
            "practice_logs": 40, "question_items": 2000, "study_clips": 500, "writing_submissions": 10,
            "speaking_sessions": 10, "speaking_turns": 30, "practice_materials": 20,
        }
        if prod_sha_before is not None:
            assert hashlib.sha256(prod_db.read_bytes()).hexdigest() == prod_sha_before

class TestPhase2StaticPerformanceContracts:
    def test_views_have_zero_synchronous_main_thread_db_mutations(self) -> None:
        all_violations = [
            v
            for swift_file in sorted(VIEWS_DIR.rglob("*.swift"))
            for v in find_sync_main_thread_db_mutations(swift_file.read_text(encoding="utf-8"), str(swift_file.relative_to(REPO_ROOT)))
        ]
        assert not all_violations, "Found synchronous MainActor SQLite mutations:\n" + "\n".join(all_violations)

    def test_koolearn_webview_has_crash_recovery_weak_handler_and_isolated_progress(self) -> None:
        code = strip_swift_comments_and_strings((APP_SOURCES / "Web" / "KoolearnWebView.swift").read_text(encoding="utf-8"))
        for pat in (
            r"\bfunc\s+webViewWebContentProcessDidTerminate\s*\(",
            r"\bWKScriptMessageHandler\b",
            r"\bweak\s+var\b",
            r"\bremove(?:All)?ScriptMessageHandlers?\b",
            r"\bclass\s+[A-Za-z0-9_]*ProgressState\b",
        ):
            assert re.search(pat, code)
        assert not re.search(r"userContentController\s*\.\s*add\s*\(\s*self\s*,", code)

        ctrl_match = re.search(r"\bclass\s+KoolearnWebController\b[^{]*\{", code)
        assert ctrl_match is not None
        assert not re.search(r"@Published[^\n]*\bvar\s+estimatedProgress\b", extract_brace_block(code, ctrl_match.end() - 1))

    def test_writing_draft_paper_caches_inline_diffs_and_avoids_per_row_geometry_reader(self) -> None:
        for path in (
            VIEWS_DIR / "Review" / "Writing" / "WritingDraftPaperView.swift",
            VIEWS_DIR / "Review" / "Components" / "ReviewSentenceRow.swift",
        ):
            code = strip_swift_comments_and_strings(path.read_text(encoding="utf-8"))
            for m in re.finditer(r"\bstruct\s+[A-Za-z0-9_]*SentenceRow[A-Za-z0-9_]*\b[^{]*\{", code):
                assert "GeometryReader" not in extract_brace_block(code, m.end() - 1)
            for m in re.finditer(r"\bvar\s+body\s*:\s*some\s+View\s*\{", code):
                body = extract_brace_block(code, m.end() - 1)
                assert "WritingInlineDiffBuilder.attributedSentence" not in body
                assert "ReviewInlineDiffBuilder.nsInlineDiff" not in body

    def test_review_hot_paths_have_no_uncached_regex_compilation(self) -> None:
        for rel in ("app/Sources/Views/Review/ReviewHelpers.swift", "app/Sources/Views/Review/Components/SourceTextSurface.swift"):
            code = strip_swift_comments_and_strings((REPO_ROOT / rel).read_text(encoding="utf-8"))
            lines = code.splitlines()
            em = re.search(r"\bfunc\s+highlightedExcerpt\b[^{]*\{", code)
            if em is not None:
                assert "NSRegularExpression(" not in extract_brace_block(code, em.end() - 1)
            for m in re.finditer(r"\bNSRegularExpression\s*\(", code):
                line_no = line_number_at(code, m.start())
                combined = "\n".join(lines[max(0, line_no - 4) : line_no]) + "\n" + "\n".join(_enclosing_brace_headers(code, m.start()))
                assert re.search(r"\bstatic\s+let\b|(?:RegexCache|regexCache|NSCache)", combined), (
                    f"{rel}:{line_no} constructs uncached NSRegularExpression on hot path"
                )

    def test_koolearn_capture_bridge_avoids_reflow_storms_and_deduplicates_ipc(self) -> None:
        code = strip_js_comments_and_strings((APP_SOURCES / "Web" / "KoolearnCaptureBridge.js").read_text(encoding="utf-8"))
        assert len(re.findall(r"\.\s*innerText\b", code)) <= 3
        assert "MutationObserver" in code
        assert "clearTimeout" in code
        assert "setTimeout" in code
        assert re.search(r"\b(?:visibilityState|hidden)\b", code)
        assert re.search(r"(?:fingerprint|hash|lastSent|lastSnapshot|lastPayload|dedup)", code, re.IGNORECASE)

    def test_database_manager_uses_prepared_statement_cache_wal_and_indexes(self) -> None:
        source = (APP_SOURCES / "Data" / "DatabaseManager.swift").read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(source)
        for token in ("sqlite3_reset", "sqlite3_clear_bindings", "deinit", "sqlite3_finalize"):
            assert token in code
        deinit_bodies = [extract_brace_block(code, m.end() - 1) for m in re.finditer(r"\bdeinit\s*\{", code)]
        assert any(any(k in body or k in body.lower() for k in (
            "sqlite3_finalize",
            "finalize",
            "close()",
            "clearStatementCache",
        )) for body in deinit_bodies)

        close_bodies = [extract_brace_block(code, m.end() - 1) for m in re.finditer(r"\bfunc\s+close\s*\(\s*\)\s*\{", code)]
        if close_bodies:
            assert any(
                (cp := b.find("clearStatementCache") if "clearStatementCache" in b else b.find("sqlite3_finalize")) != -1
                and (cl := b.find("sqlite3_close")) != -1 and cp < cl
                for b in close_bodies
            )
        for pragma in (
            "journal_mode", "synchronous", "temp_store", "cache_size", "mmap_size", "foreign_keys", "busy_timeout",
            "data_version"
        ):
            assert re.search(rf"PRAGMA\s+{pragma}\b", source, re.IGNORECASE), f"Missing PRAGMA {pragma}"
        assert len(re.findall(r"CREATE\s+(?:UNIQUE\s+)?INDEX\s+IF\s+NOT\s+EXISTS", source, re.IGNORECASE)) >= 10

    def test_shell_dashboard_and_reicon_perf_hardening(self) -> None:
        ctrl_code = strip_swift_comments_and_strings((APP_SOURCES / "App" / "WorkbenchController.swift").read_text(encoding="utf-8"))
        assert "WorkbenchToastStore" in ctrl_code and "WorkbenchDashboardStore" in ctrl_code
        charts_src = (VIEWS_DIR / "Dashboard" / "DashboardCharts.swift").read_text(encoding="utf-8")
        assert "DashboardPreparedModel" in strip_swift_comments_and_strings(charts_src)
        reicon_code = strip_swift_comments_and_strings((VIEWS_DIR / "DesignSystem" / "Reicon.swift").read_text(encoding="utf-8"))
        assert re.search(r"scaledCGPath|scaledPathCache|ScaledPathKey", reicon_code)

    def test_koolearn_purifier_title_num_placeholder_no_phantom_bar(self) -> None:
        purifier_src = (APP_SOURCES / "Web" / "KoolearnPurifier.swift").read_text(encoding="utf-8")
        place = re.search(r'html\.ielts-wb-pure\s+\[class\*="style_title-num-place__"\]\s*\{([^}]*)\}', purifier_src, re.DOTALL)
        assert place is not None
        p_body = place.group(1)
        assert re.search(r"background\s*:\s*transparent\s*!important", p_body)
        assert re.search(r"box-shadow\s*:\s*none\s*!important", p_body)
        assert "display: none" not in p_body and "height: 0" not in p_body

        bar = re.search(
            r'html\.ielts-wb-pure\s+\[class\*="style_title-num-place__"\]\s*>\s*\[class\*="style_title-num__"\]\s*\{([^}]*)\}',
            purifier_src,
            re.DOTALL,
        )
        assert bar is not None
        assert re.search(r"position\s*:\s*fixed\s*!important", bar.group(1))
        assert re.search(r"bottom\s*:\s*0\s*!important", bar.group(1))

    def test_koolearn_purifier_consolidated_selectors_mutation_collapse_and_load_dedup(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None, "node executable not found"
        src = PURIFIER_SWIFT.read_text(encoding="utf-8")
        obs_fn = src.index("public static func makeObserverUserScript(initiallyEnabled: Bool) -> WKUserScript {")
        os_ = src.index('#"""\n', obs_fn) + len('#"""\n')
        observer_js = src[os_ : src.index('\n        """#', os_)].replace("__INITIAL_ENABLED__", "true")

        probe_js = r"""
const vm = require("vm");
const observerSource = process.argv[1];

function matchCompound(el, compound) {
  let rest = compound.trim();
  if (!rest || !el || el.nodeType !== 1) return false;
  const tag = rest.match(/^([a-zA-Z0-9]+)/);
  if (tag) {
    if (el.tagName !== tag[1].toUpperCase()) return false;
    rest = rest.slice(tag[0].length);
  }
  while (rest.length > 0) {
    let m;
    if ((m = rest.match(/^#([a-zA-Z0-9_-]+)/))) {
      if (el.id !== m[1]) return false;
    } else if ((m = rest.match(/^\.([a-zA-Z0-9_-]+)/))) {
      if (!(el.className || "").split(/\s+/).includes(m[1])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\*=["']([^"']*)["']\]/))) {
      if (!String(el.getAttribute(m[1]) || "").includes(m[2])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\^=["']([^"']*)["']\]/))) {
      if (!String(el.getAttribute(m[1]) || "").startsWith(m[2])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)=["']([^"']*)["']\]/))) {
      if (String(el.getAttribute(m[1]) || "") !== m[2]) return false;
    } else if ((m = rest.match(/^:not\(([^)]+)\)/))) {
      if (matchCompound(el, m[1])) return false;
    } else {
      return false;
    }
    rest = rest.slice(m[0].length);
  }
  return true;
}

function tokenizeComplex(sel) {
  const tokens = [];
  const s = sel.trim();
  let i = 0;
  while (i < s.length) {
    if (/\s/.test(s[i])) {
      while (i < s.length && /\s/.test(s[i])) i += 1;
      if (i < s.length && ">~+".includes(s[i])) {
        tokens.push(s[i++]);
        while (i < s.length && /\s/.test(s[i])) i += 1;
      } else if (tokens.length > 0) {
        tokens.push(" ");
      }
      continue;
    }
    if (">~+".includes(s[i])) {
      tokens.push(s[i++]);
      while (i < s.length && /\s/.test(s[i])) i += 1;
      continue;
    }
    const start = i;
    let br = 0;
    let pa = 0;
    while (i < s.length) {
      const ch = s[i];
      if (ch === "[") br++;
      else if (ch === "]") br = Math.max(0, br - 1);
      else if (ch === "(") pa++;
      else if (ch === ")") pa = Math.max(0, pa - 1);
      else if (br === 0 && pa === 0 && (/\s/.test(ch) || ">~+".includes(ch))) break;
      i++;
    }
    tokens.push(s.slice(start, i));
  }
  return tokens;
}

function matchComplex(el, sel) {
  const tokens = tokenizeComplex(sel);
  if (!tokens.length) return false;
  function matchAt(node, idx) {
    if (!node || !matchCompound(node, tokens[idx])) return false;
    if (idx === 0) return true;
    const comb = tokens[idx - 1];
    if (comb === ">") return matchAt(node.parentElement, idx - 2);
    if (comb === " ") {
      for (let c = node.parentElement; c; c = c.parentElement) {
        if (matchAt(c, idx - 2)) return true;
      }
      return false;
    }
    if (comb === "~") {
      const p = node.parentElement;
      if (!p) return false;
      for (let k = p.children.indexOf(node) - 1; k >= 0; k--) {
        if (matchAt(p.children[k], idx - 2)) return true;
      }
    }
    return false;
  }
  return matchAt(el, tokens.length - 1);
}

function matchesSelectorList(el, list) {
  return String(list)
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean)
    .some((s) => matchComplex(el, s));
}

function createHarness({ pathname, readyState = "interactive", visibilityState = "visible", withBody = true }) {
  const counters = { bodyQsa: 0, totalQsa: 0, closest: 0 };
  const makeEl = (tagName, { id = "", className = "", text = "", attrs = {}, onClick = null } = {}) => {
    const el = {
      nodeType: 1,
      tagName: tagName.toUpperCase(),
      id,
      className,
      _text: text,
      children: [],
      parentElement: null,
      isConnected: true,
      attributes: { ...attrs },
      get childElementCount() { return this.children.length; },
      get textContent() {
        if (this.children.length === 0) return this._text;
        return this._text + this.children.map((c) => c.textContent).join("");
      },
      getAttribute(k) {
        if (k === "class") return this.className;
        if (k === "id") return this.id;
        return k in this.attributes ? this.attributes[k] : null;
      },
      setAttribute(k, v) { this.attributes[k] = String(v); },
      removeAttribute(k) { delete this.attributes[k]; },
      hasAttribute(k) { return k in this.attributes; },
      appendChild(child) {
        child.parentElement = this;
        this.children.push(child);
        return child;
      },
      click() { if (onClick) onClick(); },
      matches(sel) { return matchesSelectorList(this, sel); },
      closest(sel) {
        counters.closest += 1;
        for (let cur = this; cur; cur = cur.parentElement) {
          if (matchesSelectorList(cur, sel)) return cur;
        }
        return null;
      },
      querySelectorAll(sel) {
        counters.totalQsa += 1;
        if (this.tagName === "BODY") counters.bodyQsa += 1;
        const out = [];
        (function walk(node) {
          for (const ch of node.children) {
            if (matchesSelectorList(ch, sel)) out.push(ch);
            walk(ch);
          }
        })(this);
        return out;
      },
      querySelector(sel) {
        const out = [];
        (function walk(node) {
          for (const ch of node.children) {
            if (out.length) return;
            if (matchesSelectorList(ch, sel)) { out.push(ch); return; }
            walk(ch);
          }
        })(this);
        return out[0] || null;
      },
    };
    return el;
  };

  const body = withBody ? makeEl("body") : null;
  const docEl = {
    classList: {
      _s: new Set(["ielts-wb-pure"]),
      toggle(c, f) { f ? this._s.add(c) : this._s.delete(c); },
      contains(c) { return this._s.has(c); },
    },
  };
  const winListeners = {};
  const docListeners = {};
  let nextTimerId = 1;
  const timers = new Map();
  let subscriberCb = null;
  const loc = {
    href: `https://liuxue.koolearn.com${pathname}`,
    hostname: "liuxue.koolearn.com",
    pathname,
  };
  const doc = {
    readyState,
    visibilityState,
    documentElement: docEl,
    body,
    addEventListener(ev, fn) { (docListeners[ev] ||= []).push(fn); },
  };
  const sandbox = {
    URL,
    console,
    performance: { now: () => 10 },
    setTimeout(fn, delay) {
      const id = nextTimerId++;
      timers.set(id, { fn, delay });
      return id;
    },
    clearTimeout(id) { timers.delete(id); },
    location: loc,
    document: doc,
    __ieltsWorkbenchDomObserver: {
      subscribeBodySubtree(_id, cb) { subscriberCb = cb; },
      unsubscribeBodySubtree() { subscriberCb = null; },
    },
    addEventListener(ev, fn) { (winListeners[ev] ||= []).push(fn); },
  };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  vm.createContext(sandbox);

  return {
    makeEl,
    body,
    doc,
    loc,
    counters,
    sandbox,
    run() { vm.runInContext(observerSource, sandbox); },
    fireWin(ev) { for (const fn of winListeners[ev] || []) fn(); },
    fireDoc(ev) { for (const fn of docListeners[ev] || []) fn(); },
    flushTimers() {
      const pending = Array.from(timers.entries());
      timers.clear();
      for (const [, t] of pending) t.fn();
    },
    mutate(addedNodes) { if (subscriberCb) subscriberCb([{ addedNodes }]); },
  };
}

// 1. Catalog route: <= 2 body QSA calls per scan; window.load re-scans for post-hydration swipers
const catalog = createHarness({ pathname: "/ielts/practice/" });
const catalogNext = catalog.body.appendChild(catalog.makeEl("div", { id: "__next" }));
catalogNext.appendChild(catalog.makeEl("a", { className: "style_vip-btn__1", text: "开通VIP" }));
const lateSwiper = catalogNext.appendChild(catalog.makeEl("div", { className: "swiper style_banner__1" }));
let lateSwiperStopped = false;
catalog.run();
const catalogAfterInit = {
  bodyQsa: catalog.counters.bodyQsa,
  fullScans: catalog.sandbox.__ieltsWbPurifierStats.fullScans,
};
lateSwiper.swiper = { autoplay: { running: true, stop() { lateSwiperStopped = true; this.running = false; } } };
catalog.fireWin("load");
const catalogAfterLoad = {
  bodyQsa: catalog.counters.bodyQsa,
  fullScans: catalog.sandbox.__ieltsWbPurifierStats.fullScans,
  lateSwiperStopped,
};

// 2. Non-catalog non-lyric route: <= 3 body QSA calls, ordering, multi-rule, collapse on 64 mutations
const nonCatalog = createHarness({ pathname: "/ielts/read/result" });
const nextRoot = nonCatalog.body.appendChild(nonCatalog.makeEl("div", { id: "__next" }));
const navLi = nextRoot
  .appendChild(nonCatalog.makeEl("div", { className: "style_nav-menu-wrap__1" }))
  .appendChild(nonCatalog.makeEl("li"));
navLi.appendChild(nonCatalog.makeEl("a", { className: "style_nav-label__1", text: "课程" }));
const upsellBtn = nextRoot.appendChild(nonCatalog.makeEl("button", { className: "style_vip-btn__1", text: "开通VIP" }));
const protectedBtn = nextRoot
  .appendChild(nonCatalog.makeEl("div", { className: "style_answer-footer__1" }))
  .appendChild(nonCatalog.makeEl("button", { text: "立即领取" }));
const vipAnswerCon = nextRoot.appendChild(nonCatalog.makeEl("div", { className: "style_answer-con__1" }));
const vipAnalysis = vipAnswerCon.appendChild(nonCatalog.makeEl("div", { className: "style_analysis__1" }));
vipAnalysis.appendChild(nonCatalog.makeEl("span", { className: "style_vip-mark__1", text: "VIP" }));
const okAnswerCon = nextRoot.appendChild(nonCatalog.makeEl("div", { className: "style_answer-con__2" }));
okAnswerCon.appendChild(nonCatalog.makeEl("div", { className: "style_answer-list__1" }));
const resultLeft = nextRoot.appendChild(nonCatalog.makeEl("div", { className: "result-left" }));
const appTool = nextRoot
  .appendChild(nonCatalog.makeEl("div", { className: "style_top-bar__1" }))
  .appendChild(nonCatalog.makeEl("div", { className: "style_tools__1" }))
  .appendChild(nonCatalog.makeEl("div", { text: "下载App" }));
const freshTipMulti = nextRoot.appendChild(
  nonCatalog.makeEl("div", { className: "style_nav-item-tip__1 style_vip-label__1", text: "更新至10月" })
);
let myTabClicks = 0;
const answerWarp = nextRoot.appendChild(nonCatalog.makeEl("div", { className: "style_answer-warp__1" }));
const vipTab = answerWarp.appendChild(
  nonCatalog.makeEl("div", { className: "style_answer-frame-nav__1 style_active__1", text: "高分范文" })
);
answerWarp.appendChild(
  nonCatalog.makeEl("div", {
    className: "style_answer-frame-nav__2",
    text: "我的作答",
    onClick: () => { myTabClicks += 1; },
  })
);
const lateAnswerCon = nextRoot.appendChild(nonCatalog.makeEl("div", { className: "style_answer-con__late" }));
const lateAnalysis = lateAnswerCon.appendChild(nonCatalog.makeEl("div", { className: "style_analysis__late" }));

nonCatalog.run();
nonCatalog.flushTimers();
const nonCatalogInit = {
  bodyQsa: nonCatalog.counters.bodyQsa,
  fullScans: nonCatalog.sandbox.__ieltsWbPurifierStats.fullScans,
};
nonCatalog.fireWin("load");
const nonCatalogAfterLoad = {
  bodyQsa: nonCatalog.counters.bodyQsa,
  fullScans: nonCatalog.sandbox.__ieltsWbPurifierStats.fullScans,
};
const tagging = {
  navLi: navLi.getAttribute("data-ielts-wb-clutter"),
  upsellBtn: upsellBtn.getAttribute("data-ielts-wb-clutter"),
  protectedBtn: protectedBtn.getAttribute("data-ielts-wb-clutter"),
  vipAnalysis: vipAnalysis.getAttribute("data-ielts-wb-clutter"),
  vipAnswerCon: vipAnswerCon.getAttribute("data-ielts-wb-clutter"),
  okAnswerCon: okAnswerCon.getAttribute("data-ielts-wb-clutter"),
  resultLeftEmpty: resultLeft.getAttribute("data-ielts-wb-empty-left"),
  appTool: appTool.getAttribute("data-ielts-wb-clutter"),
  freshTipMulti: freshTipMulti.getAttribute("data-ielts-wb-clutter"),
  vipTab: vipTab.getAttribute("data-ielts-wb-clutter"),
  myTabClicks,
};

// 64 sibling mutations collapse to 1 full scan + short-circuit subsequent callbacks
nonCatalog.counters.bodyQsa = 0;
nonCatalog.counters.totalQsa = 0;
nonCatalog.counters.closest = 0;
const siblings = Array.from({ length: 64 }, (_, i) =>
  nextRoot.appendChild(nonCatalog.makeEl("div", { className: `card_${i}` }))
);
nonCatalog.mutate(siblings);
const closestAfterCollapse = nonCatalog.counters.closest;
const extraNodes = Array.from({ length: 10 }, (_, i) =>
  nextRoot.appendChild(nonCatalog.makeEl("div", { className: `extra_${i}` }))
);
nonCatalog.mutate(extraNodes);
const closestAfterShortCircuit = nonCatalog.counters.closest;
nonCatalog.flushTimers();
const burstStats = {
  bodyQsa: nonCatalog.counters.bodyQsa,
  totalQsa: nonCatalog.counters.totalQsa,
  fullScans: nonCatalog.sandbox.__ieltsWbPurifierStats.fullScans,
  incrementalScans: nonCatalog.sandbox.__ieltsWbPurifierStats.incrementalScans,
  lastRootCount: nonCatalog.sandbox.__ieltsWbPurifierStats.lastRootCount,
  closestAfterCollapse,
  closestDeltaOnShortCircuit: closestAfterShortCircuit - closestAfterCollapse,
};

// Incremental scan (< 10 roots) with ancestor deduplication & late analysis->answer-con ordering
const incParent = nextRoot.appendChild(nonCatalog.makeEl("div", { className: "inc_parent" }));
const incChild = incParent.appendChild(nonCatalog.makeEl("div", { className: "inc_child" }));
const lateMark = lateAnalysis.appendChild(nonCatalog.makeEl("span", { className: "style_vip-mark__late" }));
nonCatalog.mutate([incParent, incChild, lateMark]);
nonCatalog.flushTimers();
const incrementalResult = {
  incrementalScans: nonCatalog.sandbox.__ieltsWbPurifierStats.incrementalScans,
  lastRootCount: nonCatalog.sandbox.__ieltsWbPurifierStats.lastRootCount,
  lateAnalysisClutter: lateAnalysis.getAttribute("data-ielts-wb-clutter"),
  lateAnswerConClutter: lateAnswerCon.getAttribute("data-ielts-wb-clutter"),
};

// 3. Lyric route: <= 4 body QSA calls, lyric collect tagged, play protected
const lyric = createHarness({ pathname: "/ielts/listen/lyric" });
const lyricWrap = lyric.body
  .appendChild(lyric.makeEl("div", { id: "__next" }))
  .appendChild(lyric.makeEl("div", { className: "lyric-wrap" }));
const collectBtn = lyricWrap.appendChild(lyric.makeEl("button", { className: "collect-btn", text: "收藏" }));
const playBtn = lyricWrap.appendChild(lyric.makeEl("button", { className: "play-btn", text: "播放" }));
lyric.run();
const lyricResult = {
  bodyQsa: lyric.counters.bodyQsa,
  collectClutter: collectBtn.getAttribute("data-ielts-wb-clutter"),
  playClutter: playBtn.getAttribute("data-ielts-wb-clutter"),
};

// 4. rescanOnReady edge cases: hidden at init, missing body at init, route change before load
const hiddenCase = createHarness({ pathname: "/ielts/read/result", visibilityState: "hidden" });
hiddenCase.run();
const hiddenBeforeLoad = hiddenCase.sandbox.__ieltsWbPurifierStats.fullScans;
hiddenCase.doc.visibilityState = "visible";
hiddenCase.fireWin("load");
const hiddenAfterLoad = hiddenCase.sandbox.__ieltsWbPurifierStats.fullScans;

const noBodyCase = createHarness({ pathname: "/ielts/read/result", readyState: "loading", withBody: false });
noBodyCase.run();
const noBodyBeforeDcl = noBodyCase.sandbox.__ieltsWbPurifierStats.fullScans;
noBodyCase.doc.body = noBodyCase.makeEl("body");
noBodyCase.fireDoc("DOMContentLoaded");
const noBodyAfterDcl = noBodyCase.sandbox.__ieltsWbPurifierStats.fullScans;

const routeChangeCase = createHarness({ pathname: "/ielts/practice/" });
routeChangeCase.run();
const routeChangeBefore = routeChangeCase.sandbox.__ieltsWbPurifierStats.fullScans;
routeChangeCase.loc.pathname = "/ielts/read/result";
routeChangeCase.fireWin("load");
const routeChangeAfter = routeChangeCase.sandbox.__ieltsWbPurifierStats.fullScans;

process.stdout.write(JSON.stringify({
  catalogAfterInit,
  catalogAfterLoad,
  nonCatalogInit,
  nonCatalogAfterLoad,
  tagging,
  burstStats,
  incrementalResult,
  lyricResult,
  edgeRescans: {
    hiddenBeforeLoad, hiddenAfterLoad,
    noBodyBeforeDcl, noBodyAfterDcl,
    routeChangeBefore, routeChangeAfter,
  },
}));
"""
        res = subprocess.run(
            [node_bin, "-e", probe_js, observer_js],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15.0,
        )
        assert res.returncode == 0, f"Purifier perf probe failed:\n{res.stderr}"
        out = json.loads(res.stdout)

        assert out["catalogAfterInit"] == {"bodyQsa": 2, "fullScans": 1}
        assert out["catalogAfterLoad"] == {"bodyQsa": 4, "fullScans": 2, "lateSwiperStopped": True}

        assert out["nonCatalogInit"] == {"bodyQsa": 3, "fullScans": 1}
        assert out["nonCatalogAfterLoad"] == {"bodyQsa": 6, "fullScans": 2}

        assert out["tagging"] == {
            "navLi": "1",
            "upsellBtn": "1",
            "protectedBtn": None,
            "vipAnalysis": "1",
            "vipAnswerCon": "1",
            "okAnswerCon": None,
            "resultLeftEmpty": "1",
            "appTool": "1",
            "freshTipMulti": None,
            "vipTab": "1",
            "myTabClicks": 1,
        }

        burst = out["burstStats"]
        assert burst["fullScans"] == 3
        assert burst["incrementalScans"] == 0
        assert burst["lastRootCount"] == 1
        assert burst["bodyQsa"] <= 3
        assert burst["totalQsa"] <= 12
        assert burst["closestDeltaOnShortCircuit"] == 0

        inc = out["incrementalResult"]
        assert inc["incrementalScans"] == 1
        assert inc["lastRootCount"] == 2
        assert inc["lateAnalysisClutter"] == "1"
        assert inc["lateAnswerConClutter"] == "1"

        assert out["lyricResult"] == {
            "bodyQsa": 4,
            "collectClutter": "1",
            "playClutter": None,
        }

        assert out["edgeRescans"] == {
            "hiddenBeforeLoad": 0,
            "hiddenAfterLoad": 1,
            "noBodyBeforeDcl": 0,
            "noBodyAfterDcl": 1,
            "routeChangeBefore": 1,
            "routeChangeAfter": 2,
        }

    @pytest.mark.linux_fast
    def test_koolearn_purifier_no_has_dedup_selectors_and_short_circuit_passes(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None, "node executable not found"
        src = PURIFIER_SWIFT.read_text(encoding="utf-8")

        css_marker = 'public static let focusCSS: String = #"""\n'
        css_start = src.index(css_marker) + len(css_marker)
        focus_css = src[css_start : src.index('\n"""#', css_start)]
        assert ":has(" not in focus_css, "focusCSS must not contain :has() selectors"

        obs_fn = src.index("public static func makeObserverUserScript(initiallyEnabled: Bool) -> WKUserScript {")
        os_ = src.index('#"""\n', obs_fn) + len('#"""\n')
        observer_js = src[os_ : src.index('\n        """#', os_)].replace("__INITIAL_ENABLED__", "true")

        # Verify source-level ordering in isAiCorrectEntry: text checks before container guard and isProtectedBy
        ai_fn_start = observer_js.index("const isAiCorrectEntry = (el) => {")
        ai_fn_end = observer_js.index("};", ai_fn_start)
        ai_fn_body = observer_js[ai_fn_start:ai_fn_end]
        assert ai_fn_body.index("el.textContent") < ai_fn_body.index("AI_CORRECT_CONTAINER_GUARD_SELECTOR")
        assert ai_fn_body.index("AI_CORRECT_PHRASES") < ai_fn_body.index("AI_CORRECT_CONTAINER_GUARD_SELECTOR")
        assert ai_fn_body.index("AI_CORRECT_TEXT_RE") < ai_fn_body.index("isProtectedBy(el, AI_CORRECT_CONTENT_PROTECTED_SELECTOR)")

        probe_js = r"""
const vm = require("vm");
const observerSource = process.argv[1];

let capturedSharedSelector = null;

function matchCompound(el, compound) {
  let rest = compound.trim();
  if (!rest || !el || el.nodeType !== 1) return false;
  const tag = rest.match(/^([a-zA-Z0-9]+)/);
  if (tag) {
    if (el.tagName !== tag[1].toUpperCase()) return false;
    rest = rest.slice(tag[0].length);
  }
  while (rest.length > 0) {
    let m;
    if ((m = rest.match(/^#([a-zA-Z0-9_-]+)/))) {
      if (el.id !== m[1]) return false;
    } else if ((m = rest.match(/^\.([a-zA-Z0-9_-]+)/))) {
      if (!(el.className || "").split(/\s+/).includes(m[1])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\*=["']([^"']*)["']\]/))) {
      if (!String(el.getAttribute(m[1]) || "").includes(m[2])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\^=["']([^"']*)["']\]/))) {
      if (!String(el.getAttribute(m[1]) || "").startsWith(m[2])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)=["']([^"']*)["']\]/))) {
      if (String(el.getAttribute(m[1]) || "") !== m[2]) return false;
    } else if ((m = rest.match(/^:not\(([^)]+)\)/))) {
      if (matchCompound(el, m[1])) return false;
    } else {
      return false;
    }
    rest = rest.slice(m[0].length);
  }
  return true;
}

function tokenizeComplex(sel) {
  const tokens = [];
  const s = sel.trim();
  let i = 0;
  while (i < s.length) {
    if (/\s/.test(s[i])) {
      while (i < s.length && /\s/.test(s[i])) i += 1;
      if (i < s.length && ">~+".includes(s[i])) {
        tokens.push(s[i++]);
        while (i < s.length && /\s/.test(s[i])) i += 1;
      } else if (tokens.length > 0) {
        tokens.push(" ");
      }
      continue;
    }
    if (">~+".includes(s[i])) {
      tokens.push(s[i++]);
      while (i < s.length && /\s/.test(s[i])) i += 1;
      continue;
    }
    const start = i;
    let br = 0, pa = 0;
    while (i < s.length) {
      const ch = s[i];
      if (ch === "[") br++;
      else if (ch === "]") br = Math.max(0, br - 1);
      else if (ch === "(") pa++;
      else if (ch === ")") pa = Math.max(0, pa - 1);
      else if (br === 0 && pa === 0 && (/\s/.test(ch) || ">~+".includes(ch))) break;
      i++;
    }
    tokens.push(s.slice(start, i));
  }
  return tokens;
}

function matchComplex(el, sel) {
  const tokens = tokenizeComplex(sel);
  if (!tokens.length) return false;
  function matchAt(node, idx) {
    if (!node || !matchCompound(node, tokens[idx])) return false;
    if (idx === 0) return true;
    const comb = tokens[idx - 1];
    if (comb === ">") return matchAt(node.parentElement, idx - 2);
    if (comb === " ") {
      for (let c = node.parentElement; c; c = c.parentElement) {
        if (matchAt(c, idx - 2)) return true;
      }
      return false;
    }
    if (comb === "~") {
      const p = node.parentElement;
      if (!p) return false;
      for (let k = p.children.indexOf(node) - 1; k >= 0; k--) {
        if (matchAt(p.children[k], idx - 2)) return true;
      }
    }
    return false;
  }
  return matchAt(el, tokens.length - 1);
}

function matchesSelectorList(el, list) {
  return String(list).split(",").map((s) => s.trim()).filter(Boolean).some((s) => matchComplex(el, s));
}

const counters = {
  closestOnNormalBtns: 0,
  aiContainerGuardOnNormalBtns: 0,
  aiEntryMatchesOnNormalBtns: 0,
};

function makeEl(tagName, { id = "", className = "", text = "", attrs = {}, trackNormal = false } = {}) {
  return {
    nodeType: 1,
    tagName: tagName.toUpperCase(),
    id,
    className,
    _text: text,
    children: [],
    parentElement: null,
    isConnected: true,
    attributes: { ...attrs },
    get childElementCount() { return this.children.length; },
    get textContent() {
      if (this.children.length === 0) return this._text;
      return this._text + this.children.map((c) => c.textContent).join("");
    },
    getAttribute(k) {
      if (k === "class") return this.className;
      if (k === "id") return this.id;
      return k in this.attributes ? this.attributes[k] : null;
    },
    setAttribute(k, v) { this.attributes[k] = String(v); },
    removeAttribute(k) { delete this.attributes[k]; },
    hasAttribute(k) { return k in this.attributes; },
    appendChild(child) { child.parentElement = this; this.children.push(child); return child; },
    matches(sel) {
      if (trackNormal) {
        const s = String(sel);
        if (s.includes("my-answer-list") && s.includes("write-main")) {
          counters.aiContainerGuardOnNormalBtns += 1;
        }
        if (s.includes("WriteScoreTextView_") && s.includes("liuxue-button")) {
          counters.aiEntryMatchesOnNormalBtns += 1;
        }
      }
      return matchesSelectorList(this, sel);
    },
    closest(sel) {
      if (trackNormal) counters.closestOnNormalBtns += 1;
      for (let cur = this; cur; cur = cur.parentElement) {
        if (matchesSelectorList(cur, sel)) return cur;
      }
      return null;
    },
    querySelectorAll(sel) {
      const s = String(sel);
      if (this === body && s.includes("style_warp__") && s.includes(".ant-popover")) {
        capturedSharedSelector = s;
      }
      const out = [];
      (function walk(node) {
        for (const ch of node.children) {
          if (matchesSelectorList(ch, sel)) out.push(ch);
          walk(ch);
        }
      })(this);
      return out;
    },
    querySelector(sel) {
      const out = [];
      (function walk(node) {
        for (const ch of node.children) {
          if (out.length) return;
          if (matchesSelectorList(ch, sel)) { out.push(ch); return; }
          walk(ch);
        }
      })(this);
      return out[0] || null;
    },
  };
}

const body = makeEl("body");
const nextRoot = body.appendChild(makeEl("div", { id: "__next" }));

// Normal interactive buttons (should never trigger isProtectedBy or AI_CORRECT_CONTAINER_GUARD_SELECTOR)
const normalBtns = Array.from({ length: 20 }, (_, i) =>
  nextRoot.appendChild(makeEl("button", { className: `practice_btn_${i}`, text: `Question ${i + 1}`, trackNormal: true }))
);

// AI-correction entry inside question-item (marked via AI_CORRECT_ENTRY_SELECTOR)
const qItem = nextRoot.appendChild(makeEl("div", { className: "style_question-item__1" }));
const aiEntry = qItem.appendChild(makeEl("button", { className: "style_liuxue-button__1", text: "AI批改" }));

// Protected content containing AI text (must remain visible)
const protectedStem = nextRoot.appendChild(makeEl("div", { className: "style_stem-question__1" }));
const protectedAiLink = protectedStem.appendChild(makeEl("a", { text: "AI批改" }));

// Answer-search bars: one with style_correct-status-btn__, one normal
const aiAnswerSearch = nextRoot.appendChild(makeEl("div", { className: "style_answer-search__1" }));
aiAnswerSearch.appendChild(makeEl("div", { className: "style_correct-status-btn__1", text: "批改成功" }));
const normalAnswerSearch = nextRoot.appendChild(makeEl("div", { className: "style_answer-search__2" }));
normalAnswerSearch.appendChild(makeEl("div", { className: "style_filter__1", text: "全部" }));

// Promo modal that later receives a protected child (must clearClutter on re-scan)
const modalWrap = body.appendChild(makeEl("div", { className: "style_modal-wrap__1" }));
modalWrap.appendChild(makeEl("div", { className: "VipQuickBuyModal_body__1", text: "开通VIP" }));

// Nav tips: one promo tip (marked), one freshness tip (cleared)
const promoTip = nextRoot.appendChild(makeEl("span", { className: "style_nav-item-tip__1", text: "热门" }));
const freshTip = nextRoot.appendChild(makeEl("span", { className: "style_nav-item-tip__2", text: "更新至10月" }));
freshTip.setAttribute("data-ielts-wb-clutter", "1");

const docEl = {
  classList: {
    _s: new Set(["ielts-wb-pure"]),
    toggle(c, f) { f ? this._s.add(c) : this._s.delete(c); },
    contains(c) { return this._s.has(c); },
  },
};
const sandbox = {
  URL,
  console,
  performance: { now: () => 10 },
  setTimeout(fn) { fn(); return 1; },
  clearTimeout() {},
  location: { href: "https://liuxue.koolearn.com/ielts/practice/read/", hostname: "liuxue.koolearn.com", pathname: "/ielts/practice/read/" },
  document: {
    readyState: "complete",
    visibilityState: "visible",
    documentElement: docEl,
    body,
    addEventListener() {},
  },
  __ieltsWorkbenchDomObserver: { subscribeBodySubtree() {}, unsubscribeBodySubtree() {} },
  addEventListener() {},
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);

// Pass 1
vm.runInContext(observerSource, sandbox);
const pass1Counters = { ...counters };
const modalClutterPass1 = modalWrap.getAttribute("data-ielts-wb-clutter");

// Append protected child inside modal, then run 5 repeated full scans
modalWrap.appendChild(makeEl("div", { className: "Finish_modal__1", text: "确认交卷" }));
for (let i = 0; i < 5; i++) {
  sandbox.__ieltsWorkbenchSetPureMode(false);
  sandbox.__ieltsWorkbenchSetPureMode(true);
}
const pass6Counters = { ...counters };

const sharedClauses = String(capturedSharedSelector || "").split(",").map((s) => s.trim()).filter(Boolean);
const uniqueSharedClauses = new Set(sharedClauses);

const attr = (el) => el.getAttribute("data-ielts-wb-clutter");
process.stdout.write(JSON.stringify({
  sharedClauseCount: sharedClauses.length,
  uniqueSharedClauseCount: uniqueSharedClauses.size,
  pass1Counters,
  repeatedPassDelta: {
    closestOnNormalBtns: pass6Counters.closestOnNormalBtns - pass1Counters.closestOnNormalBtns,
    aiContainerGuardOnNormalBtns: pass6Counters.aiContainerGuardOnNormalBtns - pass1Counters.aiContainerGuardOnNormalBtns,
    aiEntryMatchesOnNormalBtns: pass6Counters.aiEntryMatchesOnNormalBtns - pass1Counters.aiEntryMatchesOnNormalBtns,
  },
  tagging: {
    normalBtns: normalBtns.map(attr),
    aiEntry: attr(aiEntry),
    protectedAiLink: attr(protectedAiLink),
    aiAnswerSearch: attr(aiAnswerSearch),
    normalAnswerSearch: attr(normalAnswerSearch),
    modalClutterPass1,
    modalClutterAfterProtectedChild: attr(modalWrap),
    promoTip: attr(promoTip),
    freshTip: attr(freshTip),
  },
}));
"""
        res = subprocess.run(
            [node_bin, "-e", probe_js, observer_js],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15.0,
        )
        assert res.returncode == 0, f"Purifier regression probe failed:\n{res.stderr}"
        out = json.loads(res.stdout)

        assert out["sharedClauseCount"] == out["uniqueSharedClauseCount"]
        assert out["sharedClauseCount"] > 0

        # Pass 1: text filtering rejects normal buttons before isProtectedBy or container guard
        assert out["pass1Counters"]["closestOnNormalBtns"] == 0
        assert out["pass1Counters"]["aiContainerGuardOnNormalBtns"] == 0

        # Repeated passes: zero re-evaluation of isProtectedBy or AI_CORRECT_ENTRY_SELECTOR on inspected nodes
        assert out["repeatedPassDelta"] == {
            "closestOnNormalBtns": 0,
            "aiContainerGuardOnNormalBtns": 0,
            "aiEntryMatchesOnNormalBtns": 0,
        }

        assert out["tagging"] == {
            "normalBtns": [None] * 20,
            "aiEntry": "1",
            "protectedAiLink": None,
            "aiAnswerSearch": "1",
            "normalAnswerSearch": None,
            "modalClutterPass1": "1",
            "modalClutterAfterProtectedChild": None,
            "promoTip": "1",
            "freshTip": None,
        }

class TestPhase2QuantitativeBenchmarks:
    def test_cli_bench_achieves_target_speedups_and_zero_concurrency_errors(self, tmp_path: Path) -> None:
        stress_db = tmp_path / "bench_stress.db"
        counts = build_stress_sqlite_db(stress_db)
        assert counts["study_clips"] == 500 and counts["question_items"] == 2000

        res = run_cli_raw(["bench", "--db", str(stress_db), "--iterations", "50"], db_path=stress_db, timeout=60.0)
        assert res.returncode == 0, f"ielts-cli bench failed (rc={res.returncode}):\nstdout: {res.stdout}\nstderr: {res.stderr}"
        payload = json.loads(res.stdout)
        assert payload.get("external_cache_invalidation_verified") is True

        benchmarks: dict[str, dict[str, Any]] = payload["benchmarks"]
        for metric in ("dashboard_snapshot", "study_clips_query", "objective_set_assemble"):
            stats = benchmarks[metric]
            assert float(stats["hot_us"]) < 1000.0, f"{metric} hot latency >= 1ms: {stats}"
            assert float(stats["speedup_x"]) >= 20.0, f"{metric} speedup < 20x: {stats}"
        diff_stats = benchmarks["writing_inline_diff"]
        assert float(diff_stats["hot_us"]) < 250.0, f"writing_inline_diff hot latency >= 250us: {diff_stats}"
        assert float(diff_stats["speedup_x"]) >= 25.0, f"writing_inline_diff speedup < 25x: {diff_stats}"
        err_stats = benchmarks["error_classifier_batch"]
        assert int(err_stats["batch_size"]) >= 1000 and float(err_stats["ops_per_sec"]) > 0

        rw = benchmarks["concurrent_rw_stress"]
        assert int(rw["readers"]) >= 4 and int(rw["writers"]) >= 1
        assert int(rw["total_read_ops"]) > 0 and int(rw["total_write_ops"]) > 0
        assert int(rw["busy_errors"]) == 0
        assert int(rw["other_errors"]) == 0
        assert int(rw["errors"]) == 0

    def test_external_sqlite_write_bumps_data_version_for_cross_process_consistency(self, tmp_path: Path) -> None:
        stress_db = tmp_path / "external_sync.db"
        build_stress_sqlite_db(stress_db)
        with open_conn(stress_db) as reader:
            dv_before = int(reader.execute("PRAGMA data_version;").fetchone()[0])
            clips_before = int(reader.execute("SELECT COUNT(*) FROM study_clips;").fetchone()[0])
            with open_conn(stress_db) as writer:
                writer.execute(
                    "INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, "
                    "meaning, skill, source_test) "
                    "VALUES ('external_sync_probe', 'External sync probe sentence.', 0, 19, '测试', 'reading', "
                    "'剑16 Test 1');"
                )
                writer.commit()
            assert int(reader.execute("PRAGMA data_version;").fetchone()[0]) > dv_before
            assert int(reader.execute("SELECT COUNT(*) FROM study_clips;").fetchone()[0]) == clips_before + 1
