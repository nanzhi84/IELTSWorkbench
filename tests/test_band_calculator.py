from __future__ import annotations

import json
import subprocess
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
CLI_BIN = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"

OFFICIAL_LISTENING_BANDS: dict[int, float] = {
    **{score: 9.0 for score in range(39, 41)},
    **{score: 8.5 for score in range(37, 39)},
    **{score: 8.0 for score in range(35, 37)},
    **{score: 7.5 for score in range(32, 35)},
    **{score: 7.0 for score in range(30, 32)},
    **{score: 6.5 for score in range(26, 30)},
    **{score: 6.0 for score in range(23, 26)},
    **{score: 5.5 for score in range(18, 23)},
    **{score: 5.0 for score in range(16, 18)},
    **{score: 4.5 for score in range(13, 16)},
    **{score: 4.0 for score in range(10, 13)},
}

OFFICIAL_ACADEMIC_READING_BANDS: dict[int, float] = {
    **{score: 9.0 for score in range(39, 41)},
    **{score: 8.5 for score in range(37, 39)},
    **{score: 8.0 for score in range(35, 37)},
    **{score: 7.5 for score in range(33, 35)},
    **{score: 7.0 for score in range(30, 33)},
    **{score: 6.5 for score in range(27, 30)},
    **{score: 6.0 for score in range(23, 27)},
    **{score: 5.5 for score in range(19, 23)},
    **{score: 5.0 for score in range(15, 19)},
    **{score: 4.5 for score in range(13, 15)},
    **{score: 4.0 for score in range(10, 13)},
}


def _invoke_core_cli(subcommand: str, payload: Any) -> subprocess.CompletedProcess[str]:
    assert CLI_BIN.exists(), f"Core CLI executable not built yet: {CLI_BIN}"
    return subprocess.run(
        [str(CLI_BIN), subcommand],
        input=json.dumps(payload),
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=10,
    )


def _invoke_core_cli_json(subcommand: str, payload: Any) -> dict[str, Any]:
    result = _invoke_core_cli(subcommand, payload)
    assert result.returncode == 0, (
        f"ielts-cli {subcommand} failed with exit code {result.returncode}\n"
        f"stdout: {result.stdout}\nstderr: {result.stderr}"
    )
    return json.loads(result.stdout)


class TestListeningBandConversion:
    def test_raw_scores_ten_to_forty_match_official_listening_table(self) -> None:
        for raw_score, expected_band in OFFICIAL_LISTENING_BANDS.items():
            response = _invoke_core_cli_json(
                "band", {"skill": "listening", "raw_score": raw_score}
            )
            assert response["band_score"] == expected_band, (
                f"Listening raw_score={raw_score}: expected {expected_band}, got {response}"
            )

    def test_full_listening_range_is_monotonic_half_band_scale(self) -> None:
        bands: list[float] = []
        for raw_score in range(0, 41):
            response = _invoke_core_cli_json(
                "band", {"skill": "listening", "raw_score": raw_score}
            )
            band = float(response["band_score"])
            assert 0.0 <= band <= 9.0
            assert (band * 2.0).is_integer(), f"Band must be a half-band step, got {band}"
            bands.append(band)

        assert bands[0] == 0.0
        assert bands[40] == 9.0
        assert all(bands[i] <= bands[i + 1] for i in range(40))
        assert all(bands[i] <= 3.5 for i in range(1, 10))


class TestAcademicReadingBandConversion:
    def test_raw_scores_ten_to_forty_match_official_academic_reading_table(self) -> None:
        for raw_score, expected_band in OFFICIAL_ACADEMIC_READING_BANDS.items():
            response = _invoke_core_cli_json(
                "band", {"skill": "reading", "raw_score": raw_score}
            )
            assert response["band_score"] == expected_band, (
                f"Reading raw_score={raw_score}: expected {expected_band}, got {response}"
            )

    def test_academic_reading_differs_from_listening_at_known_thresholds(self) -> None:
        divergent_cases = [
            (15, 4.5, 5.0),
            (18, 5.5, 5.0),
            (26, 6.5, 6.0),
            (32, 7.5, 7.0),
        ]
        for raw_score, expected_listening, expected_reading in divergent_cases:
            listening = _invoke_core_cli_json(
                "band", {"skill": "listening", "raw_score": raw_score}
            )["band_score"]
            reading = _invoke_core_cli_json(
                "band", {"skill": "reading", "raw_score": raw_score}
            )["band_score"]
            assert listening == expected_listening
            assert reading == expected_reading

    def test_full_academic_reading_range_is_monotonic_half_band_scale(self) -> None:
        bands: list[float] = []
        for raw_score in range(0, 41):
            response = _invoke_core_cli_json(
                "band", {"skill": "reading", "raw_score": raw_score}
            )
            band = float(response["band_score"])
            assert 0.0 <= band <= 9.0
            assert (band * 2.0).is_integer(), f"Band must be a half-band step, got {band}"
            bands.append(band)

        assert bands[0] == 0.0
        assert bands[40] == 9.0
        assert all(bands[i] <= bands[i + 1] for i in range(40))
        assert all(bands[i] <= 3.5 for i in range(1, 10))


class TestBandInputValidation:
    def test_out_of_range_raw_score_exits_with_nonzero_status(self) -> None:
        for invalid_raw in (-1, -10, 41, 100):
            result = _invoke_core_cli(
                "band", {"skill": "listening", "raw_score": invalid_raw}
            )
            assert result.returncode != 0, (
                f"Expected non-zero exit for raw_score={invalid_raw}, got stdout={result.stdout}"
            )

    def test_unsupported_skill_exits_with_nonzero_status(self) -> None:
        for invalid_skill in ("writing", "speaking", "vocabulary", ""):
            result = _invoke_core_cli(
                "band", {"skill": invalid_skill, "raw_score": 25}
            )
            assert result.returncode != 0, (
                f"Expected non-zero exit for skill={invalid_skill!r}, got stdout={result.stdout}"
            )


class TestOverallBandRounding:
    def test_quarter_point_average_rounds_up_to_half_band(self) -> None:
        cases = [
            ([6.0, 6.5, 6.5, 6.0], 6.5),
            ([6.5, 6.5, 6.0, 6.0], 6.5),
            ([7.0, 6.0, 6.0, 6.0], 6.5),
            ([0.0, 0.0, 0.5, 0.5], 0.5),
        ]
        for scores, expected in cases:
            response = _invoke_core_cli_json("overall", {"scores": scores})
            assert response["overall"] == expected

    def test_three_quarter_average_rounds_up_to_next_whole_band(self) -> None:
        cases = [
            ([6.5, 7.0, 7.0, 6.5], 7.0),
            ([7.5, 6.5, 6.5, 6.5], 7.0),
            ([8.5, 9.0, 9.0, 8.5], 9.0),
            ([5.5, 6.0, 6.0, 5.5], 6.0),
        ]
        for scores, expected in cases:
            response = _invoke_core_cli_json("overall", {"scores": scores})
            assert response["overall"] == expected

    def test_eighth_point_and_exact_averages_round_to_nearest_half_band(self) -> None:
        cases = [
            ([6.0, 6.0, 6.0, 6.0], 6.0),
            ([6.5, 6.5, 6.5, 6.5], 6.5),
            ([6.0, 6.0, 6.0, 6.5], 6.0),  # 6.125 -> 6.0
            ([6.5, 6.5, 6.5, 6.0], 6.5),  # 6.375 -> 6.5
            ([6.5, 6.5, 6.5, 7.0], 6.5),  # 6.625 -> 6.5
            ([7.0, 7.0, 7.0, 6.5], 7.0),  # 6.875 -> 7.0
            ([0.0, 0.0, 0.0, 0.0], 0.0),
            ([9.0, 9.0, 9.0, 9.0], 9.0),
        ]
        for scores, expected in cases:
            response = _invoke_core_cli_json("overall", {"scores": scores})
            assert response["overall"] == expected

    def test_empty_or_invalid_scores_exit_with_nonzero_status(self) -> None:
        for bad_scores in ([], [-0.5, 6.0, 6.0, 6.0], [9.5, 7.0, 7.0, 7.0]):
            result = _invoke_core_cli("overall", {"scores": bad_scores})
            assert result.returncode != 0


class TestDashboardOverallAggregation:
    def test_dashboard_uses_only_latest_three_records_per_skill(self) -> None:
        payload = {
            "skills": {
                "listening": [4.0, 4.5, 5.5, 6.0, 6.5],  # latest 3 avg = 6.0
                "reading": [5.5, 7.0, 7.5, 8.0],         # latest 3 avg = 7.5
                "writing": [5.0, 5.5, 6.0, 6.0, 6.0],    # latest 3 avg = 6.0
                "speaking": [5.0, 6.5, 6.5, 6.5],        # latest 3 avg = 6.5
            }
        }
        response = _invoke_core_cli_json("dashboard-overall", payload)
        assert response["overall"] == 6.5
        assert response["skills"]["listening"] == pytest.approx(6.0, abs=1e-6)
        assert response["skills"]["reading"] == pytest.approx(7.5, abs=1e-6)
        assert response["skills"]["writing"] == pytest.approx(6.0, abs=1e-6)
        assert response["skills"]["speaking"] == pytest.approx(6.5, abs=1e-6)

    def test_dashboard_applies_official_rounding_across_skill_averages(self) -> None:
        quarter_payload = {
            "skills": {
                "listening": [6.0],
                "reading": [7.0, 7.0],
                "writing": [6.0, 6.0],
                "speaking": [6.0],
            }
        }
        quarter_resp = _invoke_core_cli_json("dashboard-overall", quarter_payload)
        assert quarter_resp["overall"] == 6.5  # mean 6.25 -> 6.5

        three_quarter_payload = {
            "skills": {
                "listening": [6.0, 6.5, 7.0],  # 6.5
                "reading": [7.0, 7.0, 7.0],    # 7.0
                "writing": [6.5, 6.5],         # 6.5
                "speaking": [7.0],             # 7.0
            }
        }
        three_quarter_resp = _invoke_core_cli_json("dashboard-overall", three_quarter_payload)
        assert three_quarter_resp["overall"] == 7.0  # mean 6.75 -> 7.0

    def test_dashboard_returns_null_overall_when_any_skill_has_no_records(self) -> None:
        partial_payload = {
            "skills": {
                "listening": [6.0, 6.5],
                "reading": [7.5],
                "writing": [6.0],
                "speaking": [],
            }
        }
        partial_resp = _invoke_core_cli_json("dashboard-overall", partial_payload)
        assert partial_resp["overall"] is None
        assert partial_resp["skills"]["listening"] == pytest.approx(6.25, abs=1e-6)
        assert partial_resp["skills"]["reading"] == pytest.approx(7.5, abs=1e-6)
        assert partial_resp["skills"]["writing"] == pytest.approx(6.0, abs=1e-6)
        assert partial_resp["skills"]["speaking"] is None

        empty_payload = {
            "skills": {
                "listening": [],
                "reading": [],
                "writing": [],
                "speaking": [],
            }
        }
        empty_resp = _invoke_core_cli_json("dashboard-overall", empty_payload)
        assert empty_resp["overall"] is None
        assert all(empty_resp["skills"][k] is None for k in ("listening", "reading", "writing", "speaking"))
