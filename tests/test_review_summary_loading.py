from __future__ import annotations

import re
import sqlite3
import statistics
import time
from pathlib import Path

from conftest import (
    APP_SOURCES,
    VIEWS_DIR,
    extract_method_body,
    init_db,
    open_conn,
)
from test_design_system_lint import strip_swift_comments_and_strings

DB_DRILLS_SWIFT = APP_SOURCES / "Data" / "DatabaseManager+ReviewDrills.swift"
DB_CORE_SWIFT = APP_SOURCES / "Data" / "DatabaseManager.swift"
HIERARCHY_SWIFT = APP_SOURCES / "Data" / "ReviewRecordHierarchy.swift"
REVIEW_VIEW_SWIFT = VIEWS_DIR / "Review" / "ReviewView.swift"


def _extract_multiline_swift_string(source: str, const_name: str) -> str:
    match = re.search(
        rf"static\s+let\s+{re.escape(const_name)}\s*=\s*\"\"\"\n(.*?)\n\s*\"\"\"",
        source,
        re.DOTALL,
    )
    assert match is not None, f"Could not find multiline SQL constant {const_name}"
    return match.group(1).strip()


def _split_top_level_select_items(select_columns_sql: str) -> list[str]:
    items: list[str] = []
    depth = 0
    in_single_quote = False
    start = 0
    for idx, ch in enumerate(select_columns_sql):
        if ch == "'" and (idx == 0 or select_columns_sql[idx - 1] != "\\"):
            in_single_quote = not in_single_quote
        elif not in_single_quote:
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            elif ch == "," and depth == 0:
                items.append(select_columns_sql[start:idx].strip())
                start = idx + 1
    tail = select_columns_sql[start:].strip()
    if tail:
        items.append(tail)
    return items


def _row_transfer_bytes(rows: list[tuple[object, ...]]) -> int:
    total = 0
    for row in rows:
        for val in row:
            if val is None:
                continue
            if isinstance(val, bytes):
                total += len(val)
            elif isinstance(val, str):
                total += len(val.encode("utf-8"))
            else:
                total += 8
    return total


class TestReviewSummaryStaticRegressions:
    def test_summary_queries_do_not_select_raw_blob_columns(self) -> None:
        raw = DB_DRILLS_SWIFT.read_text(encoding="utf-8")

        writing_cols = _split_top_level_select_items(
            _extract_multiline_swift_string(raw, "writingSubmissionSummarySelectColumnsSQL")
        )
        writing_plain_cols = {c.lower() for c in writing_cols if " " not in c and "(" not in c}
        for forbidden in ("essay_text", "image_paths_json", "review_json", "prompt_text"):
            assert forbidden not in writing_plain_cols, (
                f"writingSubmissionSummarySelectColumnsSQL must not select raw column {forbidden!r}"
            )
        assert any("as prompt_snippet" in c.lower() and "substr(" in c.lower() for c in writing_cols)
        assert any("as has_review" in c.lower() and "trim(review_json" in c.lower() for c in writing_cols)

        speaking_cols = _split_top_level_select_items(
            _extract_multiline_swift_string(raw, "speakingSessionSummarySelectColumnsSQL")
        )
        speaking_plain_cols = {c.lower() for c in speaking_cols if " " not in c and "(" not in c}
        assert "review_json" not in speaking_plain_cols, (
            "speakingSessionSummarySelectColumnsSQL must not select raw column 'review_json'"
        )
        assert any("as has_review" in c.lower() and "trim(review_json" in c.lower() for c in speaking_cols)

    def test_review_view_uses_summaries_gated_detail_loads_and_memoized_menus(self) -> None:
        raw = REVIEW_VIEW_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)

        assert "SegmentRecordStore<WritingSubmissionSummary>()" in code
        assert "SegmentRecordStore<SpeakingSessionSummary>()" in code
        assert "SegmentRecordStore<WritingSubmission>()" not in code
        assert "SegmentRecordStore<SpeakingSession>()" not in code
        assert "hasSubjectiveDiagnosis" not in code
        assert "cachedMenuNodesBySegment" in code

        reload_body = extract_method_body(code, r"\bprivate\s+func\s+reloadSegmentDataAsync\b[^{]*\{")
        assert "fetchWritingSubmissionSummaries()" in reload_body
        assert "fetchSpeakingSessionSummaries()" in reload_body
        assert "fetchWritingSubmissions(" not in reload_body
        assert "fetchSpeakingSessions(" not in reload_body
        assert "loadWritingDetailAsync(" in reload_body
        assert "loadSpeakingDetailAsync(" in reload_body

        menu_body = extract_method_body(code, r"\bprivate\s+func\s+buildRecordMenuNodes\b[^{]*\{")
        assert "cachedMenuNodesBySegment[" in menu_body
        assert "buildWritingMenu(" not in menu_body
        assert "buildSpeakingMenu(" not in menu_body

        assert "writingDetailCache" in code
        assert "speakingDetailCache" in code
        assert "full.id == selectedSummary.id" not in code, (
            "ReviewView must keep WritingReviewView/SpeakingReviewView mounted across record switches instead of unmounting on id mismatch"
        )

        writing_detail_body = extract_method_body(code, r"\bprivate\s+func\s+loadWritingDetailAsync\b[^{]*\{")
        assert "fetchWritingSubmission(id:" in writing_detail_body
        assert "gate(" in writing_detail_body
        assert "writingStore.selected?.id == targetId" in writing_detail_body

        speaking_detail_body = extract_method_body(code, r"\bprivate\s+func\s+loadSpeakingDetailAsync\b[^{]*\{")
        assert "fetchSpeakingSession(id:" in speaking_detail_body
        assert "gate(" in speaking_detail_body
        assert "speakingStore.selected?.id == targetId" in speaking_detail_body

    def test_hierarchy_summary_builders_do_not_trim_review_json(self) -> None:
        raw = HIERARCHY_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)

        w_summary_body = extract_method_body(
            code, r"\bpublic\s+static\s+func\s+buildWritingMenu\s*\(\s*summaries\s*:"
        )
        assert "sub.hasReview" in w_summary_body
        assert "reviewJSON" not in w_summary_body
        assert ".trimmed" not in w_summary_body

        s_summary_body = extract_method_body(
            code, r"\bpublic\s+static\s+func\s+buildSpeakingMenu\s*\(\s*summaries\s*:"
        )
        assert "session.hasReview" in s_summary_body
        assert "reviewJSON" not in s_summary_body
        assert ".trimmed" not in s_summary_body

    def test_read_cache_stores_and_invalidates_summary_lists(self) -> None:
        raw = DB_CORE_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)
        for token in (
            "writingSubmissionSummaries",
            "writingSubmissionSummariesAll",
            "speakingSessionSummaries",
            "speakingSessionSummariesAll",
        ):
            assert code.count(token) >= 2, f"Expected {token} to be declared and cleared in ReadCache"


class TestReviewSummarySQLiteParityAndPayloadReduction:
    def test_sqlite_summary_queries_parity_and_over_90_percent_payload_reduction(self, tmp_path: Path) -> None:
        raw = DB_DRILLS_SWIFT.read_text(encoding="utf-8")
        w_full_cols = _extract_multiline_swift_string(raw, "writingSubmissionSelectColumnsSQL")
        w_sum_cols = _extract_multiline_swift_string(raw, "writingSubmissionSummarySelectColumnsSQL")
        s_full_cols = _extract_multiline_swift_string(raw, "speakingSessionSelectColumnsSQL")
        s_sum_cols = _extract_multiline_swift_string(raw, "speakingSessionSummarySelectColumnsSQL")

        db_path = tmp_path / "summary_bench.db"
        init_db(db_path)

        essay_body = (
            "In contemporary urban planning, investing in public transit infrastructure offers long-term "
            "environmental and economic benefits compared with expanding road networks for private vehicles. "
        ) * 10
        review_blob = (
            '{"overall_comment":"Well-structured response with clear progression and varied lexical resource.",'
            '"sentences":['
            + ",".join(
                f'{{"index":{i},"original":"Sentence {i} in essay.","corrected":"Improved sentence {i}."}}'
                for i in range(1, 11)
            )
            + "]}"
        )

        with open_conn(db_path) as conn:
            for idx in range(1, 51):
                task_type = "task2" if idx % 2 == 0 else "task1"
                book = 1 + (idx // 8)
                test = 1 + ((idx // 2) % 4)
                is_ungrouped = idx % 10 == 0
                test_name = "Task 2" if is_ungrouped else f"剑{book} Test {test}"
                prompt_text = (
                    f"   \n\t  Some people believe that governments should invest in public transport #{idx} "
                    "rather than constructing new highways for private automobiles in major cities."
                )
                has_review = idx % 5 != 0
                review_json = review_blob if has_review else (" \n {} \t " if idx % 10 == 5 else "")
                conn.execute(
                    """
                    INSERT INTO writing_submissions (
                        practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text,
                        word_count, duration_sec, status, band_overall, tr_score, cc_score, lr_score, gra_score,
                        review_json, capture_fingerprint, source_url, canonical_test_key, canonical_unit_key,
                        source_entity_id, attempt_status
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active');
                    """,
                    (
                        f"2026-12-{1 + (idx % 28):02d}",
                        task_type,
                        test_name,
                        prompt_text,
                        '["charts/sample_1.png","charts/sample_2.png"]' if task_type == "task1" else "[]",
                        essay_body,
                        280 + idx,
                        2100,
                        "graded" if has_review else "submitted",
                        7.0 if has_review else None,
                        7.0 if has_review else None,
                        7.0 if has_review else None,
                        7.0 if has_review else None,
                        7.0 if has_review else None,
                        review_json,
                        f"koolearn:w:{idx}",
                        f"https://liuxue.koolearn.com/ielts/write/{idx}",
                        "" if is_ungrouped else f"cambridge:{book}:test:{test}",
                        "" if is_ungrouped else task_type,
                        f"w{idx}",
                    ),
                )

                sp_review = review_blob if has_review else "{}"
                cur = conn.execute(
                    """
                    INSERT INTO speaking_sessions (
                        practiced_date, topic_title, part_scope, status,
                        band_overall, fc_score, lr_score, gra_score, p_score,
                        review_json, capture_fingerprint, source_url,
                        canonical_test_key, canonical_unit_key, source_entity_id, attempt_status
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active');
                    """,
                    (
                        f"2026-12-{1 + (idx % 28):02d}",
                        f"剑{book} Test {test}",
                        "part1_2_3" if idx % 2 == 0 else "part1",
                        "graded" if has_review else "recorded",
                        7.0 if has_review else None,
                        7.0 if has_review else None,
                        7.0 if has_review else None,
                        6.5 if has_review else None,
                        7.0 if has_review else None,
                        sp_review,
                        f"koolearn:s:{idx}",
                        f"https://liuxue.koolearn.com/ielts/speak/{idx}",
                        f"cambridge:{book}:test:{test}",
                        "part1_2_3" if idx % 2 == 0 else "part1",
                        f"s{idx}",
                    ),
                )
                sid = int(cur.lastrowid)
                parts = (1, 2, 3) if idx % 2 == 0 else (1,)
                for p in parts:
                    conn.execute(
                        "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question) VALUES (?, ?, 1, ?);",
                        (sid, p, f"Question for part {p}"),
                    )
            conn.commit()

            w_full_sql = f"SELECT {w_full_cols} FROM writing_submissions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;"
            w_sum_sql = f"SELECT {w_sum_cols} FROM writing_submissions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;"
            s_full_sql = f"SELECT {s_full_cols} FROM speaking_sessions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;"
            s_sum_sql = f"SELECT {s_sum_cols} FROM speaking_sessions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;"

            w_full_rows = conn.execute(w_full_sql).fetchall()
            w_sum_rows = conn.execute(w_sum_sql).fetchall()
            s_full_rows = conn.execute(s_full_sql).fetchall()
            s_sum_rows = conn.execute(s_sum_sql).fetchall()

            assert len(w_full_rows) == 50 and len(w_sum_rows) == 50
            assert len(s_full_rows) == 50 and len(s_sum_rows) == 50

            # Parity check for every Writing row
            for full_r, sum_r in zip(w_full_rows, w_sum_rows):
                assert sum_r[0] == full_r[0]  # id
                assert sum_r[1] == full_r[1]  # practiced_date
                assert sum_r[2] == full_r[2]  # task_type
                assert sum_r[3] == full_r[3]  # test_name
                collapsed_full = " ".join(str(full_r[4]).split())
                collapsed_snip = " ".join(str(sum_r[4]).split())
                if collapsed_full:
                    assert collapsed_snip[:20] == collapsed_full[:20]
                    assert len(str(sum_r[4])) <= 48
                else:
                    assert sum_r[4] == ""
                assert sum_r[5] == full_r[7]  # word_count
                assert sum_r[6] == full_r[9]  # status
                assert sum_r[7:12] == full_r[10:15]  # scores
                expected_has_review = 1 if str(full_r[15]).strip() not in ("", "{}") else 0
                assert sum_r[12] == expected_has_review
                assert sum_r[13:19] == full_r[16:22]  # metadata & attempt_status

            # Parity check for every Speaking row
            for full_r, sum_r in zip(s_full_rows, s_sum_rows):
                assert sum_r[0:10] == full_r[0:10]
                expected_has_review = 1 if str(full_r[10]).strip() not in ("", "{}") else 0
                assert sum_r[10] == expected_has_review
                assert sum_r[11:18] == full_r[11:18]

            # Payload reduction check
            w_full_bytes = _row_transfer_bytes(w_full_rows)
            w_sum_bytes = _row_transfer_bytes(w_sum_rows)
            s_full_bytes = _row_transfer_bytes(s_full_rows)
            s_sum_bytes = _row_transfer_bytes(s_sum_rows)

            assert w_full_bytes > 100_000, f"Expected realistic >100KB writing full payload, got {w_full_bytes}"
            assert w_sum_bytes < 12_000, f"Expected <12KB writing summary payload for 50 essays, got {w_sum_bytes}"
            assert (1.0 - w_sum_bytes / w_full_bytes) > 0.90
            assert s_sum_bytes < s_full_bytes * 0.25

            # Confirm query execution stays fast
            timings_ms: list[float] = []
            for _ in range(25):
                t0 = time.perf_counter()
                _ = conn.execute(w_sum_sql).fetchall()
                timings_ms.append((time.perf_counter() - t0) * 1000.0)
            assert statistics.median(timings_ms) < 5.0
