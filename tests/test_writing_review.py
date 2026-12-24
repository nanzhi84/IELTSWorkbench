from __future__ import annotations

import hashlib
import json
from pathlib import Path
from typing import Any

from conftest import APP_SOURCES, REPO_ROOT, VIEWS_DIR, init_db, open_conn, run_cli_json, run_cli_raw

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
                    {"original_slice": "is rising very fast", "replacement": "rose rapidly", "category": "grammar"}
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
                "original": "The subway share and light rail share climbed repeatedly with subway share reaching 80% in 2000s and light rail share reaching 65% in 2010s.",
                "inline_fixes": [
                    {"original_slice": "repeatedly", "replacement": "steadily", "category": "lexical"},
                    {"original_slice": "2000s", "replacement": "2000", "category": "task_data"},
                    {"original_slice": "2010s", "replacement": "2010", "category": "task_data"},
                ],
                "band7_rewrite": s2_rw,
                "rationale": "替换误用副词 repeatedly，纠正精准年份并用 respectively 合并句式。",
                "clippable_phrases": [
                    {"phrase": "rose steadily", "context": s2_rw, "meaning_hint": "稳步上升（替换 repeatedly）"},
                    {"phrase": "throughout the period", "context": s2_rw, "meaning_hint": "在整个时间段内"},
                ],
            },
            {
                "index": 3,
                "paragraph_index": 1,
                "original": "The express bus share increased from 1990 to 2005 and decreased from 2005 to 2010, then increased to highest proprotion about 55% in 2020.",
                "inline_fixes": [
                    {"original_slice": "highest proprotion", "replacement": "a peak of", "category": "spelling"}
                ],
                "band7_rewrite": s3_rw,
                "rationale": "修正 proprotion 拼写与最高级缺冠词，补齐起点与回调数据。",
                "clippable_phrases": [
                    {"phrase": "climbing to a peak of", "context": s3_rw, "meaning_hint": "攀升至……峰值"}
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
                    "highlights": ["compare the proportion of"],
                    "text": "The two line graphs compare the proportion of commuters using three public transit modes and the average number of minutes spent commuting per day in Harbor City from 1990 to 2020.",
                },
                {
                    "role_label": "Overview",
                    "role_kind": "overview",
                    "highlights": ["grew markedly", "strongest gains", "prior to 2005"],
                    "text": "Overall, usage of all three transit modes grew markedly over the three decades, with subway and light rail networks recording the strongest gains. Over the same period, daily commute time dropped sharply, with the fastest shifts in both charts occurring prior to 2005.",
                },
                {
                    "role_label": "图一主体",
                    "role_kind": "body1",
                    "highlights": ["surged dramatically", "dipped slightly"],
                    "text": "In 1990, express buses were the most common option at 35%, followed by light rail at 20%, whereas only 12% of commuters rode the subway. Subway adoption then surged dramatically, overtaking the other two options to hit 72% in 2005 and 80% by 2015. Light rail rose steadily from 20% to 50% in 2005 and reached 65% in 2010. By contrast, express bus ridership climbed to 52% in 2005, dipped slightly to roughly 46% in 2010, and ended at approximately 55% in 2020.",
                },
                {
                    "role_label": "图二主体",
                    "role_kind": "body2",
                    "highlights": ["fell steeply", "edging down to"],
                    "text": "Meanwhile, average daily commute time fell steeply from 62 minutes in 1990 to 38 minutes in 2005. The decline then slowed considerably, remaining stable at around 34 minutes between 2010 and 2015 before edging down to roughly 31 minutes in 2020.",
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


def _inspect(db_path: Path, sub_id: int | None = None) -> dict[str, Any]:
    args = ["writing-review-inspect", "--db", str(db_path)] + (["--id", str(sub_id)] if sub_id is not None else [])
    return run_cli_json(args, db_path=db_path)


def _seed_graded_essay(
    db_path: Path,
    *,
    task_type: str = "task1",
    test_name: str = "剑16",
    essay_text: str = SAMPLE_ESSAY,
    review_json: str = "{}",
    status: str = "graded",
    practiced_date: str = "2026-12-05",
) -> int:
    score = 5.0 if status == "graded" else None
    with open_conn(db_path) as conn:
        cur = conn.execute(
            """
            INSERT INTO writing_submissions (
                practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text,
                word_count, duration_sec, status, band_overall, tr_score, cc_score,
                lr_score, gra_score, review_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, 1020, ?, ?, ?, ?, ?, ?, ?);
            """,
            (
                practiced_date,
                task_type,
                test_name,
                "The charts below show changes in public transit ridership and average daily commute times in Harbor City.",
                json.dumps(["attachments/images/sample.png"]) if task_type == "task1" else "[]",
                essay_text,
                len(essay_text.split()),
                status,
                score,
                score,
                score,
                score,
                score,
                review_json,
            ),
        )
        conn.commit()
        assert cur.lastrowid is not None
        return int(cur.lastrowid)


def _immutable_snapshot_hash(db_path: Path, sub_id: int) -> str:
    with open_conn(db_path) as conn:
        row = conn.execute(
            """
            SELECT practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text,
                   word_count, duration_sec, status, band_overall, tr_score,
                   cc_score, lr_score, gra_score
            FROM writing_submissions WHERE id = ?;
            """,
            (sub_id,),
        ).fetchone()
    assert row is not None
    return hashlib.sha256(json.dumps(list(row), ensure_ascii=False).encode("utf-8")).hexdigest()


class TestWritingReviewRoundTrip:
    def test_review_json_update_and_inspect_round_trip_preserves_immutable_fields(self, tmp_path: Path) -> None:
        db_path = tmp_path / "roundtrip.db"
        init_db(db_path)
        sub1_id = _seed_graded_essay(db_path, task_type="task1", test_name="剑16")
        sub2_id = _seed_graded_essay(
            db_path,
            task_type="task2",
            test_name="剑17 Task 2",
            essay_text="Public transport should be funded generously by governments.",
            status="submitted",
        )

        before_hash = _immutable_snapshot_hash(db_path, sub1_id)
        payload_file = tmp_path / "review.json"
        payload_file.write_text(
            json.dumps(_build_valid_review_payload(), ensure_ascii=False, indent=2), encoding="utf-8"
        )

        updated = run_cli_json(
            ["writing-review-update", "--db", str(db_path), "--id", str(sub1_id), "--input-file", str(payload_file)],
            db_path=db_path,
        )
        assert updated["id"] == sub1_id
        assert updated["updated"] is True
        assert updated["has_review_json"] is True
        assert updated["review_source"] == "structured"
        assert updated["alignment_errors"] == []
        assert _immutable_snapshot_hash(db_path, sub1_id) == before_hash

        inspected = _inspect(db_path, sub1_id)
        assert inspected["submission"]["primary_criterion_code"] == "TA"
        assert inspected["has_review_json"] is True
        assert inspected["review_source"] == "structured"
        assert inspected["alignment_errors"] == []
        review = inspected["effective_review"]
        assert review["schema_version"] == 1
        assert "structural_tag" not in review
        assert [c["code"] for c in review["criteria"]] == ["TA", "CC", "LR", "GRA"]
        assert all("score" not in c and "code_tokens" not in c for c in review["criteria"])
        assert len(review["sentences"]) == 3
        assert all(s["paragraph_index"] == 1 for s in review["sentences"])
        s2_fixes = review["sentences"][1]["inline_fixes"]
        assert s2_fixes[0]["original_slice"] == "repeatedly"
        assert s2_fixes[0]["replacement"] == "steadily"
        assert s2_fixes[1]["category"] == "task_data"
        model = review["model_essay"]
        assert len(model["paragraphs"]) == 4
        assert not ({"title", "word_count", "paragraph_count"} & set(model.keys()))
        assert all("role_label" not in p and "role_kind" not in p for p in model["paragraphs"])
        assert sum(len(p["text"].split()) for p in model["paragraphs"]) == 198
        assert len(review["next_rules"]) == 3

        with open_conn(db_path) as conn:
            raw_review_json = conn.execute(
                "SELECT review_json FROM writing_submissions WHERE id = ?;", (sub1_id,)
            ).fetchone()[0]
        assert "\n" not in raw_review_json and ": " not in raw_review_json
        for dead_key in (
            '"structural_tag"',
            '"code_tokens"',
            '"role_label"',
            '"role_kind"',
            '"word_count"',
            '"paragraph_count"',
        ):
            assert dead_key not in raw_review_json
        assert '"paragraph_index":1' in raw_review_json

        inspected2 = _inspect(db_path, sub2_id)
        assert inspected2["submission"]["primary_criterion_code"] == "TR"
        assert inspected2["has_review_json"] is False
        assert inspected2["review_source"] == "none"
        assert inspected2["effective_review"] is None
        listing = _inspect(db_path)
        assert listing["count"] == 2 and len(listing["items"]) == 2

    def test_update_rejects_malformed_json_and_missing_id(self, tmp_path: Path) -> None:
        db_path = tmp_path / "invalid_update.db"
        init_db(db_path)
        sub_id = _seed_graded_essay(db_path)

        assert (
            run_cli_raw(
                ["writing-review-update", "--db", str(db_path), "--id", str(sub_id)],
                raw_input="{not valid json",
                db_path=db_path,
            ).returncode
            != 0
        )
        assert (
            run_cli_raw(
                ["writing-review-update", "--db", str(db_path), "--id", "9999"], raw_input="{}", db_path=db_path
            ).returncode
            != 0
        )


class TestWritingReviewVerbatimAlignment:
    def test_validate_alignment_detects_sentence_inline_clip_and_highlight_mismatches(self, tmp_path: Path) -> None:
        db_path = tmp_path / "alignment.db"
        init_db(db_path)
        sub_id = _seed_graded_essay(db_path)

        broken = _build_valid_review_payload()
        broken["sentences"][2]["original"] = broken["sentences"][2]["original"].replace("proprotion", "proportion")
        broken["sentences"][0]["inline_fixes"].append(
            {"original_slice": "does not exist", "replacement": "fixed", "category": "lexical"}
        )
        broken["sentences"][0]["clippable_phrases"].append(
            {
                "phrase": "non-existent rewrite phrase",
                "context": broken["sentences"][0]["band7_rewrite"],
                "meaning_hint": "bad phrase",
            }
        )
        broken["model_essay"]["paragraphs"][0]["highlights"].append("phrase missing from paragraph")

        errors = run_cli_json(
            ["writing-review-update", "--db", str(db_path), "--id", str(sub_id)], payload=broken, db_path=db_path
        )["alignment_errors"]
        assert len(errors) >= 4
        joined = "\n".join(errors)
        for expected in (
            "not a verbatim substring of essay_text",
            "does not exist",
            "non-existent rewrite phrase",
            "phrase missing from paragraph",
        ):
            assert expected in joined


class TestCorruptReviewJSONResilience:
    def test_corrupted_review_json_returns_none_without_crashing(self, tmp_path: Path) -> None:
        db_path = tmp_path / "corrupt_json.db"
        init_db(db_path)
        sub_id = _seed_graded_essay(db_path, review_json="not-json-at-all")

        inspected = _inspect(db_path, sub_id)
        assert (inspected["has_review_json"], inspected["review_source"]) == (False, "none")
        assert inspected["effective_review"] is None


class TestWritingClipCaptureIntegration:
    def test_saving_writing_rewrite_phrase_preserves_user_note_on_reupsert(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_clips.db"
        init_db(db_path)

        phrase_entry = _build_valid_review_payload()["sentences"][1]["clippable_phrases"][0]
        phrase, context, meaning_hint = phrase_entry["phrase"], phrase_entry["context"], phrase_entry["meaning_hint"]
        start = context.index(phrase)
        clip_payload = {
            "selected_text": phrase,
            "context_sentence": context,
            "highlight_start": start,
            "highlight_end": start + len(phrase),
            "note": "",
            "meaning": meaning_hint,
            "skill": "writing",
            "source_test": "剑16 · Task 1",
            "source_url": "",
        }
        first = run_cli_json(["clip-upsert"], payload=clip_payload, db_path=db_path)["clip"]
        clip_id = first["id"]
        assert first["skill"] == "writing"
        assert first["meaning"] == meaning_hint
        assert first["note"] == ""

        user_note = "替换误用 repeatedly，Task 1 上升趋势高频搭配"
        assert (
            run_cli_json(["clip-update", "--id", str(clip_id), "--note", user_note], db_path=db_path)["clip"]["note"]
            == user_note
        )

        second = run_cli_json(["clip-upsert"], payload=clip_payload, db_path=db_path)["clip"]
        assert second["id"] == clip_id
        assert second["note"] == user_note
        assert second["meaning"] == meaning_hint
        assert len(run_cli_json(["clip-list"], payload={"skill": "writing"}, db_path=db_path)["clips"]) == 1


class TestWritingInlineFixNoteVisibility:
    def test_writing_draft_paper_exposes_inline_fix_notes_and_expandability(self) -> None:
        models_src = (APP_SOURCES / "Data" / "WritingReviewModels.swift").read_text(encoding="utf-8")
        draft_src = (VIEWS_DIR / "Review" / "Writing" / "WritingDraftPaperView.swift").read_text(encoding="utf-8")
        review_src = (VIEWS_DIR / "Review" / "WritingReviewView.swift").read_text(encoding="utf-8")

        for tok in (
            "var detailedInlineFixes: [WritingInlineFix]",
            "var hasExpandableContent: Bool",
            "var firstExpandableSentenceIndex: Int?",
        ):
            assert tok in models_src
        for tok in (
            "let detailedInlineFixes: [WritingInlineFix]",
            "WritingSentenceInlineFixesContent(",
            "fix.note.trimmingCharacters(in: .whitespacesAndNewlines)",
            "firstExpandableSentenceIndex",
        ):
            assert tok in draft_src
        assert "hasExpandableContent" in review_src and "firstExpandableSentenceIndex" in review_src


class TestWritingExecutiveDiagnosisVisibility:
    def test_writing_benchmark_paper_renders_executive_diagnosis_alongside_criteria(self) -> None:
        wdir = VIEWS_DIR / "Review" / "Writing"
        bench_src = (wdir / "WritingBenchmarkPaperView.swift").read_text(encoding="utf-8")
        draft_src = (wdir / "WritingDraftPaperView.swift").read_text(encoding="utf-8")
        header_src = (wdir / "WritingHeaderStripView.swift").read_text(encoding="utf-8")

        section_start = bench_src.index("private func diagnosisSection(")
        section_body = bench_src[section_start : bench_src.index("private func modelParagraphRow(", section_start)]
        for tok in (
            "if !executiveDiagnosis.isEmpty",
            "ClippableText(",
            "tone: .ink",
            "if !criteria.isEmpty",
            "ReviewCriteriaDiagnosisList(",
        ):
            assert tok in section_body
        assert "} else {" not in section_body
        assert section_body.index("if !executiveDiagnosis.isEmpty") < section_body.index("if !criteria.isEmpty")

        structured_body = bench_src[bench_src.index("private func structuredBody(") : section_start]
        for tok in (
            "ReviewPaneTitleTabs(",
            'primaryTitle: "示范作答"',
            'secondaryTitle: "整场诊断"',
            "ReviewRetainedTabStage(",
            "modelEssayScrollView(",
            "diagnosisScrollView(",
            "review.executiveDiagnosis.trimmingCharacters(in: .whitespacesAndNewlines)",
            "diagnosisSection(",
            "ReviewNextRulesList(",
        ):
            assert tok in structured_body
        assert structured_body.index("diagnosisSection(") < structured_body.index("ReviewNextRulesList(")

        for tok in (
            'Text("我的作答")',
            'DSTextButton(\n                "原题"',
            "icon: .textalignLeft",
            ".intentReveal(isVisible: store.isPromptPresented || (isPaneHovered && !isScrolling))",
        ):
            assert tok in draft_src
        assert 'Text("原稿")' not in draft_src and ".documentText" not in draft_src
        for absent in ("IntentRevealContainer", ".documentText", ".textalignLeft"):
            assert absent not in header_src


class TestReviewExplanationPolishContracts:
    def test_writing_and_speaking_share_hanging_rail_sentence_fix_list(self) -> None:
        fix_list_src = (VIEWS_DIR / "Review" / "Components" / "ReviewSentenceFixList.swift").read_text(encoding="utf-8")
        writing_src = (VIEWS_DIR / "Review" / "Writing" / "WritingDraftPaperView.swift").read_text(encoding="utf-8")
        speaking_src = (VIEWS_DIR / "Review" / "Speaking" / "SpeakingUserAttemptPaneView.swift").read_text(
            encoding="utf-8"
        )

        for tok in (
            "public struct ReviewSentenceFixItem:",
            "public struct ReviewSentenceFixList: View",
            "private struct ReviewFixDiffHeader: View",
            "private struct ReviewFixRowLayout: Layout",
            "ViewThatFits(in: .horizontal)",
            "hoveredItemId",
        ):
            assert tok in fix_list_src
        assert "ReviewFlowLayout" not in fix_list_src
        assert "ReviewSentenceFixList(" in writing_src and "ReviewFlowLayout" not in writing_src
        assert "ReviewSentenceFixList(" in speaking_src and "ReviewFlowLayout" not in speaking_src
        assert "clippablePhrase.count >= 2" in speaking_src

    def test_objective_question_review_renders_single_unified_prose_and_structural_anchor(self) -> None:
        comp = VIEWS_DIR / "Review" / "Components"
        models_src = (APP_SOURCES / "Data" / "Models.swift").read_text(encoding="utf-8")
        card_src = (comp / "QuestionReviewCard.swift").read_text(encoding="utf-8")
        prose_src = (comp / "Explanation" / "ExplanationProse.swift").read_text(encoding="utf-8")
        fmt_src = (comp / "Explanation" / "DiagnosisFormatter.swift").read_text(encoding="utf-8")
        sop_src = (REPO_ROOT / "docs" / "runbooks" / "agy-workflow.md").read_text(encoding="utf-8")

        assert "let hasProse = !trimmedDiagnosis.isEmpty" in card_src
        for absent in ("distractorTrap", "TrapDeduper", "deduplicatedTrap"):
            assert absent not in card_src
        assert "TakeawayNote" not in prose_src and "deduplicatedTrap" not in prose_src
        assert "TrapDeduper" not in fmt_src and ".foregroundColor: DS.Color.nsInkSecondary" in fmt_src

        anchor_start = models_src.index("public struct EvidenceAnchor:")
        anchor_block = models_src[anchor_start : models_src.index("public struct PracticeMaterial:", anchor_start)]
        assert "distractorTrap" not in anchor_block and "distractor_trap" not in anchor_block

        sop1_section = sop_src[sop_src.index("### SOP 1：") : sop_src.index("### SOP 2：")]
        assert "distractor_trap" not in sop1_section

    def test_comparison_table_removes_detail_plumbing_and_balances_arrow_margins(self) -> None:
        table_src = (VIEWS_DIR / "Review" / "Components" / "ReviewComparisonTable.swift").read_text(encoding="utf-8")
        row_start = table_src.index("public struct ReviewComparisonRow:")
        row_block = table_src[
            row_start : table_src.index("public struct ReviewComparisonTable<Accessory: View>:", row_start)
        ]
        assert "detail" not in row_block
        for removed in ("detailMenuTitle", "hasDetails", "detailCell", "detailSpacing", "detailOffset", "detailWidth"):
            assert removed not in table_src
        for tok in (
            "columnGap: DS.Space.s4",
            "accessoryGap: DS.Space.s2",
            "minLeft: showsHeader ? DS.Space.s12 : DS.Space.s4",
            "let arrowX = leftX + cache.leftWidth + columnGap",
            "let rightX = arrowX + arrowWidth + columnGap",
            "ComparisonLeftTextMeasurer.maxTightWrappedWidth(",
            "if maxNaturalLeft > initialLeftWidth, leftTexts.count == dataCount",
            "candidateSize.height > leftSizes[rowIdx].height + 0.5",
            "public struct ReviewComparisonTable<Accessory: View>: View, Equatable",
            "func makeCache(subviews: Subviews) -> Cache",
            "func updateCache(_ cache: inout Cache, subviews: Subviews)",
            "stackedBreakpoint: 320",
        ):
            assert tok in table_src

    def test_retires_filter3_icon_and_removes_review_row_leading_status_icons(self) -> None:
        comp = VIEWS_DIR / "Review" / "Components"
        reicon_src = (VIEWS_DIR / "DesignSystem" / "ReiconPaths.generated.swift").read_text(encoding="utf-8")
        review_view_src = (VIEWS_DIR / "Review" / "ReviewView.swift").read_text(encoding="utf-8")
        clips_view_src = (VIEWS_DIR / "Clips" / "VocabClipsView.swift").read_text(encoding="utf-8")
        header_src = (comp / "Explanation" / "QuestionReviewHeader.swift").read_text(encoding="utf-8")
        prose_src = (comp / "Explanation" / "ExplanationProse.swift").read_text(encoding="utf-8")
        card_src = (comp / "QuestionReviewCard.swift").read_text(encoding="utf-8")
        error_tag_src = (comp / "Explanation" / "ErrorTypeTag.swift").read_text(encoding="utf-8")

        assert "filter3" not in reicon_src
        assert "filter3" not in review_view_src
        assert "filter3" not in clips_view_src
        for swift_path in APP_SOURCES.rglob("*.swift"):
            assert "filter3" not in swift_path.read_text(encoding="utf-8"), (
                f"Retired `.filter3` still referenced in {swift_path}"
            )

        assert "statusIcon" not in header_src and "DS.Space.s9" not in header_src
        for tok in (
            "firstLineHeight: DS.Font.lh20",
            ".frame(height: DS.Font.lh20)",
            "size: .compact",
            "layout: .compactSlot",
            ".intentReveal(isVisible: controlsRevealed || isGuessed)",
        ):
            assert tok in header_src
        assert "flushRail: DSFlushRail = .horizontal" in error_tag_src
        assert "compactSlot: true" in error_tag_src
        assert "DS.Space.s9" not in prose_src and "DS.Space.s9" not in card_src

    def test_review_polish_optimistic_rollback_empty_states_and_reduce_motion_contracts(self) -> None:
        review_dir = VIEWS_DIR / "Review"
        shared_dir = VIEWS_DIR / "Shared"
        helpers_src = (review_dir / "ReviewHelpers.swift").read_text(encoding="utf-8")
        column_src = (review_dir / "Components" / "ObjectiveReviewQuestionsColumn.swift").read_text(encoding="utf-8")
        source_src = (review_dir / "Components" / "SourceTextSurface.swift").read_text(encoding="utf-8")
        score_src = (review_dir / "Components" / "ReviewScoreStrip.swift").read_text(encoding="utf-8")
        card_src = (review_dir / "Components" / "QuestionReviewCard.swift").read_text(encoding="utf-8")
        header_src = (review_dir / "Components" / "Explanation" / "QuestionReviewHeader.swift").read_text(
            encoding="utf-8"
        )
        draft_src = (review_dir / "Writing" / "WritingDraftPaperView.swift").read_text(encoding="utf-8")
        bench_src = (review_dir / "Writing" / "WritingBenchmarkPaperView.swift").read_text(encoding="utf-8")
        split_src = (shared_dir / "ReviewSplitContainer.swift").read_text(encoding="utf-8")
        audio_bar_src = (shared_dir / "AudioPlayerBar.swift").read_text(encoding="utf-8")
        cloze_editor_src = (shared_dir / "InlineClozeEditor.swift").read_text(encoding="utf-8")
        answer_diff_src = (shared_dir / "AnswerDiffView.swift").read_text(encoding="utf-8")

        for tok in ("optimisticTexts", "revertingGuessed(", "revertingErrorType("):
            assert tok in helpers_src
        for tok in (
            "fieldGenerations",
            "revertingGuessed(",
            "revertingErrorType(",
            "清除错因筛选",
            "本套全对，暂无错题",
        ):
            assert tok in column_src
        assert "accessibilityDisplayShouldReduceMotion" in split_src
        assert "accessibilityDisplayShouldReduceMotion" in source_src
        assert "scrollToTop()" in source_src
        assert "ViewThatFits(in: .horizontal)" in score_src
        assert "accessibilityHint(" in score_src
        assert "var onRetry: (() -> Void)? = nil" in audio_bar_src
        assert "accessibilityAdjustableAction" in audio_bar_src
        assert "override func viewDidChangeEffectiveAppearance()" in cloze_editor_src
        assert "isPhraseClipped(" in card_src and "isPhraseClipped(" in draft_src
        assert "WorkbenchPreferencesStore.shared.displayText(for: .replayAudio)" in header_src
        assert "submission.wordCount" in bench_src
        assert "未作答" in answer_diff_src and "已标记为蒙对" in answer_diff_src

    def test_clipped_bookmarks_use_solid_frame5_filled_instead_of_check(self) -> None:
        ds_dir = VIEWS_DIR / "DesignSystem"
        review_dir = VIEWS_DIR / "Review"
        reicon_paths = (ds_dir / "ReiconPaths.generated.swift").read_text(encoding="utf-8")
        reicon_view = (ds_dir / "Reicon.swift").read_text(encoding="utf-8")
        card_src = (review_dir / "Components" / "QuestionReviewCard.swift").read_text(encoding="utf-8")
        fix_list_src = (review_dir / "Components" / "ReviewSentenceFixList.swift").read_text(encoding="utf-8")
        speaking_pane_src = (review_dir / "Speaking" / "SpeakingModelAndDiagnosisPaneView.swift").read_text(
            encoding="utf-8"
        )
        writing_draft_src = (review_dir / "Writing" / "WritingDraftPaperView.swift").read_text(encoding="utf-8")
        popover_src = (VIEWS_DIR / "Shared" / "SelectionClipPopoverView.swift").read_text(encoding="utf-8")

        assert 'case frame5Filled = "M16.8199 2H7.17995' in reicon_paths
        assert "public var isFilled: Bool { self == .frame5Filled }" in reicon_view
        assert "if name.isFilled" in reicon_view
        assert "shape.fill(" in reicon_view and "shape.stroke(" in reicon_view

        assert "isClipped ? .frame5Filled : .frame5" in card_src
        assert "isClipped ? .check : .frame5" not in card_src

        assert "isModelClipped ? .frame5Filled : .frame5" in speaking_pane_src
        assert "isClipped ? .frame5Filled : .frame5" in speaking_pane_src
        assert "isModelClipped ? .check : .frame5" not in speaking_pane_src
        assert "isClipped ? .check : .frame5" not in speaking_pane_src

        assert "isUpgradeClipped ? .frame5Filled : .frame5" in writing_draft_src
        assert "isUpgradeClipped ? .check : .frame5" not in writing_draft_src

        assert "clipContext.isPhraseClipped(" in fix_list_src
        assert "isClipped ? .frame5Filled : .frame5" in fix_list_src
        assert "isClipped ? .check : .frame5" not in fix_list_src

        assert 'DSSecondaryButton("已收入", icon: .frame5Filled' in popover_src
        assert 'DSSecondaryButton("已收入", icon: .check' not in popover_src

    def test_writing_and_objective_bookmark_buttons_toggle_directly_without_popover(self) -> None:
        review_dir = VIEWS_DIR / "Review"
        draft_src = (review_dir / "Writing" / "WritingDraftPaperView.swift").read_text(encoding="utf-8")
        writing_src = (review_dir / "WritingReviewView.swift").read_text(encoding="utf-8")
        card_src = (review_dir / "Components" / "QuestionReviewCard.swift").read_text(encoding="utf-8")
        fix_list_src = (review_dir / "Components" / "ReviewSentenceFixList.swift").read_text(encoding="utf-8")
        column_src = (review_dir / "Components" / "ObjectiveReviewQuestionsColumn.swift").read_text(encoding="utf-8")
        review_src = (review_dir / "ReviewView.swift").read_text(encoding="utf-8")
        main_win_src = (APP_SOURCES / "App" / "MainWindowView.swift").read_text(encoding="utf-8")
        ctrl_src = (APP_SOURCES / "App" / "WorkbenchController.swift").read_text(encoding="utf-8")

        assert "ReviewClickAnchorResolver" not in draft_src
        assert "triggerUpgradeClip(" not in draft_src
        assert "toggleUpgradeClip()" in draft_src
        assert "clipContext.onToggleDirectClip(" in draft_src
        assert 'label: isUpgradeClipped ? "取消收录" : "收入词句"' in draft_src
        assert 'tooltip: isUpgradeClipped ? "取消收录" : "收入词句"' in draft_src
        assert "deleteScope: .writingSubmission(sub)" in writing_src
        assert "onClipRemoved: onClipRemoved" in writing_src

        assert 'label: isClipped ? "取消收录" : "收入词句"' in card_src
        assert 'tooltip: isClipped ? "取消收录" : "收入词句"' in card_src
        assert 'label: isClipped ? "取消收录" : "收入词句"' in fix_list_src
        assert 'tooltip: isClipped ? "取消收录" : "收入词句"' in fix_list_src
        assert 'hosts.clips.toggleDraft(draft, in: .question, save: clipSave, trigger: "paraphrase")' in column_src
        assert 'deleteScope: .source(skill: skill, sourceTest: log?.testName ?? "")' in column_src
        assert "onClipRemoved: handleClipRemoved" in review_src
        assert "notifyExternalClipRemoved()" in main_win_src
        assert "func notifyExternalClipRemoved()" in ctrl_src
