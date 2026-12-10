from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
CLI_BIN = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"

SAMPLE_ESSAY = (
    "The share of commuters using public transit in Harbor City is rising very fast. "
    "The subway share and light rail share climbed repeatedly "
    "with subway share reaching 80% in 2000s and light rail share reaching 65% in 2010s. "
    "The express bus share increased from 1990 to 2005 and decreased from 2005 to 2010, "
    "then increased to highest proprotion about 55% in 2020. "
    "Before 2005, the subway share risen most quickly which makes the share fo it move from third to first. "
    "Basically, with the share of commuters using public transit going high, "
    "the average daily commute time per worker decreased repeatedly. "
    "The curve of it before 2005 dropped most quickly and turned slowly after 2010, "
    "which has clear link with the share of commuters using publc transit. "
    "They all showed mostly fast speed before 2005 and mostly slow speed after 2010. "
    "Better transit helps citizens save money and spend more evenings with their families."
)

SAMPLE_LEGACY_FEEDBACK_MD = """## 总体诊断（Overall 5.0）

本次合成样本用时 17 分钟、字数 156 词（满足 ≥150 词底线），准确看出了两张折线图的核心反向联动。但全文存在四个硬伤：**整篇未分段**、**缺失图二全部数据**、**全篇时态混乱与拼写失误**、以及**结尾主观脑补**。

## 四项评分与核心扣分点

- **TA（5.0）**：未改写题干作引言，缺少独立 Overview 段；将具体年份误写为年代 `2000s` / `2010s`。
- **CC（5.0）**：全文 156 词挤在同一自然段内；使用口语衔接词 `Basically` 以及不自然指代 `The curve of it`、`They all`。
- **LR（5.0）**：出现 3 处明显拼错（`proprotion` → `proportion`、`fo` → `of`、`publc` → `public`）；误用 `repeatedly`。
- **GRA（5.0）**：历史时间段误用现在时（`is rising`、`makes`、`has`、`helps`）；出现 `risen`、`turned slowly` 等错误。

## 逐句纠错与 Band 7+ 升档改写

- **P1**："The share of commuters using public transit in Harbor City is rising very fast." → "The two line graphs illustrate the proportion of commuters using three public transit modes and the average daily commute time in Harbor City between 1990 and 2020."（开篇应改写题干并用一般现在时引出图表主题）
- **P1**："The subway share and light rail share climbed repeatedly with subway share reaching 80% in 2000s and light rail share reaching 65% in 2010s." → "Usage of both the subway and light rail rose steadily throughout the period, reaching 80% in 2000 and 65% in 2010 respectively."（改掉误用 `repeatedly`，修正年代为精准年份）
- **P1**："then increased to highest proprotion about 55% in 2020." → "before climbing to a peak of approximately 55% by 2020."（修正拼写 `proprotion` → `proportion`，补全冠词并升档）
- **P1**："Before 2005, the subway share risen most quickly which makes the share fo it move from third to first." → "Before 2005, subway adoption experienced the sharpest surge, climbing from 12% in 1990 to 72% in 2005 and overtaking both other modes from third place to first."（修复 `risen` 与 `makes`，修正拼写 `fo` → `of`）
- **P1**："the average daily commute time per worker decreased repeatedly." → "Meanwhile, average daily commute time fell steeply from 62 minutes in 1990 to 38 minutes in 2005."（用具体起止数据替换空泛描述）
- **P1**："The curve of it before 2005 dropped most quickly and turned slowly after 2010, which has clear link with the share of commuters using publc transit." → "The decline then slowed considerably, plateauing at around 34 minutes between 2010 and 2015 before edging down to roughly 31 minutes in 2020."（修正 `turned slowly` 词性错误与 `publc` 拼写错误）
- **P1**："They all showed mostly fast speed before 2005 and mostly slow speed after 2010." → "Overall, both charts experienced their most rapid shifts in the first fifteen years before stabilising considerably after 2010."（修正生硬搭配）
- **P1**："Better transit helps citizens save money and spend more evenings with their families." → "Overall, the dramatic rise in public transit usage coincided with a substantial reduction in daily commuting times."（Task 1 严禁图外脑补）

## Band 7.0 示范重构（标准四段式，184 词）

**Paragraph 1（改写引言）**：The two line graphs compare the proportion of commuters using three public transit modes and the average number of minutes spent commuting per day in Harbor City from 1990 to 2020.

**Paragraph 2（Overview 核心概览）**：Overall, usage of all three transit modes grew markedly over the three decades, with subway and light rail networks recording the strongest gains. Over the same period, daily commute time dropped sharply, with the fastest shifts in both charts occurring prior to 2005.

**Paragraph 3（图一：三类公交对比）**：In 1990, express buses were the most common option at 35%, followed by light rail at 20%, whereas only 12% of commuters rode the subway. Subway adoption then surged dramatically, overtaking the other two options to hit 72% in 2005 and 80% by 2015. Light rail rose steadily from 20% to 50% in 2005 and reached 65% in 2010. By contrast, express bus ridership climbed to 52% in 2005, dipped slightly to roughly 46% in 2010, and ended at approximately 55% in 2020.

**Paragraph 4（图二：通勤时长变化）**：Meanwhile, average daily commute time fell steeply from 62 minutes in 1990 to 38 minutes in 2005. The decline then slowed considerably, remaining stable at around 34 minutes between 2010 and 2015 before edging down to roughly 31 minutes in 2020.

## 下次 Task 1 提分硬规矩（立即可涨 1.0–1.5 分）

- **强制四段式**：引言（1句改写）+ Overview（2句无数据总趋势）+ 主体一（图一极值与对比）+ 主体二（图二关键节点与平台期）。
- **每张图至少报 4–5 个锚点数据**：起点、拐点/交点、平台期、终点缺一不可。
- **时态锁死+末 2 分钟查拼写**：起止年份均在过去时全程用一般过去时，交卷前专查低级拼写失误。
"""


def _build_valid_review_payload() -> dict[str, Any]:
    s1_rw = (
        "The two line graphs illustrate the proportion of commuters using three public transit modes "
        "and the average daily commute time in Harbor City between 1990 and 2020."
    )
    s2_rw = (
        "Usage of both the subway and light rail rose steadily throughout the period, "
        "reaching 80% in 2000 and 65% in 2010 respectively."
    )
    s3_rw = (
        "By contrast, express bus ridership rose from 35% in 1990 to 52% in 2005, "
        "dipped slightly to roughly 46% in 2010, before climbing to a peak of approximately 55% by 2020."
    )
    return {
        "schema_version": 1,
        "structural_tag": "整篇未分段",
        "executive_diagnosis": "准确抓住两图反向趋势与 2005 年前后转折，但因整篇未分段、缺失图二数值及基础语法拼写失误锁在 5.0。",
        "criteria": [
            {
                "code": "TA",
                "score": 5.0,
                "summary": "缺少独立 Overview 与图二数据锚点，具体年份误写作年代且尾句主观臆测。",
                "code_tokens": ["2000s → 2000", "2010s → 2010", "缺 62m/38m/34m/31m"],
            },
            {
                "code": "CC",
                "score": 5.0,
                "summary": "156 词挤在单一自然段内，口语过渡与生硬指代拉低连贯度。",
                "code_tokens": ["1 段 → 4 段", "Basically", "The curve of it"],
            },
            {
                "code": "LR",
                "score": 5.0,
                "summary": "存在 3 处拼写失误与高频词重复，share 重复过多。",
                "code_tokens": ["proprotion → proportion", "fo → of", "publc → public", "repeatedly → steadily"],
            },
            {
                "code": "GRA",
                "score": 5.0,
                "summary": "历史数据混用现在时，过去分词误作谓语且系动词误接副词。",
                "code_tokens": ["is rising → rose", "risen → rose", "turned slowly → slowed"],
            },
        ],
        "sentences": [
            {
                "index": 1,
                "paragraph_index": 1,
                "original": "The share of commuters using public transit in Harbor City is rising very fast.",
                "inline_fixes": [
                    {
                        "original_slice": "is rising very fast",
                        "replacement": "rose rapidly",
                        "category": "grammar",
                    }
                ],
                "band7_rewrite": s1_rw,
                "rationale": "开篇改写题干并用一般现在时引出两张图表，避免口语化现在进行时。",
                "clippable_phrases": [
                    {
                        "phrase": "the proportion of commuters using",
                        "context": s1_rw,
                        "meaning_hint": "使用……的通勤者比例",
                    }
                ],
            },
            {
                "index": 2,
                "paragraph_index": 1,
                "original": (
                    "The subway share and light rail share climbed repeatedly "
                    "with subway share reaching 80% in 2000s and light rail share reaching 65% in 2010s."
                ),
                "inline_fixes": [
                    {
                        "original_slice": "repeatedly",
                        "replacement": "steadily",
                        "category": "lexical",
                    },
                    {
                        "original_slice": "2000s",
                        "replacement": "2000",
                        "category": "task_data",
                    },
                    {
                        "original_slice": "2010s",
                        "replacement": "2010",
                        "category": "task_data",
                    },
                ],
                "band7_rewrite": s2_rw,
                "rationale": "替换误用副词 repeatedly，纠正精准年份并用 respectively 合并句式。",
                "clippable_phrases": [
                    {
                        "phrase": "rose steadily",
                        "context": s2_rw,
                        "meaning_hint": "稳步上升（替换 repeatedly）",
                    },
                    {
                        "phrase": "throughout the period",
                        "context": s2_rw,
                        "meaning_hint": "在整个时间段内",
                    },
                ],
            },
            {
                "index": 3,
                "paragraph_index": 1,
                "original": (
                    "The express bus share increased from 1990 to 2005 and decreased from 2005 to 2010, "
                    "then increased to highest proprotion about 55% in 2020."
                ),
                "inline_fixes": [
                    {
                        "original_slice": "highest proprotion",
                        "replacement": "a peak of",
                        "category": "spelling",
                    }
                ],
                "band7_rewrite": s3_rw,
                "rationale": "修正 proprotion 拼写与最高级缺冠词，补齐起点与回调数据。",
                "clippable_phrases": [
                    {
                        "phrase": "climbing to a peak of",
                        "context": s3_rw,
                        "meaning_hint": "攀升至……峰值",
                    }
                ],
            },
        ],
        "model_essay": {
            "title": "Band 7.0 示范重构",
            "word_count": 184,
            "paragraph_count": 4,
            "paragraphs": [
                {
                    "role_label": "引言",
                    "role_kind": "intro",
                    "text": "The two line graphs compare the proportion of commuters using three public transit modes and the average number of minutes spent commuting per day in Harbor City from 1990 to 2020.",
                    "highlights": ["compare the proportion of"],
                },
                {
                    "role_label": "Overview",
                    "role_kind": "overview",
                    "text": "Overall, usage of all three transit modes grew markedly over the three decades, with subway and light rail networks recording the strongest gains. Over the same period, daily commute time dropped sharply, with the fastest shifts in both charts occurring prior to 2005.",
                    "highlights": ["grew markedly", "strongest gains", "prior to 2005"],
                },
                {
                    "role_label": "图一主体",
                    "role_kind": "body1",
                    "text": "In 1990, express buses were the most common option at 35%, followed by light rail at 20%, whereas only 12% of commuters rode the subway. Subway adoption then surged dramatically, overtaking the other two options to hit 72% in 2005 and 80% by 2015. Light rail rose steadily from 20% to 50% in 2005 and reached 65% in 2010. By contrast, express bus ridership climbed to 52% in 2005, dipped slightly to roughly 46% in 2010, and ended at approximately 55% in 2020.",
                    "highlights": ["surged dramatically", "dipped slightly"],
                },
                {
                    "role_label": "图二主体",
                    "role_kind": "body2",
                    "text": "Meanwhile, average daily commute time fell steeply from 62 minutes in 1990 to 38 minutes in 2005. The decline then slowed considerably, remaining stable at around 34 minutes between 2010 and 2015 before edging down to roughly 31 minutes in 2020.",
                    "highlights": ["fell steeply", "edging down to"],
                },
            ],
        },
        "next_rules": [
            {
                "title": "强制四段式结构",
                "detail": "引言（1 句改写）+ Overview（2 句无数据总趋势）+ 图一主体 + 图二主体。",
            },
            {
                "title": "每张图至少报 4–5 个锚点数据",
                "detail": "起点、拐点、平台期与终点缺一不可，核对具体年份与年代。",
            },
            {
                "title": "过去时锁死 + 末 2 分钟查拼写",
                "detail": "历史图表全程用一般过去时，交卷前专查 proprotion / publc / fo 类拼错。",
            },
        ],
    }


def _run_init_db(db_path: Path) -> None:
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    res = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    assert res.returncode == 0, f"init_db.py failed:\n{res.stdout}\n{res.stderr}"


def _run_cli_raw(
    args: list[str],
    db_path: Path,
    stdin_text: str = "",
) -> subprocess.CompletedProcess[str]:
    assert CLI_BIN.exists(), f"ielts-cli binary not built: {CLI_BIN}"
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    return subprocess.run(
        [str(CLI_BIN), *args],
        input=stdin_text,
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )


def _run_cli_json(
    args: list[str],
    db_path: Path,
    stdin_payload: Any = None,
) -> dict[str, Any]:
    stdin_text = "" if stdin_payload is None else (
        stdin_payload if isinstance(stdin_payload, str) else json.dumps(stdin_payload, ensure_ascii=False)
    )
    res = _run_cli_raw(args, db_path, stdin_text=stdin_text)
    assert res.returncode == 0, (
        f"ielts-cli {' '.join(args)} failed (rc={res.returncode})\n"
        f"stdout: {res.stdout}\nstderr: {res.stderr}"
    )
    return json.loads(res.stdout)


def _open_conn(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.execute("PRAGMA foreign_keys = ON;")
    conn.execute("PRAGMA busy_timeout = 5000;")
    return conn


def _seed_graded_essay(
    db_path: Path,
    *,
    task_type: str = "task1",
    test_name: str = "剑16",
    essay_text: str = SAMPLE_ESSAY,
    feedback_md: str = SAMPLE_LEGACY_FEEDBACK_MD,
    review_json: str = "{}",
    status: str = "graded",
) -> int:
    with _open_conn(db_path) as conn:
        cur = conn.execute(
            """
            INSERT INTO writing_submissions (
                task_type, test_name, prompt_text, image_path, essay_text,
                word_count, duration_sec, status, band_overall, tr_score, cc_score,
                lr_score, gra_score, feedback_md, review_json, graded_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            (
                task_type,
                test_name,
                "The charts below show changes in public transit ridership and average daily commute times in Harbor City.",
                "attachments/images/sample.png" if task_type == "task1" else "",
                essay_text,
                len(essay_text.split()),
                1020,
                status,
                5.0 if status == "graded" else None,
                5.0 if status == "graded" else None,
                5.0 if status == "graded" else None,
                5.0 if status == "graded" else None,
                5.0 if status == "graded" else None,
                feedback_md,
                review_json,
                "2026-12-05 10:49:14" if status == "graded" else None,
            ),
        )
        conn.commit()
        assert cur.lastrowid is not None
        return int(cur.lastrowid)


def _immutable_snapshot_hash(db_path: Path, sub_id: int) -> str:
    with _open_conn(db_path) as conn:
        row = conn.execute(
            """
            SELECT task_type, test_name, prompt_text, image_path, essay_text,
                   word_count, duration_sec, status, band_overall, tr_score,
                   cc_score, lr_score, gra_score, feedback_md
            FROM writing_submissions WHERE id = ?;
            """,
            (sub_id,),
        ).fetchone()
    assert row is not None
    return hashlib.sha256(json.dumps(list(row), ensure_ascii=False).encode("utf-8")).hexdigest()


class TestWritingReviewMigrationAndRoundTrip:
    def test_swift_database_manager_auto_migrates_v5_table_on_inspect(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_v5_swift.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            conn.executescript(
                """
                DROP TABLE writing_submissions;
                CREATE TABLE writing_submissions (
                    id            INTEGER PRIMARY KEY AUTOINCREMENT,
                    task_type     TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
                    test_name     TEXT DEFAULT '',
                    prompt_text   TEXT NOT NULL,
                    image_path    TEXT DEFAULT '',
                    extra_image_paths_json TEXT NOT NULL DEFAULT '[]',
                    essay_text    TEXT NOT NULL,
                    word_count    INTEGER NOT NULL,
                    duration_sec  INTEGER DEFAULT 0,
                    status        TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
                    band_overall  REAL,
                    tr_score      REAL,
                    cc_score      REAL,
                    lr_score      REAL,
                    gra_score     REAL,
                    feedback_md          TEXT DEFAULT '',
                    created_at           TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
                    graded_at            TEXT,
                    capture_fingerprint  TEXT NOT NULL DEFAULT '',
                    source_url           TEXT NOT NULL DEFAULT ''
                );
                UPDATE settings SET value = '5.0' WHERE key = 'schema_version';
                PRAGMA user_version = 501;
                """
            )
            conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, essay_text, word_count,
                    duration_sec, status, band_overall, tr_score, cc_score, lr_score, gra_score, feedback_md
                )
                VALUES ('task1', '剑16', 'Prompt', ?, 156, 1020, 'graded', 5.0, 5.0, 5.0, 5.0, 5.0, ?);
                """,
                (SAMPLE_ESSAY, SAMPLE_LEGACY_FEEDBACK_MD),
            )
            conn.execute("PRAGMA foreign_keys = ON;")
            conn.commit()

        inspected = _run_cli_json(["writing-review-inspect", "--db", str(db_path), "--id", "1"], db_path)
        assert inspected["has_review_json"] is False
        assert inspected["review_source"] == "fallback"
        assert inspected["alignment_errors"] == []

        with _open_conn(db_path) as conn:
            cols = {r[1] for r in conn.execute("PRAGMA table_info(writing_submissions);").fetchall()}
            assert "review_json" in cols
            assert conn.execute("PRAGMA user_version;").fetchone() == (800,)
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("8.0",)

    def test_review_json_update_and_inspect_round_trip_preserves_immutable_fields(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "roundtrip.db"
        _run_init_db(db_path)
        sub1_id = _seed_graded_essay(db_path, task_type="task1", test_name="剑16")
        sub2_id = _seed_graded_essay(
            db_path,
            task_type="task2",
            test_name="剑17 Task 2",
            essay_text="Public transport should be funded generously by governments.",
            feedback_md="",
            status="submitted",
        )

        before_hash = _immutable_snapshot_hash(db_path, sub1_id)
        payload = _build_valid_review_payload()
        payload_file = tmp_path / "review.json"
        payload_file.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")

        updated = _run_cli_json(
            [
                "writing-review-update",
                "--db",
                str(db_path),
                "--id",
                str(sub1_id),
                "--review-json-file",
                str(payload_file),
            ],
            db_path,
        )
        assert updated["id"] == sub1_id
        assert updated["updated"] is True
        assert updated["has_review_json"] is True
        assert updated["review_source"] == "structured"
        assert updated["alignment_errors"] == []

        # Immutable essay/prompt/scores/feedback_md MUST remain byte-identical
        assert _immutable_snapshot_hash(db_path, sub1_id) == before_hash

        inspected = _run_cli_json(
            ["writing-review-inspect", "--db", str(db_path), "--id", str(sub1_id)],
            db_path,
        )
        assert inspected["submission"]["primary_criterion_code"] == "TA"
        assert inspected["has_review_json"] is True
        assert inspected["review_source"] == "structured"
        assert inspected["alignment_errors"] == []

        review = inspected["effective_review"]
        assert review["schema_version"] == 1
        assert review["structural_tag"] == "整篇未分段"
        assert len(review["criteria"]) == 4
        assert [c["code"] for c in review["criteria"]] == ["TA", "CC", "LR", "GRA"]
        assert len(review["sentences"]) == 3
        assert review["sentences"][1]["inline_fixes"][0]["original_slice"] == "repeatedly"
        assert review["sentences"][1]["inline_fixes"][0]["replacement"] == "steadily"
        assert review["sentences"][1]["inline_fixes"][1]["category"] == "task_data"
        assert review["model_essay"]["paragraph_count"] == 4
        assert review["model_essay"]["word_count"] == 184
        assert len(review["next_rules"]) == 3

        # Ungraded Task 2 submission has primary_criterion_code == TR and effective_review == None
        inspected2 = _run_cli_json(
            ["writing-review-inspect", "--db", str(db_path), "--id", str(sub2_id)],
            db_path,
        )
        assert inspected2["submission"]["primary_criterion_code"] == "TR"
        assert inspected2["has_review_json"] is False
        assert inspected2["review_source"] == "none"
        assert inspected2["effective_review"] is None

        # List mode without --id returns both submissions
        listing = _run_cli_json(["writing-review-inspect", "--db", str(db_path)], db_path)
        assert listing["count"] == 2
        assert len(listing["items"]) == 2

    def test_update_rejects_malformed_json_and_missing_id(self, tmp_path: Path) -> None:
        db_path = tmp_path / "invalid_update.db"
        _run_init_db(db_path)
        sub_id = _seed_graded_essay(db_path)

        bad_json = _run_cli_raw(
            ["writing-review-update", "--db", str(db_path), "--id", str(sub_id)],
            db_path,
            stdin_text="{not valid json",
        )
        assert bad_json.returncode != 0

        missing = _run_cli_raw(
            ["writing-review-update", "--db", str(db_path), "--id", "9999"],
            db_path,
            stdin_text="{}",
        )
        assert missing.returncode != 0


class TestWritingReviewVerbatimAlignment:
    def test_validate_alignment_detects_sentence_inline_clip_and_highlight_mismatches(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "alignment.db"
        _run_init_db(db_path)
        sub_id = _seed_graded_essay(db_path)

        broken = _build_valid_review_payload()
        # 1) Mutate sentence 3 original (silently "fixing" typo proprotion -> proportion breaks verbatim alignment)
        broken["sentences"][2]["original"] = broken["sentences"][2]["original"].replace("proprotion", "proportion")
        # 2) Break inline_fix original_slice on sentence 1
        broken["sentences"][0]["inline_fixes"].append(
            {"original_slice": "does not exist", "replacement": "fixed", "category": "lexical"}
        )
        # 3) Break clippable phrase contiguity against band7_rewrite
        broken["sentences"][0]["clippable_phrases"].append(
            {
                "phrase": "non-existent rewrite phrase",
                "context": broken["sentences"][0]["band7_rewrite"],
                "meaning_hint": "bad phrase",
            }
        )
        # 4) Break model essay highlight
        broken["model_essay"]["paragraphs"][0]["highlights"].append("phrase missing from paragraph")

        updated = _run_cli_json(
            ["writing-review-update", "--db", str(db_path), "--id", str(sub_id)],
            db_path,
            stdin_payload=broken,
        )
        errors = updated["alignment_errors"]
        assert len(errors) >= 4
        joined = "\n".join(errors)
        assert "not a verbatim substring of essay_text" in joined
        assert "does not exist" in joined
        assert "non-existent rewrite phrase" in joined
        assert "phrase missing from paragraph" in joined


class TestLegacyMarkdownFallback:
    def test_legacy_feedback_md_parses_sections_cleanly_without_fragment_anchors(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "legacy_fallback.db"
        _run_init_db(db_path)
        sub_id = _seed_graded_essay(db_path, review_json="{}")

        inspected = _run_cli_json(
            ["writing-review-inspect", "--db", str(db_path), "--id", str(sub_id)],
            db_path,
        )
        assert inspected["has_review_json"] is False
        assert inspected["review_source"] == "fallback"
        assert inspected["alignment_errors"] == []

        review = inspected["effective_review"]
        assert review is not None
        assert review["structural_tag"] == "整篇未分段"
        assert "156 词" in review["executive_diagnosis"]

        # Criteria parsed cleanly with merged code_tokens and zero leakage into sentences
        criteria = review["criteria"]
        assert [c["code"] for c in criteria] == ["TA", "CC", "LR", "GRA"]
        assert all(c["score"] == 5.0 for c in criteria)
        lr_tokens = next(c["code_tokens"] for c in criteria if c["code"] == "LR")
        assert "proprotion → proportion" in lr_tokens

        # Sentences match all 8 verbatim essay sentences — NEVER garbage criteria fragments like "Basically" or "The curve of it"
        sentences = review["sentences"]
        assert len(sentences) == 8
        originals = [s["original"] for s in sentences]
        assert "Basically" not in originals
        assert "The curve of it" not in originals
        assert all(orig in SAMPLE_ESSAY for orig in originals)
        assert all(s["band7_rewrite"] for s in sentences)

        # Inline spelling fixes extracted only when verbatim present in the essay sentence
        s3_fixes = sentences[2]["inline_fixes"]
        assert any(f["original_slice"] == "proprotion" and f["replacement"] == "proportion" for f in s3_fixes)
        s4_fixes = sentences[3]["inline_fixes"]
        assert any(f["original_slice"] == "fo" and f["replacement"] == "of" for f in s4_fixes)

        # Model essay & next rules parsed cleanly
        model = review["model_essay"]
        assert model["paragraph_count"] == 4
        assert [p["role_kind"] for p in model["paragraphs"]] == ["intro", "overview", "body1", "body2"]
        assert model["word_count"] >= 170
        assert len(review["next_rules"]) == 3

    def test_corrupted_review_json_falls_back_to_feedback_md_without_crashing(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "corrupt_json.db"
        _run_init_db(db_path)
        sub_id = _seed_graded_essay(db_path, review_json="not-json-at-all")

        inspected = _run_cli_json(
            ["writing-review-inspect", "--db", str(db_path), "--id", str(sub_id)],
            db_path,
        )
        assert inspected["has_review_json"] is False
        assert inspected["review_source"] == "fallback"
        assert inspected["effective_review"] is not None
        assert len(inspected["effective_review"]["sentences"]) == 8


class TestWritingClipCaptureIntegration:
    def test_saving_writing_rewrite_phrase_preserves_user_note_on_reupsert(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "writing_clips.db"
        _run_init_db(db_path)

        payload = _build_valid_review_payload()
        phrase_entry = payload["sentences"][1]["clippable_phrases"][0]
        phrase = phrase_entry["phrase"]
        context = phrase_entry["context"]
        meaning_hint = phrase_entry["meaning_hint"]
        start = context.index(phrase)
        end = start + len(phrase)

        first = _run_cli_json(
            ["clip-upsert"],
            db_path,
            stdin_payload={
                "selected_text": phrase,
                "context_sentence": context,
                "highlight_start": start,
                "highlight_end": end,
                "note": "",
                "meaning": meaning_hint,
                "skill": "writing",
                "source_test": "剑16 · Task 1",
                "source_url": "",
            },
        )
        clip_id = first["clip"]["id"]
        assert first["clip"]["skill"] == "writing"
        assert first["clip"]["meaning"] == meaning_hint
        assert first["clip"]["note"] == ""

        # User records a personal note on the saved clip
        user_note = "替换误用 repeatedly，Task 1 上升趋势高频搭配"
        edited = _run_cli_json(
            ["clip-update", "--id", str(clip_id), "--note", user_note],
            db_path,
        )
        assert edited["clip"]["note"] == user_note

        # Clicking "收词句" again on the same rewrite phrase deduplicates and NEVER clobbers user's note
        second = _run_cli_json(
            ["clip-upsert"],
            db_path,
            stdin_payload={
                "selected_text": phrase,
                "context_sentence": context,
                "highlight_start": start,
                "highlight_end": end,
                "note": "",
                "meaning": meaning_hint,
                "skill": "writing",
                "source_test": "剑16 · Task 1",
                "source_url": "",
            },
        )
        assert second["clip"]["id"] == clip_id
        assert second["clip"]["note"] == user_note
        assert second["clip"]["meaning"] == meaning_hint

        listed = _run_cli_json(["clip-list"], db_path, stdin_payload={"skill": "writing"})
        assert len(listed["clips"]) == 1


class TestWritingInlineFixNoteVisibility:
    def test_writing_draft_paper_exposes_inline_fix_notes_and_expandability(self) -> None:
        models_src = (REPO_ROOT / "app" / "Sources" / "Data" / "WritingReviewModels.swift").read_text(
            encoding="utf-8"
        )
        draft_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Writing" / "WritingDraftPaperView.swift"
        ).read_text(encoding="utf-8")
        review_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "WritingReviewView.swift"
        ).read_text(encoding="utf-8")

        assert "var detailedInlineFixes: [WritingInlineFix]" in models_src
        assert "var hasExpandableContent: Bool" in models_src
        assert "var firstExpandableSentenceIndex: Int?" in models_src

        assert "let detailedInlineFixes: [WritingInlineFix]" in draft_src
        assert "WritingSentenceInlineFixesContent(" in draft_src
        assert "fix.note.trimmingCharacters(in: .whitespacesAndNewlines)" in draft_src
        assert "firstExpandableSentenceIndex" in draft_src

        assert "hasExpandableContent" in review_src
        assert "firstExpandableSentenceIndex" in review_src


class TestWritingExecutiveDiagnosisVisibility:
    def test_writing_benchmark_paper_renders_executive_diagnosis_alongside_criteria(self) -> None:
        bench_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Writing" / "WritingBenchmarkPaperView.swift"
        ).read_text(encoding="utf-8")
        draft_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Writing" / "WritingDraftPaperView.swift"
        ).read_text(encoding="utf-8")
        header_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Writing" / "WritingHeaderStripView.swift"
        ).read_text(encoding="utf-8")

        section_start = bench_src.index("private func diagnosisSection(")
        section_end = bench_src.index("// MARK: - Model Essay Paragraph Row", section_start)
        section_body = bench_src[section_start:section_end]

        assert "if !executiveDiagnosis.isEmpty" in section_body
        assert "ClippableText(" in section_body
        assert "tone: .ink" in section_body
        assert "if !criteria.isEmpty" in section_body
        assert "ReviewCriteriaDiagnosisList(" in section_body
        # Executive diagnosis and 4-criterion breakdown must NEVER be mutually exclusive (`else`)
        assert "} else {" not in section_body
        assert section_body.index("if !executiveDiagnosis.isEmpty") < section_body.index("if !criteria.isEmpty")

        structured_start = bench_src.index("private func structuredBody(")
        structured_end = section_start
        structured_body = bench_src[structured_start:structured_end]
        assert "ReviewPaneTitleTabs(" in structured_body
        assert 'primaryTitle: "示范作答"' in structured_body
        assert 'secondaryTitle: "整场诊断"' in structured_body
        assert "ReviewRetainedTabStage(" in structured_body
        assert "modelEssayScrollView(" in structured_body
        assert "diagnosisScrollView(" in structured_body
        assert "review.executiveDiagnosis.trimmingCharacters(in: .whitespacesAndNewlines)" in structured_body
        assert "diagnosisSection(" in structured_body
        assert "ReviewNextRulesList(" in structured_body
        assert structured_body.index("diagnosisSection(") < structured_body.index("ReviewNextRulesList(")

        # Unified left pane header (`我的作答`) hosts hover-revealed `原题` trigger with `textalign-left` icon
        assert 'Text("我的作答")' in draft_src
        assert 'Text("原稿")' not in draft_src
        assert 'DSTextButton(\n                "原题"' in draft_src
        assert "icon: .textalignLeft" in draft_src
        assert ".documentText" not in draft_src
        assert ".intentReveal(isVisible: store.isPromptPresented || (isPaneHovered && !isScrolling))" in draft_src
        assert "IntentRevealContainer" not in header_src
        assert ".documentText" not in header_src
        assert ".textalignLeft" not in header_src


class TestReviewExplanationPolishContracts:
    def test_writing_and_speaking_share_hanging_rail_sentence_fix_list(self) -> None:
        fix_list_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Components" / "ReviewSentenceFixList.swift"
        ).read_text(encoding="utf-8")
        writing_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Writing" / "WritingDraftPaperView.swift"
        ).read_text(encoding="utf-8")
        speaking_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Speaking" / "SpeakingUserAttemptPaneView.swift"
        ).read_text(encoding="utf-8")

        # Shared Swiss hanging-rail component with responsive diff header & row-scoped hover reveal
        assert "public struct ReviewSentenceFixItem:" in fix_list_src
        assert "public struct ReviewSentenceFixList: View" in fix_list_src
        assert "private struct ReviewFixDiffHeader: View" in fix_list_src
        assert "private struct ReviewFixRowLayout: Layout" in fix_list_src
        assert "ViewThatFits(in: .horizontal)" in fix_list_src
        assert "hoveredItemId" in fix_list_src
        assert "ReviewFlowLayout" not in fix_list_src

        # Both Writing and Speaking delegate to `ReviewSentenceFixList` instead of `ReviewFlowLayout`
        assert "ReviewSentenceFixList(" in writing_src
        assert "ReviewFlowLayout" not in writing_src
        assert "ReviewSentenceFixList(" in speaking_src
        assert "ReviewFlowLayout" not in speaking_src
        # Speaking filters trivial 1-char clips (e.g., "I") from showing bookmark buttons
        assert "clippablePhrase.count >= 2" in speaking_src

    def test_objective_question_review_renders_single_unified_prose_and_structural_anchor(self) -> None:
        models_src = (REPO_ROOT / "app" / "Sources" / "Data" / "Models.swift").read_text(encoding="utf-8")
        card_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Components" / "QuestionReviewCard.swift"
        ).read_text(encoding="utf-8")
        prose_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Components" / "Explanation" / "ExplanationProse.swift"
        ).read_text(encoding="utf-8")
        fmt_src = (
            REPO_ROOT
            / "app"
            / "Sources"
            / "Views"
            / "Review"
            / "Components"
            / "Explanation"
            / "DiagnosisFormatter.swift"
        ).read_text(encoding="utf-8")
        sop_src = (REPO_ROOT / "docs" / "runbooks" / "agy-workflow.md").read_text(encoding="utf-8")

        # QuestionReviewCard renders single unified prose directly from `agy_diagnosis`
        assert "let hasProse = !trimmedDiagnosis.isEmpty" in card_src
        assert "distractorTrap" not in card_src
        assert "TrapDeduper" not in card_src
        assert "deduplicatedTrap" not in card_src

        # ExplanationProse renders single paragraph without TakeawayNote duplication
        assert "TakeawayNote" not in prose_src
        assert "deduplicatedTrap" not in prose_src

        # DiagnosisFormatter uses run-in `bodyStrong ink` headline + calm `body inkSecondary` rest, no TrapDeduper
        assert "TrapDeduper" not in fmt_src
        assert ".foregroundColor: DS.Color.nsInkSecondary" in fmt_src

        # EvidenceAnchor completely drops the redundant `distractor_trap` prose field (structural anchors only)
        anchor_start = models_src.index("public struct EvidenceAnchor:")
        anchor_end = models_src.index("public struct PracticeMaterial:", anchor_start)
        anchor_block = models_src[anchor_start:anchor_end]
        assert "distractorTrap" not in anchor_block
        assert "distractor_trap" not in anchor_block

        # SOP 1 template no longer mentions `distractor_trap` inside `evidence_anchor_json`
        sop1_start = sop_src.index("### SOP 1：")
        sop2_start = sop_src.index("### SOP 2：")
        sop1_section = sop_src[sop1_start:sop2_start]
        assert "distractor_trap" not in sop1_section

    def test_comparison_table_removes_detail_plumbing_and_balances_arrow_margins(self) -> None:
        table_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Components" / "ReviewComparisonTable.swift"
        ).read_text(encoding="utf-8")

        # Unused per-row `detail` commentary plumbing is completely removed
        row_start = table_src.index("public struct ReviewComparisonRow:")
        row_end = table_src.index("public struct ReviewComparisonTable<Accessory: View>:", row_start)
        row_block = table_src[row_start:row_end]
        assert "detail" not in row_block
        for removed_symbol in ("detailMenuTitle", "hasDetails", "detailCell", "detailSpacing", "detailOffset", "detailWidth"):
            assert removed_symbol not in table_src

        # Symmetric 16pt (`DS.Space.s4`) arrow gaps on both sides of `→` + separate `accessoryGap`
        assert "columnGap: DS.Space.s4" in table_src
        assert "accessoryGap: DS.Space.s2" in table_src
        assert "minLeft: showsHeader ? DS.Space.s12 : DS.Space.s4" in table_src
        assert "let arrowX = leftX + cache.leftWidth + columnGap" in table_src
        assert "let rightX = arrowX + arrowWidth + columnGap" in table_src

        # Wrapped left-column tightening eliminates phantom trailing void while verifying zero extra wraps
        assert "ComparisonLeftTextMeasurer.maxTightWrappedWidth(" in table_src
        assert "if maxNaturalLeft > initialLeftWidth, leftTexts.count == dataCount" in table_src
        assert "candidateSize.height > leftSizes[rowIdx].height + 0.5" in table_src

        # Preserves Equatable, SwiftUI Layout cache, and `< 320pt` stacked breakpoint
        assert "public struct ReviewComparisonTable<Accessory: View>: View, Equatable" in table_src
        assert "func makeCache(subviews: Subviews) -> Cache" in table_src
        assert "func updateCache(_ cache: inout Cache, subviews: Subviews)" in table_src
        assert "stackedBreakpoint: 320" in table_src

    def test_retires_filter3_icon_and_removes_review_row_leading_status_icons(self) -> None:
        reicon_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "DesignSystem" / "ReiconPaths.generated.swift"
        ).read_text(encoding="utf-8")
        review_view_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "ReviewView.swift"
        ).read_text(encoding="utf-8")
        clips_view_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Clips" / "VocabClipsView.swift"
        ).read_text(encoding="utf-8")
        header_src = (
            REPO_ROOT
            / "app"
            / "Sources"
            / "Views"
            / "Review"
            / "Components"
            / "Explanation"
            / "QuestionReviewHeader.swift"
        ).read_text(encoding="utf-8")
        prose_src = (
            REPO_ROOT
            / "app"
            / "Sources"
            / "Views"
            / "Review"
            / "Components"
            / "Explanation"
            / "ExplanationProse.swift"
        ).read_text(encoding="utf-8")
        card_src = (
            REPO_ROOT
            / "app"
            / "Sources"
            / "Views"
            / "Review"
            / "Components"
            / "QuestionReviewCard.swift"
        ).read_text(encoding="utf-8")
        error_tag_src = (
            REPO_ROOT
            / "app"
            / "Sources"
            / "Views"
            / "Review"
            / "Components"
            / "Explanation"
            / "ErrorTypeTag.swift"
        ).read_text(encoding="utf-8")

        # Funnel icon `filter3` is fully retired across Reicon registry and all toolbar call sites
        assert "filter3" not in reicon_src
        assert "filter3" not in review_view_src
        assert "filter3" not in clips_view_src
        for swift_path in (REPO_ROOT / "app" / "Sources").rglob("*.swift"):
            assert "filter3" not in swift_path.read_text(encoding="utf-8"), (
                f"Retired `.filter3` still referenced in {swift_path}"
            )

        # Leading ✓ / ✕ status icon column removed; Q# + prose + paraphrase table align flush at x = 0
        # and trailing controls align cleanly via unified lh20 layout-slot / flushRail primitives (zero negative-padding hacks)
        assert "statusIcon" not in header_src
        assert "DS.Space.s9" not in header_src
        assert "firstLineHeight: DS.Font.lh20" in header_src
        assert ".frame(height: DS.Font.lh20)" in header_src
        assert "size: .compact" in header_src
        assert "layout: .compactSlot" in header_src
        assert "flushRail: DSFlushRail = .horizontal" in error_tag_src
        assert "compactSlot: true" in error_tag_src
        assert ".intentReveal(isVisible: controlsRevealed || isGuessed)" in header_src
        assert "DS.Space.s9" not in prose_src
        assert "DS.Space.s9" not in card_src


