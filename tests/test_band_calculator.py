from __future__ import annotations

import pytest

from conftest import run_cli_json, run_cli_raw

OFFICIAL_LISTENING_BANDS: dict[int, float] = {
    **{s: 9.0 for s in range(39, 41)}, **{s: 8.5 for s in range(37, 39)},
    **{s: 8.0 for s in range(35, 37)}, **{s: 7.5 for s in range(32, 35)},
    **{s: 7.0 for s in range(30, 32)}, **{s: 6.5 for s in range(26, 30)},
    **{s: 6.0 for s in range(23, 26)}, **{s: 5.5 for s in range(18, 23)},
    **{s: 5.0 for s in range(16, 18)}, **{s: 4.5 for s in range(13, 16)},
    **{s: 4.0 for s in range(10, 13)},
}

OFFICIAL_ACADEMIC_READING_BANDS: dict[int, float] = {
    **{s: 9.0 for s in range(39, 41)}, **{s: 8.5 for s in range(37, 39)},
    **{s: 8.0 for s in range(35, 37)}, **{s: 7.5 for s in range(33, 35)},
    **{s: 7.0 for s in range(30, 33)}, **{s: 6.5 for s in range(27, 30)},
    **{s: 6.0 for s in range(23, 27)}, **{s: 5.5 for s in range(19, 23)},
    **{s: 5.0 for s in range(15, 19)}, **{s: 4.5 for s in range(13, 15)},
    **{s: 4.0 for s in range(10, 13)},
}

class TestListeningAndReadingBandConversion:
    @pytest.mark.parametrize(
        ("skill", "table"),
        [("listening", OFFICIAL_LISTENING_BANDS), ("reading", OFFICIAL_ACADEMIC_READING_BANDS)],
    )
    def test_raw_scores_ten_to_forty_match_official_table(self, skill: str, table: dict[int, float]) -> None:
        for raw_score, expected_band in table.items():
            response = run_cli_json("band", payload={"skill": skill, "raw_score": raw_score}, timeout=10.0)
            assert response["band_score"] == expected_band, f"{skill} raw_score={raw_score}: {response}"

    @pytest.mark.parametrize("skill", ["listening", "reading"])
    def test_full_range_is_monotonic_half_band_scale(self, skill: str) -> None:
        bands: list[float] = []
        for raw_score in range(0, 41):
            band = float(run_cli_json("band", payload={"skill": skill, "raw_score": raw_score}, timeout=10.0)["band_score"])
            assert 0.0 <= band <= 9.0
            assert (band * 2.0).is_integer(), f"Band must be a half-band step, got {band}"
            bands.append(band)
        assert bands[0] == 0.0 and bands[40] == 9.0
        assert all(bands[i] <= bands[i + 1] for i in range(40))
        assert all(bands[i] <= 3.5 for i in range(1, 10))

    def test_academic_reading_differs_from_listening_at_known_thresholds(self) -> None:
        for raw_score, exp_l, exp_r in ((15, 4.5, 5.0), (18, 5.5, 5.0), (26, 6.5, 6.0), (32, 7.5, 7.0)):
            assert run_cli_json("band", payload={"skill": "listening", "raw_score": raw_score}, timeout=10.0)["band_score"] == exp_l
            assert run_cli_json("band", payload={"skill": "reading", "raw_score": raw_score}, timeout=10.0)["band_score"] == exp_r

class TestBandInputValidation:
    @pytest.mark.parametrize("invalid_raw", [-1, -10, 41, 100])
    def test_out_of_range_raw_score_exits_with_nonzero_status(self, invalid_raw: int) -> None:
        res = run_cli_raw("band", payload={"skill": "listening", "raw_score": invalid_raw}, timeout=10.0)
        assert res.returncode != 0, f"Expected non-zero exit for raw_score={invalid_raw}, got stdout={res.stdout}"

    @pytest.mark.parametrize("invalid_skill", ["writing", "speaking", "vocabulary", ""])
    def test_unsupported_skill_exits_with_nonzero_status(self, invalid_skill: str) -> None:
        res = run_cli_raw("band", payload={"skill": invalid_skill, "raw_score": 25}, timeout=10.0)
        assert res.returncode != 0, f"Expected non-zero exit for skill={invalid_skill!r}, got stdout={res.stdout}"

class TestOverallBandRounding:
    @pytest.mark.parametrize(
        ("scores", "expected"),
        [
            # 4-score boundaries: .0, .125 -> .0, .25 -> .5, .375 -> .5, .5, .625 -> .5, .75 -> +1.0, .875 -> +1.0
            ([6.0, 6.0, 6.0, 6.0], 6.0), ([6.0, 6.0, 6.0, 6.5], 6.0),
            ([6.0, 6.5, 6.5, 6.0], 6.5), ([6.5, 6.5, 6.0, 6.0], 6.5),
            ([7.0, 6.0, 6.0, 6.0], 6.5), ([0.0, 0.0, 0.5, 0.5], 0.5),
            ([6.5, 6.5, 6.5, 6.0], 6.5), ([6.5, 6.5, 6.5, 6.5], 6.5),
            ([6.5, 6.5, 6.5, 7.0], 6.5), ([6.5, 7.0, 7.0, 6.5], 7.0),
            ([7.5, 6.5, 6.5, 6.5], 7.0), ([7.0, 7.0, 7.0, 6.5], 7.0),
            ([8.5, 9.0, 9.0, 8.5], 9.0), ([5.5, 6.0, 6.0, 5.5], 6.0),
            ([0.0, 0.0, 0.0, 0.0], 0.0), ([9.0, 9.0, 9.0, 9.0], 9.0),
            # 2-score and 3-score boundaries used by recent-3 skill/overall averaging
            ([6.0, 6.5], 6.5), ([6.5, 7.0], 7.0),
            ([6.0, 6.0, 6.5], 6.0), ([6.0, 6.5, 6.5], 6.5),
            ([6.5, 6.5, 7.0], 6.5), ([6.5, 7.0, 7.0], 7.0),
        ],
    )
    def test_overall_band_rounding_matches_official_rules(self, scores: list[float], expected: float) -> None:
        assert run_cli_json("overall", payload={"scores": scores}, timeout=10.0)["overall"] == expected

    @pytest.mark.parametrize("bad_scores", [[], [-0.5, 6.0, 6.0, 6.0], [9.5, 7.0, 7.0, 7.0]])
    def test_empty_or_invalid_scores_exit_with_nonzero_status(self, bad_scores: list[float]) -> None:
        assert run_cli_raw("overall", payload={"scores": bad_scores}, timeout=10.0).returncode != 0


class TestSkillBandTruncation:
    @pytest.mark.parametrize(
        ("scores", "expected"),
        [
            # Integer 4-criterion averages truncate down to 0.5 steps: .0 -> .0, .25 -> .0, .5 -> .5, .75 -> .5
            ([6, 6, 6, 6], 6.0),
            ([6, 6, 6, 7], 6.0),  # 6.25 -> 6.0 (overall would round up to 6.5)
            ([6, 6, 7, 7], 6.5),  # 6.50 -> 6.5
            ([6, 7, 7, 7], 6.5),  # 6.75 -> 6.5 (overall would round up to 7.0)
            ([7, 7, 7, 7], 7.0),
            ([8, 9, 9, 9], 8.5),  # 8.75 -> 8.5
            ([0, 0, 0, 1], 0.0),  # 0.25 -> 0.0
            ([9, 9, 9, 9], 9.0),
            ([5, 5, 5, 4], 4.5),  # 4.75 -> 4.5
            ([5, 5, 5, 6], 5.0),  # 5.25 -> 5.0
        ],
    )
    def test_skill_band_truncates_down_to_half_band(self, scores: list[int], expected: float) -> None:
        assert run_cli_json("skill-band", payload={"scores": scores}, timeout=10.0)["band_score"] == expected

    @pytest.mark.parametrize(
        "bad_scores",
        [[], [-1, 6, 6, 6], [10, 7, 7, 7], [6.5, 6, 6, 6], [5, 5, 5, 4.5], [5.1, 6, 6, 6]],
    )
    def test_skill_band_rejects_empty_non_integer_or_out_of_range_scores(self, bad_scores: list[float]) -> None:
        assert run_cli_raw("skill-band", payload={"scores": bad_scores}, timeout=10.0).returncode != 0


def _rec(
    skill: str,
    band: float,
    date: str,
    key: str = "",
    *,
    log_id: int | None = None,
) -> dict[str, object]:
    out: dict[str, object] = {
        "skill": skill,
        "band_score": band,
        "practiced_date": date,
        "canonical_test_key": key,
    }
    if log_id is not None:
        out["log_id"] = log_id
    return out


def _full_test_records(
    key: str,
    bands: tuple[float, float, float, float],
    dates: str | tuple[str, str, str, str],
) -> list[dict[str, object]]:
    date_tuple = (dates, dates, dates, dates) if isinstance(dates, str) else dates
    return [
        _rec(skill, band, dt, key)
        for skill, band, dt in zip(("listening", "reading", "writing", "speaking"), bands, date_tuple)
    ]


class TestDashboardOverallAggregation:
    def test_same_test_pairing_and_latest_three_window_for_overall_and_skills(self) -> None:
        records = [
            *_full_test_records("cambridge:15:test:1", (4.0, 5.5, 5.0, 5.0), "2026-12-01"),  # overall 5.0 (4th oldest -> dropped)
            *_full_test_records("cambridge:15:test:2", (5.5, 7.0, 6.0, 6.5), "2026-12-02"),  # overall 6.25 -> 6.5
            *_full_test_records("cambridge:15:test:3", (6.0, 7.5, 6.0, 6.5), "2026-12-03"),  # overall 6.5
            *_full_test_records("cambridge:15:test:4", (6.5, 8.0, 6.0, 6.5), "2026-12-04"),  # overall 6.75 -> 7.0
        ]
        response = run_cli_json("dashboard-overall", payload={"records": records}, timeout=10.0)
        # Latest 3 complete 4-skill overalls: [6.5, 6.5, 7.0] -> avg 6.6667 -> 6.5
        assert response["overall"] == 6.5
        # Latest 3 per skill: L [5.5,6.0,6.5]->6.0, R [7.0,7.5,8.0]->7.5, W [6.0,6.0,6.0]->6.0, S [6.5,6.5,6.5]->6.5
        assert response["skills"] == {"listening": 6.0, "reading": 7.5, "writing": 6.0, "speaking": 6.5}

    def test_mismatched_tests_across_four_skills_return_null_overall_with_rounded_skills(self) -> None:
        records = [
            _rec("listening", 6.5, "2026-12-01", "cambridge:16:test:1"),
            _rec("reading", 7.0, "2026-12-02", "cambridge:16:test:2"),
            _rec("writing", 6.0, "2026-12-03", "cambridge:16:test:3"),
            _rec("speaking", 6.5, "2026-12-04", "cambridge:16:test:4"),
        ]
        res = run_cli_json("dashboard-overall", payload={"records": records}, timeout=10.0)
        assert res["overall"] is None
        assert res["skills"] == {"listening": 6.5, "reading": 7.0, "writing": 6.0, "speaking": 6.5}

    def test_incomplete_second_test_updates_only_skill_average_with_half_band_rounding(self) -> None:
        # Mirrors real user data: Test 1 complete (L=4.5, R=6.5, W=5.0, S=5.0 -> 5.25 -> 5.5),
        # Test 2 only has Reading=7.0 -> Reading avg (6.5+7.0)/2 = 6.75 -> 7.0, Overall stays 5.5.
        records = [
            *_full_test_records("cambridge:16:test:1", (4.5, 6.5, 5.0, 5.0), ("2026-12-05", "2026-12-05", "2026-12-07", "2026-12-08")),
            _rec("reading", 7.0, "2026-12-09", "cambridge:16:test:2"),
        ]
        res = run_cli_json("dashboard-overall", payload={"records": records}, timeout=10.0)
        assert res["overall"] == 5.5
        assert res["skills"] == {"listening": 4.5, "reading": 7.0, "writing": 5.0, "speaking": 5.0}

    def test_average_of_per_test_rounded_overalls_diverges_from_overall_of_skill_averages(self) -> None:
        # Test 1: [6.5, 6.5, 6.0, 6.0] -> avg 6.25 -> 6.5
        # Test 2: [6.0, 6.0, 6.5, 6.5] -> avg 6.25 -> 6.5
        # Test 3: [6.0, 6.0, 6.0, 6.0] -> avg 6.00 -> 6.0
        # Per-skill means are all 6.1667 -> 6.0 (so overall of raw OR rounded skill averages would be 6.0!),
        # whereas average of per-test rounded overalls is (6.5 + 6.5 + 6.0) / 3 = 6.3333 -> 6.5.
        records = [
            *_full_test_records("cambridge:16:test:1", (6.5, 6.5, 6.0, 6.0), "2026-12-01"),
            *_full_test_records("cambridge:16:test:2", (6.0, 6.0, 6.5, 6.5), "2026-12-02"),
            *_full_test_records("cambridge:16:test:3", (6.0, 6.0, 6.0, 6.0), "2026-12-03"),
        ]
        res = run_cli_json("dashboard-overall", payload={"records": records}, timeout=10.0)
        assert res["skills"] == {"listening": 6.0, "reading": 6.0, "writing": 6.0, "speaking": 6.0}
        assert res["overall"] == 6.5

    def test_chronological_ordering_by_completion_date_and_deterministic_numeric_tie_breaker(self) -> None:
        # Test 1 started earliest (12-01) with high score 8.5, but finished Speaking latest on 12-10 -> completionDate=12-10.
        # Tests 2, 3, 4 finished on 12-02, 12-03, 12-04 -> latest 3 sets are Test 3 (6.0), Test 4 (6.5), Test 1 (8.5);
        # Test 2 (5.0) is evicted! Avg = (6.0 + 6.5 + 8.5) / 3 = 7.0.
        records = [
            *_full_test_records("cambridge:16:test:1", (8.5, 8.5, 8.5, 8.5), ("2026-12-01", "2026-12-01", "2026-12-01", "2026-12-10")),
            *_full_test_records("cambridge:16:test:2", (5.0, 5.0, 5.0, 5.0), "2026-12-02"),
            *_full_test_records("cambridge:16:test:3", (6.0, 6.0, 6.0, 6.0), "2026-12-03"),
            *_full_test_records("cambridge:16:test:4", (6.5, 6.5, 6.5, 6.5), "2026-12-04"),
        ]
        res = run_cli_json("dashboard-overall", payload={"records": records}, timeout=10.0)
        assert res["overall"] == 7.0

        # Tie on completionDate=2026-12-10: numeric ordering puts test:1 < test:2 < test:3 < test:10,
        # so test:1 (4.0) drops out and latest 3 are test:2 (6.0), test:3 (7.0), test:10 (8.0) -> overall 7.0.
        tied_records = [
            *_full_test_records("cambridge:16:test:10", (8.0, 8.0, 8.0, 8.0), "2026-12-10"),
            *_full_test_records("cambridge:16:test:2", (6.0, 6.0, 6.0, 6.0), "2026-12-10"),
            *_full_test_records("cambridge:16:test:1", (4.0, 4.0, 4.0, 4.0), "2026-12-10"),
            *_full_test_records("cambridge:16:test:3", (7.0, 7.0, 7.0, 7.0), "2026-12-10"),
        ]
        tied = run_cli_json("dashboard-overall", payload={"records": tied_records}, timeout=10.0)
        assert tied["overall"] == 7.0

    def test_standalone_unkeyed_entity_and_seasonal_keys_never_pair_for_overall(self) -> None:
        # Even if identical non-cross-skill keys appear across all 4 skills, overall must remain null.
        for bad_key in ("", "entity:42", "koolearn:listening:entity:42", "seasonal:speaking:hometown", "cambridge:16"):
            records = [_rec(s, 7.0, "2026-12-05", bad_key) for s in ("listening", "reading", "writing", "speaking")]
            res = run_cli_json("dashboard-overall", payload={"records": records}, timeout=10.0)
            assert res["overall"] is None, f"Non-cross-skill key {bad_key!r} must not pair: {res}"
            assert res["skills"] == {"listening": 7.0, "reading": 7.0, "writing": 7.0, "speaking": 7.0}

    @pytest.mark.parametrize(
        ("scores", "expected"),
        [
            ([6.0, 6.5], 6.5),        # .25 -> .5
            ([6.5, 7.0], 7.0),        # .75 -> +1.0
            ([6.0, 6.0, 6.5], 6.0),   # .1667 -> .0
            ([6.0, 6.5, 6.5], 6.5),   # .3333 -> .5
            ([6.5, 6.5, 7.0], 6.5),   # .6667 -> .5
            ([6.5, 7.0, 7.0], 7.0),   # .8333 -> +1.0
        ],
    )
    def test_uniform_half_band_rounding_boundaries_for_all_four_skills_and_overall(
        self, scores: list[float], expected: float
    ) -> None:
        # Check all 4 skills individually via unkeyed legacy `skills` payload (overall=null, skills 0.5-rounded)
        skill_res = run_cli_json(
            "dashboard-overall",
            payload={"skills": {s: scores for s in ("listening", "reading", "writing", "speaking")}},
            timeout=10.0,
        )
        assert skill_res["overall"] is None
        for s in ("listening", "reading", "writing", "speaking"):
            assert skill_res["skills"][s] == expected

        # Check overall across the same N complete 4-skill sets where each set's overall == score
        records = [
            rec
            for idx, sc in enumerate(scores, 1)
            for rec in _full_test_records(f"cambridge:17:test:{idx}", (sc, sc, sc, sc), f"2026-12-0{idx}")
        ]
        overall_res = run_cli_json("dashboard-overall", payload={"records": records}, timeout=10.0)
        assert overall_res["overall"] == expected
        for s in ("listening", "reading", "writing", "speaking"):
            assert overall_res["skills"][s] == expected

    def test_legacy_unkeyed_skills_payload_and_empty_inputs(self) -> None:
        partial = run_cli_json(
            "dashboard-overall",
            payload={"skills": {"listening": [6.0, 6.5], "reading": [6.5, 7.0], "writing": [6.0, 6.0, 6.5], "speaking": []}},
            timeout=10.0,
        )
        assert partial["overall"] is None
        assert partial["skills"] == {"listening": 6.5, "reading": 7.0, "writing": 6.0, "speaking": None}

        empty_skills = run_cli_json(
            "dashboard-overall",
            payload={"skills": {k: [] for k in ("listening", "reading", "writing", "speaking")}},
            timeout=10.0,
        )
        assert empty_skills["overall"] is None
        assert all(empty_skills["skills"][k] is None for k in ("listening", "reading", "writing", "speaking"))

        empty_records = run_cli_json("dashboard-overall", payload={"records": []}, timeout=10.0)
        assert empty_records["overall"] is None
        assert all(empty_records["skills"][k] is None for k in ("listening", "reading", "writing", "speaking"))

    @pytest.mark.parametrize(
        "bad_payload",
        [
            {},
            {"records": [], "skills": {"listening": [6.0]}},
            {"records": [{"skill": "listening", "band_score": 9.5, "practiced_date": "2026-12-01", "canonical_test_key": "cambridge:16:test:1"}]},
            {"records": [{"skill": "listening", "band_score": -0.5, "practiced_date": "2026-12-01", "canonical_test_key": "cambridge:16:test:1"}]},
            {"records": [{"skill": "vocab", "band_score": 6.0, "practiced_date": "2026-12-01"}]},
            {"skills": {"listening": [10.0]}},
        ],
    )
    def test_dashboard_overall_rejects_invalid_payloads(self, bad_payload: dict[str, object]) -> None:
        assert run_cli_raw("dashboard-overall", payload=bad_payload, timeout=10.0).returncode != 0
