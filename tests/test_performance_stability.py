"""Phase 2 frontend performance, concurrency, and stability verification suite.

Covers:
  1. Synthetic stress-DB fixture builder (500 clips / 60 logs / 2,000 question items
     in `tmp_path`; never touches production `data/ielts.db`).
  2. Static AST/source performance & stability contracts across `app/Sources/`:
     - Zero synchronous main-thread SQLite mutations in SwiftUI views
     - `KoolearnWebView` crash recovery, weak `WKScriptMessageHandler`, isolated progress state
     - `WritingDraftPaperView` cached inline diffs & zero per-row `GeometryReader`
     - `ReviewHelpers` / `SourceTextSurface` zero uncached hot-path `NSRegularExpression`
     - `KoolearnCaptureBridge.js` `<= 3` `.innerText` reads, debounced `MutationObserver`, IPC dedup
     - `DatabaseManager.swift` prepared-statement cache (`sqlite3_reset`), WAL pragmas,
       covering indexes, `deinit` finalization, and `PRAGMA data_version` invalidation
     - Shell / Dashboard / Reicon reactive isolation & path caching
  3. Live quantitative benchmarks & concurrency stress via `ielts-cli bench`
     (asserting >=20x cached read speedup, <1ms hot latency, >=50x inline-diff speedup,
      0 `SQLITE_BUSY` errors under 4-reader + 1-writer load, and cross-process cache invalidation).
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

from test_design_system_lint import strip_swift_comments_and_strings

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_SOURCES = REPO_ROOT / "app" / "Sources"
VIEWS_DIR = APP_SOURCES / "Views"
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
CLI_BIN = Path(
    os.environ.get("IELTS_CLI_BIN")
    or (REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli")
)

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

_DB_MUTATION_CALL_RE = re.compile(
    r"\.\s*(" + "|".join(SYNC_FORBIDDEN_DB_MUTATIONS) + r")\s*\("
)

_OFF_MAIN_ACTOR_HEADER_RE = re.compile(
    r"(?:"
    r"\bTask\s*\.\s*detached\b"
    r"|\.\s*performAsync\b"
    r"|\b[A-Za-z0-9_]*AsyncWriteQueue\s*\.\s*shared\s*\.\s*enqueue(?:Detached)?\s*\(\s*$"
    r"|\bnonisolated\s+(?:(?:private|fileprivate|internal|public|static)\s+)*func\b"
    r"|\bactor\s+[A-Za-z_][A-Za-z0-9_]*\b"
    r"|(?:DispatchQueue\s*\.\s*global\b|[A-Za-z_][A-Za-z0-9_]*Queue\b)[^;\n{]*\.\s*async\b"
    r")",
    re.MULTILINE,
)

_MAIN_QUEUE_ASYNC_RE = re.compile(
    r"(?:\bDispatchQueue\s*\.\s*main\s*\.\s*async\b|\bonComplete\s*:\s*$)"
)


# ---------------------------------------------------------------------------
# Static Analysis Helpers
# ---------------------------------------------------------------------------


def _line_number_at(source: str, offset: int) -> int:
    return source.count("\n", 0, offset) + 1


def _enclosing_brace_headers(code: str, target_offset: int) -> list[str]:
    """Return the header snippets immediately preceding every open `{` enclosing `target_offset`."""
    stack: list[int] = []
    for idx in range(target_offset):
        ch = code[idx]
        if ch == "{":
            stack.append(idx)
        elif ch == "}":
            if stack:
                stack.pop()

    headers: list[str] = []
    for brace_idx in stack:
        start = max(0, brace_idx - 160)
        # Trim back to previous statement boundary (`;` or `{` or `}`) for clean header matching
        snippet = code[start:brace_idx]
        for sep in ("}", ";"):
            pos = snippet.rfind(sep)
            if pos != -1:
                snippet = snippet[pos + 1 :]
        headers.append(snippet.strip())
    return headers


def find_sync_main_thread_db_mutations(source: str, rel_path: str) -> list[str]:
    """Return diagnostics for any DB mutation call in a SwiftUI view not offloaded off MainActor."""
    code = strip_swift_comments_and_strings(source)
    raw_lines = source.splitlines()
    violations: list[str] = []

    for match in _DB_MUTATION_CALL_RE.finditer(code):
        method = match.group(1)
        headers = _enclosing_brace_headers(code, match.start())
        is_offloaded = False
        # Walk innermost -> outermost; `DispatchQueue.main.async` re-enters MainActor.
        for header in reversed(headers):
            if _MAIN_QUEUE_ASYNC_RE.search(header):
                is_offloaded = False
                break
            if _OFF_MAIN_ACTOR_HEADER_RE.search(header):
                is_offloaded = True
                break
        if not is_offloaded:
            line_no = _line_number_at(code, match.start())
            snippet = raw_lines[line_no - 1].strip() if 1 <= line_no <= len(raw_lines) else ""
            violations.append(
                f"{rel_path}:{line_no} synchronous MainActor DB mutation `.{method}(...)` -> {snippet}"
            )
    return violations


def strip_js_comments_and_strings(source: str) -> str:
    """Strip JS `//`, `/* */` comments and `'...'`, `"..."`, `` `...` `` string interiors."""
    n = len(source)
    out: list[str] = []
    i = 0
    while i < n:
        ch = source[i]
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            out.append("  ")
            i += 2
            while i < n:
                if source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    out.append("  ")
                    i += 2
                    break
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue
        if ch in {"'", '"', "`"}:
            quote = ch
            out.append(quote)
            i += 1
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append(" ")
                    out.append("\n" if source[i + 1] == "\n" else " ")
                    i += 2
                    continue
                if source[i] == quote:
                    out.append(quote)
                    i += 1
                    break
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _extract_brace_block(code: str, open_brace_idx: int) -> str:
    depth = 0
    i = open_brace_idx
    n = len(code)
    while i < n:
        if code[i] == "{":
            depth += 1
        elif code[i] == "}":
            depth -= 1
            if depth == 0:
                return code[open_brace_idx : i + 1]
        i += 1
    return code[open_brace_idx:]


# ---------------------------------------------------------------------------
# Realistic Stress SQLite Fixture Builder (500 clips / 60 logs / 2,000 items)
# ---------------------------------------------------------------------------


def build_stress_sqlite_db(db_path: Path) -> dict[str, int]:
    """Create an isolated stress DB with 60 logs, 2,000 question items, and 500 study clips."""
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    res = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode == 0, f"init_db.py failed: {res.stdout}\n{res.stderr}"

    conn = sqlite3.connect(str(db_path), timeout=5.0)
    try:
        conn.execute("PRAGMA foreign_keys = ON;")
        conn.execute("PRAGMA busy_timeout = 5000;")

        error_types = (
            "lost_track",
            "distractor",
            "spelling_form",
            "single_miss",
            "locator_miss",
            "paraphrase_miss",
        )
        writing_essay = (
            "The charts compare household appliance ownership and weekly housework hours from 1920 to 2019. "
            "Overall, adoption of refrigerators and vacuum cleaners rose rapidly while domestic chores declined sharply. "
            "In 1920, washing machines stood at 40 percent before climbing steadily to 75 percent by 2019."
        )
        writing_review_json = json.dumps(
            {
                "overall_comment": "Clear overview with accurate trend comparisons.",
                "sentences": [
                    {
                        "index": 1,
                        "original": "The percentage of households with appliances is growing so fast.",
                        "revised": "The percentage of households owning appliances rose rapidly.",
                        "upgraded": "The two line graphs illustrate the proportion of households owning three appliances.",
                        "rationale": "Replace informal phrasing with precise academic collocations.",
                    }
                ],
                "model_paragraphs": [
                    "The two line graphs compare the proportion of households owning three electrical appliances."
                ],
                "criteria": {
                    "ta": "Covers main trends accurately.",
                    "cc": "Logical paragraph progression.",
                    "lr": "Good range of trend verbs.",
                    "gra": "Mostly accurate complex sentences.",
                },
                "next_steps": ["Check subject-verb agreement in complex clauses."],
            },
            ensure_ascii=False,
        )

        # 1. 10 Writing submissions + linked logs
        writing_log_ids: list[int] = []
        for idx in range(1, 11):
            day = f"2026-10-{idx:02d}"
            sub_id = int(
                conn.execute(
                    """
                    INSERT INTO writing_submissions (
                        task_type, test_name, prompt_text, essay_text, word_count, duration_sec,
                        status, band_overall, tr_score, cc_score, lr_score, gra_score,
                        feedback_md, review_json, capture_fingerprint
                    )
                    VALUES (?, ?, ?, ?, ?, ?, 'graded', ?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    (
                        "task1" if idx % 2 == 1 else "task2",
                        f"剑16 Test {(idx - 1) % 4 + 1} Task {1 if idx % 2 == 1 else 2}",
                        "Summarize the information by selecting and reporting the main features.",
                        writing_essay,
                        186 + idx,
                        1200,
                        6.0 + (idx % 3) * 0.5,
                        6.0,
                        6.5,
                        6.0,
                        6.0,
                        "Structured response.",
                        writing_review_json,
                        f"stress-writing-{idx}",
                    ),
                ).lastrowid
            )
            log_id = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (
                        practiced_date, skill, source_site, test_name, duration_min,
                        band_score, criteria_json, writing_submission_id, capture_fingerprint
                    )
                    VALUES (?, 'writing', 'koolearn', ?, 25, ?, ?, ?, ?);
                    """,
                    (
                        day,
                        f"剑16 Test {(idx - 1) % 4 + 1} Task {1 if idx % 2 == 1 else 2}",
                        6.0 + (idx % 3) * 0.5,
                        json.dumps({"tr": 6.0, "cc": 6.5, "lr": 6.0, "gra": 6.0}),
                        sub_id,
                        f"stress-writing-{idx}",
                    ),
                ).lastrowid
            )
            writing_log_ids.append(log_id)

        # 2. 10 Speaking sessions + 30 turns + linked logs
        for idx in range(1, 11):
            day = f"2026-10-{10 + idx:02d}"
            band = 6.0 + (idx % 3) * 0.5
            sess_id = int(
                conn.execute(
                    """
                    INSERT INTO speaking_sessions (
                        practiced_date, topic_title, duration_min, band_overall,
                        fc_score, lr_score, gra_score, p_score, summary_md
                    )
                    VALUES (?, ?, 14, ?, ?, ?, ?, ?, ?);
                    """,
                    (
                        day,
                        f"话题演练 #{idx} / Technology & Work",
                        band,
                        band,
                        band,
                        6.0,
                        6.5,
                        "Fluent delivery with minor tense slips in Part 3.",
                    ),
                ).lastrowid
            )
            for part in (1, 2, 3):
                conn.execute(
                    """
                    INSERT INTO speaking_turns (
                        session_id, part, turn_order, examiner_question, user_transcript, turn_feedback
                    )
                    VALUES (?, ?, 1, ?, ?, ?);
                    """,
                    (
                        sess_id,
                        part,
                        f"Part {part} prompt for session {idx}",
                        f"I rely on structured study notes to review academic passages efficiently in session {idx}.",
                        "自然流畅；可将 study notes 升档为 consolidated revision notes。",
                    ),
                )
            conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, duration_min,
                    band_score, criteria_json, speaking_session_id
                )
                VALUES (?, 'speaking', 'agy_voice', ?, 14, ?, ?, ?);
                """,
                (
                    day,
                    f"话题演练 #{idx} / Technology & Work",
                    band,
                    json.dumps({"fc": band, "lr": band, "gra": 6.0, "p": 6.5}),
                    sess_id,
                ),
            )

        # 3. 40 Objective logs (20 listening + 20 reading) x 50 question_items = 2,000 items + 20 materials
        question_rows: list[tuple[Any, ...]] = []
        material_rows: list[tuple[Any, ...]] = []
        sample_blocks = json.dumps(
            [
                {
                    "id": f"p{b}",
                    "label": chr(64 + b),
                    "text": f"Paragraph {chr(64 + b)} examines sustainable urban transit networks and commuter habits.",
                }
                for b in range(1, 5)
            ],
            ensure_ascii=False,
        )
        sample_groups = json.dumps(
            [
                {
                    "index": 0,
                    "title": "Questions 1–10",
                    "instructions": "Complete the notes below. Write ONE WORD ONLY.",
                    "question_numbers": list(range(1, 11)),
                }
            ],
            ensure_ascii=False,
        )

        for idx in range(1, 41):
            skill = "listening" if idx <= 20 else "reading"
            skill_idx = idx if idx <= 20 else idx - 20
            book = 15 + (skill_idx % 5)
            test_no = (skill_idx % 4) + 1
            part_no = (skill_idx % 4) + 1 if skill == "listening" else (skill_idx % 3) + 1
            month = 11 if idx <= 30 else 12
            day_num = idx if idx <= 30 else idx - 30
            practiced_date = f"2026-{month:02d}-{day_num:02d}"
            raw_score = 26 + (idx % 12)
            band = 6.0 + (idx % 4) * 0.5
            unit_label = f"Part {part_no}" if skill == "listening" else f"Passage {part_no}"
            test_name = f"剑{book} Test {test_no} {unit_label}"

            log_id = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (
                        practiced_date, skill, source_site, test_name, duration_min,
                        raw_score, band_score, total_questions, capture_fingerprint
                    )
                    VALUES (?, ?, 'koolearn', ?, 30, ?, ?, 50, ?);
                    """,
                    (
                        practiced_date,
                        skill,
                        test_name,
                        raw_score,
                        band,
                        f"stress-{skill}-{idx}",
                    ),
                ).lastrowid
            )

            if idx <= 20:
                material_rows.append(
                    (
                        log_id,
                        part_no,
                        f"Material Title for {test_name}",
                        sample_blocks,
                        sample_groups,
                    )
                )

            for q_num in range(1, 51):
                is_correct = 1 if (q_num % 4 != 0) else 0
                is_guessed = 1 if (is_correct == 1 and q_num % 11 == 0) else 0
                err_code = "" if is_correct else error_types[(idx + q_num) % len(error_types)]
                q_part = ((q_num - 1) % 4) + 1 if skill == "listening" else ((q_num - 1) % 3) + 1
                question_rows.append(
                    (
                        log_id,
                        q_num,
                        q_part,
                        "gap_fill" if q_num % 2 == 0 else "mcq",
                        f"Question {q_num} stem regarding urban transit policy.",
                        f"ans{q_num}" if is_correct else f"wrong{q_num}",
                        f"ans{q_num}",
                        is_correct,
                        is_guessed,
                        err_code,
                        err_code,
                        "" if is_correct else f"Missed key paraphrase near item {q_num}.",
                        0,
                        '{"block_id":"p1","quote":"sustainable urban transit networks"}',
                    )
                )

        conn.executemany(
            """
            INSERT INTO question_items (
                log_id, q_num, part, question_type, question_text, user_answer,
                correct_answer, is_correct, is_guessed, auto_error_type, agy_error_type,
                agy_diagnosis, group_index, evidence_anchor_json
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            question_rows,
        )
        conn.executemany(
            """
            INSERT INTO practice_materials (
                log_id, part, title, content_blocks_json, question_groups_json
            )
            VALUES (?, ?, ?, ?, ?);
            """,
            material_rows,
        )

        # 4. 500 Study clips across all 4 skills and multiple books/tests
        skills = ("listening", "reading", "writing", "speaking")
        clip_rows: list[tuple[Any, ...]] = []
        for idx in range(1, 501):
            skill = skills[idx % 4]
            book = 15 + (idx % 5)
            test_no = (idx % 4) + 1
            term = f"collocation_{idx:03d}"
            sentence = f"Researchers emphasize that {term} significantly improves empirical accuracy in study {idx}."
            h_start = sentence.index(term)
            h_end = h_start + len(term)
            clip_rows.append(
                (
                    term,
                    sentence,
                    h_start,
                    h_end,
                    f"Usage note for {term}" if idx % 3 == 0 else "",
                    f"学术搭配 #{idx}（用于高频替换与精准表达）",
                    skill,
                    f"剑{book} Test {test_no} Passage {(idx % 3) + 1}",
                    f"https://ielts.koolearn.com/practice/{idx}",
                    1 if idx % 5 == 0 else 0,
                    idx % 3,
                )
            )
        conn.executemany(
            """
            INSERT INTO study_clips (
                selected_text, context_sentence, highlight_start, highlight_end,
                note, meaning, skill, source_test, source_url, is_mastered, recall_streak
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            clip_rows,
        )

        # 5. 1 Active study plan + 8 atomic skill-matched tasks
        plan_id = int(
            conn.execute(
                """
                INSERT INTO plans (is_active, speaking_focus_json)
                VALUES (1, '{"part":3}');
                """
            ).lastrowid
        )
        stress_plan_tasks = [
            (plan_id, 1, "reading", "限时 60m 刷 剑雅 16 Test 1 阅读", "practice:reading?entry=cambridge&book=16&test=1", 1),
            (plan_id, 2, "writing", "限时 40m 写 剑雅 16 Test 1 Task 2", "practice:writing?entry=cambridge&book=16&test=1&task=2", 1),
            (plan_id, 3, "speaking", "语音完成 AGY 口语全真模考", "", 0),
            (plan_id, 4, "listening", "限时刷 剑雅 16 Test 2 听力", "practice:listening?entry=cambridge&book=16&test=2", 0),
            (plan_id, 5, "reading", "复盘 剑雅 16 Test 1 阅读", "review:reading?test=%E5%89%9116%20Test%201", 0),
            (plan_id, 6, "writing", "复盘 剑雅 16 Test 1 Task 1", "review:writing?submission_id=1", 0),
            (plan_id, 7, "speaking", "复盘 近期口语模考", "review:speaking?session_id=1", 0),
            (plan_id, 8, "listening", "精听复盘 剑雅 16 Test 1 听力", "review:listening?test=%E5%89%9116%20Test%201", 0),
        ]
        conn.executemany(
            """
            INSERT INTO plan_tasks (plan_id, sort_order, skill, title, target_path, is_done)
            VALUES (?, ?, ?, ?, ?, ?);
            """,
            stress_plan_tasks,
        )

        conn.commit()
        fk_issues = conn.execute("PRAGMA foreign_key_check;").fetchall()
        assert fk_issues == [], f"Stress DB FK check failed: {fk_issues}"

        counts = {
            table: int(conn.execute(f"SELECT COUNT(*) FROM {table};").fetchone()[0])
            for table in (
                "practice_logs",
                "question_items",
                "practice_materials",
                "writing_submissions",
                "speaking_sessions",
                "speaking_turns",
                "study_clips",
                "plans",
                "plan_tasks",
            )
        }
        return counts
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# 1. Self-Tests for Static Perf Analyzers & Stress Fixture Builder
# ---------------------------------------------------------------------------


class TestPerformanceStressFixtureBuilder:
    def test_sync_main_thread_mutation_analyzer_catches_sync_and_allows_offload(self) -> None:
        sample = """
        struct BadAndGoodView: View {
            func badSync() {
                _ = try? databaseManager.updateStudyClipNote(id: 1, note: "x")
            }
            func badMainActorTask() {
                Task {
                    _ = try? databaseManager.deleteStudyClip(id: 1)
                }
            }
            func goodDetached() {
                Task.detached(priority: .userInitiated) {
                    _ = try? db.toggleQuestionGuessed(itemId: 1, isGuessed: true)
                }
            }
            func goodPerformAsync() {
                Task {
                    _ = try? await db.performAsync { manager in
                        try manager.upsertStudyClip(draft: d)
                    }
                }
            }
            nonisolated static func goodNonisolated(db: DatabaseManager) throws {
                _ = try db.recordStudyClipRecall(id: 1, remembered: true)
            }
            func badBackOnMainQueue() {
                Task.detached {
                    DispatchQueue.main.async {
                        _ = try? db.resetStudyClipProgress(id: 1)
                    }
                }
            }
        }
        """
        violations = find_sync_main_thread_db_mutations(sample, "SampleView.swift")
        assert len(violations) == 3, "\n".join(violations)
        assert "updateStudyClipNote" in violations[0]
        assert "deleteStudyClip" in violations[1]
        assert "resetStudyClipProgress" in violations[2]

    def test_stress_sqlite_fixture_builds_cleanly_without_touching_prod_db(
        self, tmp_path: Path
    ) -> None:
        prod_db = REPO_ROOT / "data" / "ielts.db"
        prod_sha_before = hashlib.sha256(prod_db.read_bytes()).hexdigest() if prod_db.is_file() else None

        stress_db = tmp_path / "stress_ielts.db"
        counts = build_stress_sqlite_db(stress_db)

        assert counts["practice_logs"] == 60
        assert counts["question_items"] == 2000
        assert counts["study_clips"] == 500
        assert counts["writing_submissions"] == 10
        assert counts["speaking_sessions"] == 10
        assert counts["speaking_turns"] == 30
        assert counts["practice_materials"] == 20
        assert counts["plan_tasks"] == 8

        if prod_sha_before is not None:
            assert hashlib.sha256(prod_db.read_bytes()).hexdigest() == prod_sha_before


# ---------------------------------------------------------------------------
# 2. Static Phase 2 Performance & Stability Contracts
# ---------------------------------------------------------------------------


class TestPhase2StaticPerformanceContracts:
    def test_views_have_zero_synchronous_main_thread_db_mutations(self) -> None:
        all_violations: list[str] = []
        for swift_file in sorted(VIEWS_DIR.rglob("*.swift")):
            rel = str(swift_file.relative_to(REPO_ROOT))
            source = swift_file.read_text(encoding="utf-8")
            all_violations.extend(find_sync_main_thread_db_mutations(source, rel))
        assert not all_violations, (
            "Found synchronous MainActor SQLite mutations in SwiftUI views:\n"
            + "\n".join(all_violations)
        )

    def test_koolearn_webview_has_crash_recovery_weak_handler_and_isolated_progress(self) -> None:
        webview_path = APP_SOURCES / "Web" / "KoolearnWebView.swift"
        source = webview_path.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(source)

        # 1. WebContent crash auto-recovery delegate method
        assert re.search(r"\bfunc\s+webViewWebContentProcessDidTerminate\s*\(", code), (
            "KoolearnWebView.swift must implement webViewWebContentProcessDidTerminate(_:) crash recovery"
        )

        # 2. Weak WKScriptMessageHandler proxy (zero strong retain cycle) + teardown removal
        assert re.search(r"\bWKScriptMessageHandler\b", code), (
            "KoolearnWebView.swift must declare a WKScriptMessageHandler"
        )
        assert re.search(r"\bweak\s+var\b", code), (
            "KoolearnWebView.swift must use a weak-proxy WKScriptMessageHandler"
        )
        assert not re.search(r"userContentController\s*\.\s*add\s*\(\s*self\s*,", code), (
            "KoolearnWebView.swift must not pass `self` directly to userContentController.add(_:name:)"
        )
        assert re.search(
            r"\bremove(?:All)?ScriptMessageHandlers?\b", code
        ), "KoolearnWebView.swift must remove script message handlers on teardown/deinit"

        # 3. `estimatedProgress` isolated into a dedicated leaf progress state object
        assert re.search(
            r"\bclass\s+[A-Za-z0-9_]*ProgressState\b", code
        ), "KoolearnWebView.swift must isolate estimatedProgress into a dedicated *ProgressState class"

        # Ensure KoolearnWebController itself does not declare `@Published ... var estimatedProgress`
        controller_match = re.search(r"\bclass\s+KoolearnWebController\b[^{]*\{", code)
        assert controller_match is not None
        controller_body = _extract_brace_block(code, controller_match.end() - 1)
        assert not re.search(r"@Published[^\n]*\bvar\s+estimatedProgress\b", controller_body), (
            "KoolearnWebController must not declare `@Published var estimatedProgress` directly"
        )

    def test_writing_draft_paper_caches_inline_diffs_and_avoids_per_row_geometry_reader(self) -> None:
        for path in (
            APP_SOURCES / "Views" / "Review" / "Writing" / "WritingDraftPaperView.swift",
            APP_SOURCES / "Views" / "Review" / "Components" / "ReviewSentenceRow.swift",
        ):
            source = path.read_text(encoding="utf-8")
            code = strip_swift_comments_and_strings(source)

            # 1. Zero GeometryReader inside sentence row structs
            for row_match in re.finditer(r"\bstruct\s+[A-Za-z0-9_]*SentenceRow[A-Za-z0-9_]*\b[^{]*\{", code):
                row_body = _extract_brace_block(code, row_match.end() - 1)
                assert "GeometryReader" not in row_body, (
                    f"{path.name} sentence row must not embed GeometryReader (O(N) layout feedback)"
                )

            # 2. Inline diff builder must not run inside SwiftUI `var body:`
            for body_match in re.finditer(r"\bvar\s+body\s*:\s*some\s+View\s*\{", code):
                body_block = _extract_brace_block(code, body_match.end() - 1)
                assert "WritingInlineDiffBuilder.attributedSentence" not in body_block, (
                    f"{path.name} must precompute & cache inlineDiffText instead of rebuilding inside `body`"
                )
                assert "ReviewInlineDiffBuilder.nsInlineDiff" not in body_block, (
                    f"{path.name} must precompute & cache ReviewInlineDiffBuilder.nsInlineDiff instead of rebuilding inside `body`"
                )

    def test_review_hot_paths_have_no_uncached_regex_compilation(self) -> None:
        for rel in (
            "app/Sources/Views/Review/ReviewHelpers.swift",
            "app/Sources/Views/Review/Components/SourceTextSurface.swift",
        ):
            path = REPO_ROOT / rel
            source = path.read_text(encoding="utf-8")
            code = strip_swift_comments_and_strings(source)
            lines = code.splitlines()

            # Check `highlightedExcerpt` specifically never calls `NSRegularExpression(`
            excerpt_match = re.search(r"\bfunc\s+highlightedExcerpt\b[^{]*\{", code)
            if excerpt_match is not None:
                excerpt_body = _extract_brace_block(code, excerpt_match.end() - 1)
                assert "NSRegularExpression(" not in excerpt_body, (
                    f"{rel} highlightedExcerpt must not compile NSRegularExpression per call"
                )

            # Every `NSRegularExpression(` in these hot-path files must be `static let` (including
            # `static let x = { ... }()`) or inside a bounded regex cache helper.
            for match in re.finditer(r"\bNSRegularExpression\s*\(", code):
                line_no = _line_number_at(code, match.start())
                context = "\n".join(lines[max(0, line_no - 4) : line_no])
                headers = "\n".join(_enclosing_brace_headers(code, match.start()))
                combined = context + "\n" + headers
                is_static = bool(re.search(r"\bstatic\s+let\b", combined))
                is_cached = bool(re.search(r"(?:RegexCache|regexCache|NSCache)", combined))
                assert is_static or is_cached, (
                    f"{rel}:{line_no} constructs uncached NSRegularExpression on hot path"
                )

    def test_koolearn_capture_bridge_avoids_reflow_storms_and_deduplicates_ipc(self) -> None:
        bridge_path = APP_SOURCES / "Web" / "KoolearnCaptureBridge.js"
        source = bridge_path.read_text(encoding="utf-8")
        code = strip_js_comments_and_strings(source)

        # 1. Synchronous `.innerText` reads reduced to <= 3 (down from 13!)
        inner_text_matches = re.findall(r"\.\s*innerText\b", code)
        assert len(inner_text_matches) <= 3, (
            f"KoolearnCaptureBridge.js has {len(inner_text_matches)} `.innerText` reflow reads (expected <= 3)"
        )

        # 2. MutationObserver debounced + visibility guarded
        assert "MutationObserver" in code
        assert "clearTimeout" in code and "setTimeout" in code, (
            "KoolearnCaptureBridge.js must debounce MutationObserver callbacks"
        )
        assert re.search(r"\b(?:visibilityState|hidden)\b", code), (
            "KoolearnCaptureBridge.js must guard MutationObserver work against hidden tabs"
        )

        # 3. Structural snapshot fingerprint / dedup before postMessage
        assert re.search(
            r"(?:fingerprint|hash|lastSent|lastSnapshot|lastPayload|dedup)",
            code,
            re.IGNORECASE,
        ), "KoolearnCaptureBridge.js must deduplicate identical snapshots before JSON.stringify/postMessage"

    def test_database_manager_uses_prepared_statement_cache_wal_and_indexes(self) -> None:
        db_path = APP_SOURCES / "Data" / "DatabaseManager.swift"
        source = db_path.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(source)

        assert "sqlite3_reset" in code, "DatabaseManager.swift must reuse cached statements via sqlite3_reset"
        assert "sqlite3_clear_bindings" in code, (
            "DatabaseManager.swift must clear bindings on cached prepared statements"
        )
        assert "deinit" in code, "DatabaseManager.swift must clean up cached statements in deinit"
        deinit_bodies = [
            _extract_brace_block(code, m.end() - 1)
            for m in re.finditer(r"\bdeinit\s*\{", code)
        ]
        assert any(
            ("sqlite3_finalize" in body)
            or ("finalize" in body.lower())
            or ("close()" in body)
            or ("clearStatementCache" in body)
            for body in deinit_bodies
        ), "DatabaseManager.deinit must finalize all cached prepared statements (directly or via close())"

        # Verify statement cache finalization executes before sqlite3_close(_v2)
        assert "sqlite3_finalize" in code, "DatabaseManager.swift must call sqlite3_finalize on cached statements"
        close_bodies = [
            _extract_brace_block(code, m.end() - 1)
            for m in re.finditer(r"\bfunc\s+close\s*\(\s*\)\s*\{", code)
        ]
        found_ordered_close = False
        for close_body in close_bodies:
            clear_pos = close_body.find("clearStatementCache")
            if clear_pos == -1:
                clear_pos = close_body.find("sqlite3_finalize")
            close_pos = close_body.find("sqlite3_close")
            if clear_pos != -1 and close_pos != -1 and clear_pos < close_pos:
                found_ordered_close = True
                break
        if close_bodies:
            assert found_ordered_close, (
                "DatabaseManager connection close() must finalize cached statements BEFORE sqlite3_close"
            )

        # WAL & performance pragmas (search raw source since SQL pragmas live inside string literals)
        for pragma_token in (
            "journal_mode",
            "synchronous",
            "temp_store",
            "cache_size",
            "mmap_size",
            "foreign_keys",
            "busy_timeout",
            "data_version",
        ):
            assert re.search(rf"PRAGMA\s+{pragma_token}\b", source, re.IGNORECASE), (
                f"DatabaseManager.swift missing PRAGMA {pragma_token}"
            )

        assert len(re.findall(r"CREATE\s+(?:UNIQUE\s+)?INDEX\s+IF\s+NOT\s+EXISTS", source, re.IGNORECASE)) >= 10, (
            "DatabaseManager.swift must maintain covering indexes for hot queries"
        )

    def test_shell_dashboard_and_reicon_perf_hardening(self) -> None:
        ctrl_code = strip_swift_comments_and_strings(
            (APP_SOURCES / "App" / "WorkbenchController.swift").read_text(encoding="utf-8")
        )
        assert "WorkbenchToastStore" in ctrl_code and "WorkbenchDashboardStore" in ctrl_code, (
            "WorkbenchController.swift must isolate high-churn toast/dashboard state into leaf stores"
        )

        charts_code = strip_swift_comments_and_strings(
            (APP_SOURCES / "Views" / "Dashboard" / "DashboardCharts.swift").read_text(encoding="utf-8")
        )
        assert "DashboardPreparedModel" in charts_code, (
            "DashboardCharts.swift must precompute DashboardPreparedModel outside SwiftUI body"
        )

        reicon_code = strip_swift_comments_and_strings(
            (APP_SOURCES / "Views" / "DesignSystem" / "Reicon.swift").read_text(encoding="utf-8")
        )
        assert re.search(r"scaledCGPath|scaledPathCache|ScaledPathKey", reicon_code), (
            "Reicon.swift must cache scaled CGPaths to avoid per-frame affine transforms"
        )

    def test_koolearn_purifier_title_num_placeholder_no_phantom_bar(self) -> None:
        """Guard against the phantom shadowed blank strip above the bottom question-number bar."""
        purifier_src = (APP_SOURCES / "Web" / "KoolearnPurifier.swift").read_text(encoding="utf-8")

        place_match = re.search(
            r'html\.ielts-wb-pure\s+\[class\*="style_title-num-place__"\]\s*\{([^}]*)\}',
            purifier_src,
            re.DOTALL,
        )
        assert place_match is not None, (
            "KoolearnPurifier.focusCSS must style [class*=\"style_title-num-place__\"] under html.ielts-wb-pure"
        )
        place_body = place_match.group(1)
        assert re.search(r"background\s*:\s*transparent\s*!important", place_body), (
            "style_title-num-place__ must clear white background so it never renders a phantom blank bar"
        )
        assert re.search(r"box-shadow\s*:\s*none\s*!important", place_body), (
            "style_title-num-place__ must clear box-shadow so no duplicate hairline/shadow appears"
        )
        assert "display: none" not in place_body and "height: 0" not in place_body, (
            "style_title-num-place__ must keep its 64px flow height as a scroll spacer for compact windows"
        )

        bar_match = re.search(
            r'html\.ielts-wb-pure\s+\[class\*="style_title-num-place__"\]\s*>\s*\[class\*="style_title-num__"\]\s*\{([^}]*)\}',
            purifier_src,
            re.DOTALL,
        )
        assert bar_match is not None, (
            "KoolearnPurifier.focusCSS must dock [class*=\"style_title-num-place__\"] > [class*=\"style_title-num__\"]"
        )
        bar_body = bar_match.group(1)
        assert re.search(r"position\s*:\s*fixed\s*!important", bar_body)
        assert re.search(r"bottom\s*:\s*0\s*!important", bar_body)


# ---------------------------------------------------------------------------
# 3. Quantitative Benchmarks & Concurrency Stress (via `ielts-cli bench`)
# ---------------------------------------------------------------------------


def _run_cli(args: list[str], *, db_path: Path, timeout: float = 60.0) -> subprocess.CompletedProcess[str]:
    assert CLI_BIN.is_file(), f"ielts-cli binary missing: {CLI_BIN} (run swift build first)"
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    return subprocess.run(
        [str(CLI_BIN), *args],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=timeout,
    )


class TestPhase2QuantitativeBenchmarks:
    def test_cli_bench_achieves_target_speedups_and_zero_concurrency_errors(
        self, tmp_path: Path
    ) -> None:
        stress_db = tmp_path / "bench_stress.db"
        counts = build_stress_sqlite_db(stress_db)
        assert counts["study_clips"] == 500
        assert counts["question_items"] == 2000

        res = _run_cli(["bench", "--db", str(stress_db), "--iterations", "50"], db_path=stress_db)
        assert res.returncode == 0, (
            f"ielts-cli bench failed (rc={res.returncode}):\n"
            f"stdout: {res.stdout}\nstderr: {res.stderr}"
        )

        payload = json.loads(res.stdout)
        assert payload.get("external_cache_invalidation_verified") is True, (
            f"External PRAGMA data_version cache invalidation check failed: {payload}"
        )

        benchmarks: dict[str, dict[str, Any]] = payload["benchmarks"]

        # Emit clean benchmark summary table (visible under `pytest -s`)
        print("\n=== Phase 2 Quantitative Benchmark Report (500 clips / 60 logs / 2,000 items) ===")
        for name, stats in benchmarks.items():
            cold_us = stats.get("cold_us", 0.0)
            hot_us = stats.get("hot_us", 0.0)
            speedup = stats.get("speedup_x", 0.0)
            ops = stats.get("ops_per_sec", 0.0)
            print(f"  {name:24s} cold={cold_us:9.1f}us  hot={hot_us:7.1f}us  speedup={speedup:7.1f}x  ops/s={ops:10.0f}")

        # 1. Cached hot read benchmarks: < 1ms per call and >= 20x speedup over cold uncached reads
        for metric in ("dashboard_snapshot", "study_clips_query", "objective_set_assemble"):
            assert metric in benchmarks, f"Missing benchmark metric: {metric}"
            stats = benchmarks[metric]
            assert float(stats["hot_us"]) < 1000.0, f"{metric} hot latency >= 1ms: {stats}"
            assert float(stats["speedup_x"]) >= 20.0, f"{metric} speedup < 20x: {stats}"

        # 2. Writing inline diff cache: >= 50x speedup
        diff_stats = benchmarks["writing_inline_diff"]
        assert float(diff_stats["speedup_x"]) >= 50.0, (
            f"writing_inline_diff speedup < 50x: {diff_stats}"
        )

        # 3. Error classifier batch (1,000 classifications)
        err_stats = benchmarks["error_classifier_batch"]
        assert int(err_stats["batch_size"]) >= 1000
        assert float(err_stats["ops_per_sec"]) > 0

        # 4. Concurrent 4-reader + 1-writer WAL stress: zero SQLITE_BUSY or other errors
        rw = benchmarks["concurrent_rw_stress"]
        assert int(rw["readers"]) >= 4
        assert int(rw["writers"]) >= 1
        assert int(rw["total_read_ops"]) > 0
        assert int(rw["total_write_ops"]) > 0
        assert int(rw["busy_errors"]) == 0, f"SQLITE_BUSY errors occurred: {rw}"
        assert int(rw["other_errors"]) == 0, f"Unexpected DB errors occurred: {rw}"
        assert int(rw["errors"]) == 0, f"Concurrent stress reported errors: {rw}"

    def test_external_sqlite_write_bumps_data_version_for_cross_process_consistency(
        self, tmp_path: Path
    ) -> None:
        stress_db = tmp_path / "external_sync.db"
        build_stress_sqlite_db(stress_db)

        # Open a persistent reader connection simulating the running Swift app
        reader = sqlite3.connect(str(stress_db), timeout=5.0)
        try:
            dv_before = int(reader.execute("PRAGMA data_version;").fetchone()[0])
            clips_before = int(reader.execute("SELECT COUNT(*) FROM study_clips;").fetchone()[0])

            # Perform an independent external connection write (simulating Python/AGY CLI write)
            writer = sqlite3.connect(str(stress_db), timeout=5.0)
            try:
                writer.execute(
                    """
                    INSERT INTO study_clips (
                        selected_text, context_sentence, highlight_start, highlight_end,
                        meaning, skill, source_test
                    )
                    VALUES ('external_sync_probe', 'External sync probe sentence.', 0, 19, '测试', 'reading', '剑16 Test 1');
                    """
                )
                writer.commit()
            finally:
                writer.close()

            dv_after = int(reader.execute("PRAGMA data_version;").fetchone()[0])
            clips_after = int(reader.execute("SELECT COUNT(*) FROM study_clips;").fetchone()[0])
            assert dv_after > dv_before, "External write must increment PRAGMA data_version"
            assert clips_after == clips_before + 1
        finally:
            reader.close()
