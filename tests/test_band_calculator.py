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
            # Quarter-point averages round up to half-band
            ([6.0, 6.5, 6.5, 6.0], 6.5), ([6.5, 6.5, 6.0, 6.0], 6.5),
            ([7.0, 6.0, 6.0, 6.0], 6.5), ([0.0, 0.0, 0.5, 0.5], 0.5),
            # Three-quarter averages round up to next whole band
            ([6.5, 7.0, 7.0, 6.5], 7.0), ([7.5, 6.5, 6.5, 6.5], 7.0),
            ([8.5, 9.0, 9.0, 8.5], 9.0), ([5.5, 6.0, 6.0, 5.5], 6.0),
            # Eighth-point and exact averages round to nearest half-band
            ([6.0, 6.0, 6.0, 6.0], 6.0), ([6.5, 6.5, 6.5, 6.5], 6.5),
            ([6.0, 6.0, 6.0, 6.5], 6.0), ([6.5, 6.5, 6.5, 6.0], 6.5),
            ([6.5, 6.5, 6.5, 7.0], 6.5), ([7.0, 7.0, 7.0, 6.5], 7.0),
            ([0.0, 0.0, 0.0, 0.0], 0.0), ([9.0, 9.0, 9.0, 9.0], 9.0),
        ],
    )
    def test_overall_band_rounding_matches_official_rules(self, scores: list[float], expected: float) -> None:
        assert run_cli_json("overall", payload={"scores": scores}, timeout=10.0)["overall"] == expected

    @pytest.mark.parametrize("bad_scores", [[], [-0.5, 6.0, 6.0, 6.0], [9.5, 7.0, 7.0, 7.0]])
    def test_empty_or_invalid_scores_exit_with_nonzero_status(self, bad_scores: list[float]) -> None:
        assert run_cli_raw("overall", payload={"scores": bad_scores}, timeout=10.0).returncode != 0


class TestDashboardOverallAggregation:
    def test_dashboard_uses_only_latest_three_records_per_skill(self) -> None:
        response = run_cli_json(
            "dashboard-overall",
            payload={
                "skills": {
                    "listening": [4.0, 4.5, 5.5, 6.0, 6.5],
                    "reading": [5.5, 7.0, 7.5, 8.0],
                    "writing": [5.0, 5.5, 6.0, 6.0, 6.0],
                    "speaking": [5.0, 6.5, 6.5, 6.5],
                }
            },
            timeout=10.0,
        )
        assert response["overall"] == 6.5
        for k, exp in (("listening", 6.0), ("reading", 7.5), ("writing", 6.0), ("speaking", 6.5)):
            assert response["skills"][k] == pytest.approx(exp, abs=1e-6)

    @pytest.mark.parametrize(
        ("skills", "expected_overall"),
        [
            ({"listening": [6.0], "reading": [7.0, 7.0], "writing": [6.0, 6.0], "speaking": [6.0]}, 6.5),
            ({"listening": [6.0, 6.5, 7.0], "reading": [7.0, 7.0, 7.0], "writing": [6.5, 6.5], "speaking": [7.0]}, 7.0),
        ],
    )
    def test_dashboard_applies_official_rounding_across_skill_averages(
        self, skills: dict[str, list[float]], expected_overall: float
    ) -> None:
        assert run_cli_json("dashboard-overall", payload={"skills": skills}, timeout=10.0)["overall"] == expected_overall

    def test_dashboard_returns_null_overall_when_any_skill_has_no_records(self) -> None:
        partial = run_cli_json(
            "dashboard-overall",
            payload={"skills": {"listening": [6.0, 6.5], "reading": [7.5], "writing": [6.0], "speaking": []}},
            timeout=10.0,
        )
        assert partial["overall"] is None
        assert partial["skills"]["listening"] == pytest.approx(6.25, abs=1e-6)
        assert partial["skills"]["reading"] == pytest.approx(7.5, abs=1e-6)
        assert partial["skills"]["writing"] == pytest.approx(6.0, abs=1e-6)
        assert partial["skills"]["speaking"] is None

        empty = run_cli_json(
            "dashboard-overall",
            payload={"skills": {k: [] for k in ("listening", "reading", "writing", "speaking")}},
            timeout=10.0,
        )
        assert empty["overall"] is None
        assert all(empty["skills"][k] is None for k in ("listening", "reading", "writing", "speaking"))
