from __future__ import annotations

import re
import statistics
import textwrap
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
DB_DASHBOARD_SWIFT = APP_SOURCES / "Data" / "DatabaseManager+Dashboard.swift"
DB_MIGRATION_SWIFT = APP_SOURCES / "Data" / "DatabaseManager+SchemaMigration.swift"
DB_CAPTURE_SWIFT = APP_SOURCES / "Data" / "DatabaseManager+Capture.swift"
DB_CORE_SWIFT = APP_SOURCES / "Data" / "DatabaseManager.swift"
HIERARCHY_SWIFT = APP_SOURCES / "Data" / "ReviewRecordHierarchy.swift"
REVIEW_VIEW_SWIFT = VIEWS_DIR / "Review" / "ReviewView.swift"


def _extract_swift_func_multiline_string(source: str, func_name: str) -> str:
    match = re.search(
        rf"static\s+func\s+{re.escape(func_name)}\s*\([^)]*\)\s*->\s*String\s*\{{\s*\"\"\"\n(.*?)\n\s*\"\"\"",
        source,
        re.DOTALL,
    )
    assert match is not None, f"Could not find multiline SQL builder function {func_name}"
    return textwrap.dedent(match.group(1)).strip()


def _extract_multiline_swift_string(source: str, const_name: str, migration_source: str | None = None) -> str:
    match = re.search(
        rf"static\s+let\s+{re.escape(const_name)}\s*=\s*\"\"\"\n(.*?)\n\s*\"\"\"",
        source,
        re.DOTALL,
    )
    if match is not None:
        return textwrap.dedent(match.group(1)).strip()

    builder_match = re.search(
        rf"static\s+let\s+{re.escape(const_name)}\s*=\s*(?:Self\.)?(\w+)\(\s*reviewColumnSQL:\s*\"((?:[^\"\\]|\\.)*)\"\s*\)",
        source,
        re.DOTALL,
    )
    assert builder_match is not None, f"Could not find multiline SQL constant or builder call for {const_name}"
    builder_name, review_column_sql = builder_match.group(1), builder_match.group(2)
    template = _extract_swift_func_multiline_string(source, builder_name)
    resolved = template.replace(r"\(reviewColumnSQL)", review_column_sql)

    if r"speakingCoveredPartsMaskSQL(" in resolved:
        mig_src = migration_source if migration_source is not None else DB_MIGRATION_SWIFT.read_text(encoding="utf-8")
        mask_template = _extract_swift_func_multiline_string(mig_src, "speakingCoveredPartsMaskSQL")

        def _replace_mask(m: re.Match[str]) -> str:
            return mask_template.replace(r"\(sessionIdColumn)", m.group(1))

        resolved = re.sub(
            r"\\\(\s*(?:Self\.)?speakingCoveredPartsMaskSQL\(\s*sessionIdColumn:\s*\"([^\"]+)\"\s*\)\s*\)",
            _replace_mask,
            resolved,
        )

    assert r"\(" not in resolved, f"Unresolved Swift string interpolation in {const_name}: {resolved}"
    return resolved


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
        speaking_full_cols = _split_top_level_select_items(
            _extract_multiline_swift_string(raw, "speakingSessionSelectColumnsSQL")
        )
        assert len(speaking_cols) == 18 and len(speaking_full_cols) == 18
        assert speaking_cols[:10] == speaking_full_cols[:10]
        assert speaking_cols[11:] == speaking_full_cols[11:]
        assert speaking_full_cols[10].lower() == "review_json"
        assert "as covered_parts_mask" in speaking_cols[17].lower()

        speaking_plain_cols = {c.lower() for c in speaking_cols if " " not in c and "(" not in c}
        assert "review_json" not in speaking_plain_cols, (
            "speakingSessionSummarySelectColumnsSQL must not select raw column 'review_json'"
        )
        assert any("as has_review" in c.lower() and "trim(review_json" in c.lower() for c in speaking_cols)

        dash_raw = DB_DASHBOARD_SWIFT.read_text(encoding="utf-8")
        mig_raw = DB_MIGRATION_SWIFT.read_text(encoding="utf-8")
        cap_raw = DB_CAPTURE_SWIFT.read_text(encoding="utf-8")
        inline_mask_token = "MAX(CASE WHEN st.part = 1 THEN 1 ELSE 0 END)"
        assert raw.count(inline_mask_token) == 0
        assert dash_raw.count(inline_mask_token) == 0
        assert mig_raw.count(inline_mask_token) == 1
        assert 'Self.speakingCoveredPartsMaskSQL(sessionIdColumn: "speaking_sessions.id")' in raw
        assert dash_raw.count('Self.speakingCoveredPartsMaskSQL(sessionIdColumn: "ss.id")') == 3
        assert mig_raw.count('Self.speakingCoveredPartsMaskSQL(sessionIdColumn: "ss.id")') == 1

        for obj_inline_mask_token in (
            "MAX(CASE WHEN qi.part = 1 THEN 1 ELSE 0 END)",
            "MAX(CASE WHEN part = 1 THEN 1 ELSE 0 END)",
        ):
            assert dash_raw.count(obj_inline_mask_token) == 0
            assert mig_raw.count(obj_inline_mask_token) == 0
            assert cap_raw.count(obj_inline_mask_token) == 0
        assert mig_raw.count(r"MAX(CASE WHEN \(column) = 1 THEN 1 ELSE 0 END)") == 1
        assert dash_raw.count('DatabaseManager.objectiveCoveredPartsMaskSQL(column: "qi.part")') == 1
        assert mig_raw.count('Self.objectiveCoveredPartsMaskSQL(column: "qi.part")') == 1
        assert cap_raw.count('Self.objectiveCoveredPartsMaskSQL(column: "part")') == 1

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
                        7.0 if has_review else None,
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

    def test_inspect_review_drills_static_contract_query_plan_parity_and_payload_reduction(
        self, tmp_path: Path
    ) -> None:
        raw = DB_DRILLS_SWIFT.read_text(encoding="utf-8")
        inspect_body = extract_method_body(raw, r"\bpublic\s+func\s+inspectReviewDrills\s*\(")

        # Static regressions: no unconditional essay_text / review_json / full speaking_turns scan
        assert "SELECT id, test_name, essay_text, status, review_json, practiced_date FROM writing_submissions" not in inspect_body
        assert "SELECT id, session_id, part, examiner_question, model_answer_text, user_transcript, analysis_json FROM speaking_turns;" not in inspect_body
        assert "SELECT id, topic_title, practiced_date, status, review_json FROM speaking_sessions" not in inspect_body
        assert "TRIM(review_json, ' ' || char(9, 10, 13)) NOT IN ('', '{}') THEN 1 ELSE 0 END AS has_review" in inspect_body
        assert "HAVING MAX(CASE WHEN TRIM(analysis_json) != '' AND TRIM(analysis_json) != '{}' THEN 1 ELSE 0 END) = 1;" in inspect_body
        assert "SELECT id, essay_text FROM writing_submissions WHERE id IN (" in inspect_body
        assert "SELECT session_id, id FROM speaking_turns WHERE session_id IN (" in inspect_body
        assert "SELECT id, part, examiner_question, model_answer_text, user_transcript FROM speaking_turns WHERE id IN (" in inspect_body
        assert "if submittedOnly {" in inspect_body

        db_path = tmp_path / "inspect_drills_parity.db"
        init_db(db_path)

        essay_blob = ("Urban transit systems lower carbon footprints and ease congestion across major cities. ") * 25
        review_blob = '{"overall_comment":"' + ("Comprehensive band 7 review detail. " * 40) + '"}'
        analysis_blob = '{"fluency":"' + ("Detailed turn-level speaking diagnosis. " * 30) + '"}'
        transcript_blob = ("I generally prefer traveling by train because it is comfortable and predictable. ") * 10
        model_blob = ("When it comes to long-distance travel, I tend to favour rail networks for reliability. ") * 10

        with open_conn(db_path) as conn:
            # Verify SQLite uses idx_sturns_closed_loop_cover for the grouped analyzed-session query
            analyzed_sql = (
                "SELECT session_id FROM speaking_turns GROUP BY session_id "
                "HAVING MAX(CASE WHEN TRIM(analysis_json) != '' AND TRIM(analysis_json) != '{}' THEN 1 ELSE 0 END) = 1;"
            )
            plan_rows = conn.execute(f"EXPLAIN QUERY PLAN {analyzed_sql}").fetchall()
            plan_text = " ".join(str(r[-1]) for r in plan_rows)
            assert "idx_sturns_closed_loop_cover" in plan_text, f"Expected covering index in plan: {plan_rows}"

            # Seed 30 writing submissions and 30 speaking sessions (only 2 each have drills)
            writing_with_drills: set[int] = set()
            speaking_with_drills: set[int] = set()
            submitted_turn_ids: set[int] = set()
            for idx in range(1, 31):
                if idx == 1:
                    w_rev, w_status = " \n\t {} \r ", "submitted"
                elif idx % 4 == 0:
                    w_rev, w_status = review_blob, "submitted"
                elif idx % 3 == 0:
                    w_rev, w_status = review_blob, "graded"
                else:
                    w_rev, w_status = "", "submitted"
                wid = int(
                    conn.execute(
                        """
                        INSERT INTO writing_submissions (
                            practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text,
                            word_count, duration_sec, status, review_json, attempt_status
                        ) VALUES (?, 'task2', ?, 'Prompt', '[]', ?, 280, 1800, ?, ?, 'active');
                        """,
                        (f"2026-12-{1 + (idx % 28):02d}", f"Writing #{idx}", essay_blob, w_status, w_rev),
                    ).lastrowid
                )
                if idx in (3, 6):
                    writing_with_drills.add(wid)

                if idx == 1:
                    s_rev, s_status = " \n\t {} \r ", "recorded"
                elif idx % 3 == 0:
                    s_rev, s_status = review_blob, "graded"
                else:
                    s_rev, s_status = "{}", "recorded"
                sid = int(
                    conn.execute(
                        """
                        INSERT INTO speaking_sessions (
                            practiced_date, topic_title, part_scope, status, review_json, attempt_status
                        ) VALUES (?, ?, 'part1_2_3', ?, ?, 'active');
                        """,
                        (f"2026-12-{1 + (idx % 28):02d}", f"Speaking #{idx}", s_status, s_rev),
                    ).lastrowid
                )
                if idx in (3, 6):
                    speaking_with_drills.add(sid)
                for p in (1, 2, 3):
                    turn_analysis = "   {}   " if idx == 1 else (analysis_blob if (idx % 2 == 0 and p == 1) else "{}")
                    tid = int(
                        conn.execute(
                            """
                            INSERT INTO speaking_turns (
                                session_id, part, turn_order, examiner_question, user_transcript,
                                analysis_json, model_answer_text
                            ) VALUES (?, ?, 1, ?, ?, ?, ?);
                            """,
                            (sid, p, f"Examiner Q {idx}-{p}", transcript_blob, turn_analysis, model_blob),
                        ).lastrowid
                    )
                    if idx == 3 and p == 1:
                        submitted_turn_ids.add(tid)
            conn.commit()

            # Legacy full-scan queries
            old_w = conn.execute(
                "SELECT id, test_name, essay_text, status, review_json, practiced_date "
                "FROM writing_submissions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;"
            ).fetchall()
            old_st = conn.execute(
                "SELECT id, session_id, part, examiner_question, model_answer_text, user_transcript, analysis_json "
                "FROM speaking_turns;"
            ).fetchall()
            old_ss = conn.execute(
                "SELECT id, topic_title, practiced_date, status, review_json "
                "FROM speaking_sessions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;"
            ).fetchall()

            # New projected + lazy queries
            new_w = conn.execute(
                "SELECT id, test_name, status, "
                "CASE WHEN TRIM(review_json, ' ' || char(9, 10, 13)) NOT IN ('', '{}') THEN 1 ELSE 0 END AS has_review, "
                "practiced_date FROM writing_submissions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;"
            ).fetchall()
            w_ph = ",".join("?" for _ in writing_with_drills)
            new_essays = conn.execute(
                f"SELECT id, essay_text FROM writing_submissions WHERE id IN ({w_ph});",
                sorted(writing_with_drills),
            ).fetchall()

            new_analyzed = conn.execute(analyzed_sql).fetchall()
            new_ss = conn.execute(
                "SELECT id, topic_title, practiced_date, status, "
                "CASE WHEN TRIM(review_json, ' ' || char(9, 10, 13)) NOT IN ('', '{}') THEN 1 ELSE 0 END AS has_review "
                "FROM speaking_sessions WHERE attempt_status = 'active' ORDER BY practiced_date DESC, id DESC;"
            ).fetchall()
            s_ph = ",".join("?" for _ in speaking_with_drills)
            new_turn_ids = conn.execute(
                f"SELECT session_id, id FROM speaking_turns WHERE session_id IN ({s_ph});",
                sorted(speaking_with_drills),
            ).fetchall()
            t_ph = ",".join("?" for _ in submitted_turn_ids)
            new_turn_meta = conn.execute(
                f"SELECT id, part, examiner_question, model_answer_text, user_transcript FROM speaking_turns WHERE id IN ({t_ph});",
                sorted(submitted_turn_ids),
            ).fetchall()

            # Exact parity checks
            old_w_graded = {
                r[0]: (r[3] == "graded" or (r[4].strip() not in ("", "{}")) or r[0] in writing_with_drills)
                for r in old_w
            }
            new_w_graded = {
                r[0]: (r[2] == "graded" or bool(r[3]) or r[0] in writing_with_drills)
                for r in new_w
            }
            assert new_w_graded == old_w_graded
            assert dict(new_essays) == {r[0]: r[2] for r in old_w if r[0] in writing_with_drills}

            old_analyzed_set = {r[1] for r in old_st if r[6].strip() not in ("", "{}")}
            new_analyzed_set = {r[0] for r in new_analyzed}
            assert new_analyzed_set == old_analyzed_set

            old_s_graded = {
                r[0]: (
                    r[3] == "graded"
                    or (r[4].strip() not in ("", "{}"))
                    or r[0] in old_analyzed_set
                    or r[0] in speaking_with_drills
                )
                for r in old_ss
            }
            new_s_graded = {
                r[0]: (
                    r[3] == "graded"
                    or bool(r[4])
                    or r[0] in new_analyzed_set
                    or r[0] in speaking_with_drills
                )
                for r in new_ss
            }
            assert new_s_graded == old_s_graded

            old_turn_ids_for_drills = {(r[1], r[0]) for r in old_st if r[1] in speaking_with_drills}
            assert set(new_turn_ids) == old_turn_ids_for_drills
            old_meta_for_submitted = {
                r[0]: (r[2], r[3], r[4], r[5]) for r in old_st if r[0] in submitted_turn_ids
            }
            assert {r[0]: r[1:] for r in new_turn_meta} == old_meta_for_submitted

            # Payload reduction check (>90% reduction for both submittedOnly=False and submittedOnly=True)
            old_bytes = _row_transfer_bytes(old_w) + _row_transfer_bytes(old_st) + _row_transfer_bytes(old_ss)
            new_bytes_not_sub = (
                _row_transfer_bytes(new_w)
                + _row_transfer_bytes(new_essays)
                + _row_transfer_bytes(new_analyzed)
                + _row_transfer_bytes(new_ss)
                + _row_transfer_bytes(new_turn_ids)
            )
            new_bytes_sub = new_bytes_not_sub + _row_transfer_bytes(new_turn_meta)
            assert old_bytes > 200_000
            assert (1.0 - new_bytes_not_sub / old_bytes) > 0.90
            assert (1.0 - new_bytes_sub / old_bytes) > 0.90
