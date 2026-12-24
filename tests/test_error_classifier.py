from __future__ import annotations

import json
from typing import Any

import pytest

from conftest import FIXTURES_DIR, run_cli_json


def _classify_listening(items: list[dict[str, Any]]) -> dict[int, str]:
    parsed = run_cli_json("classify-listening", payload=items, timeout=10.0)
    assert isinstance(parsed, list) and len(parsed) == len(items)
    return {entry["q_num"]: entry["auto_error_type"] for entry in parsed}


def _item(
    q_num: int,
    user_answer: str,
    correct_answer: str,
    *,
    part: int = 1,
    is_correct: bool = False,
    is_guessed: bool = False,
    official_explanation: str = "",
) -> dict[str, Any]:
    return {
        "q_num": q_num,
        "part": part,
        "user_answer": user_answer,
        "correct_answer": correct_answer,
        "is_correct": is_correct,
        "is_guessed": is_guessed,
        "official_explanation": official_explanation,
    }


class TestListeningBlankClassification:
    def test_isolated_empty_and_whitespace_answers_marked_as_missed_blank(self) -> None:
        labels = _classify_listening(
            [
                _item(1, "harbour", "harbour", is_correct=True),
                _item(2, "", "reception"),
                _item(3, "bridge", "bridge", is_correct=True),
                _item(4, "   \t\n ", "ticket"),
                _item(5, "garden", "garden", is_correct=True),
            ]
        )
        assert labels[2] == "missed_blank" and labels[4] == "missed_blank"

    def test_two_or_more_consecutive_blanks_all_marked_as_lost_track(self) -> None:
        labels = _classify_listening(
            [
                _item(1, "harbour", "harbour", is_correct=True),
                _item(2, "", "pavilion"),
                _item(3, "   ", "orchard"),
                _item(4, "fountain", "fountain", is_correct=True),
                _item(5, "\t", "greenhouse"),
                _item(6, "", "terrace"),
                _item(7, "  \n", "pond"),
                _item(8, "gate", "gate", is_correct=True),
                _item(9, "", "bench"),
            ]
        )
        assert [labels[q] for q in (2, 3, 5, 6, 7)] == ["lost_track"] * 5
        assert labels[9] == "missed_blank"


class TestListeningSpellingAndFormClassification:
    @pytest.mark.parametrize(
        "pairs",
        [
            pytest.param(
                [
                    ("book", "books"),
                    ("  Books! ", "book"),
                    ("bus", "buses"),
                    ("boxes", "box"),
                    ("walk", "walked"),
                    ("developed.", "develop"),
                    ("park", "parking"),
                    ("Parking,", "park"),
                ],
                id="inflection_and_normalization",
            ),
            pytest.param(
                [
                    ("13", "30"),
                    ("30", "13"),
                    ("14", "40"),
                    ("50", "15"),
                    ("16", "60"),
                    ("70", "17"),
                    ("18", "80"),
                    ("90", "19"),
                    ("thirteen", "thirty"),
                    ("thirty", "thirteen"),
                    ("fourteen", "forty"),
                    ("forty", "fourteen"),
                    ("fifteen", "fifty"),
                    ("fifty", "fifteen"),
                    ("sixteen", "sixty"),
                    ("seventy", "seventeen"),
                    ("eighteen", "eighty"),
                    ("ninety", "nineteen"),
                ],
                id="teen_and_ty_pairs",
            ),
            pytest.param(
                [
                    ("libary", "library"),
                    ("accomodation", "accommodation"),
                    ("recieve", "receive"),
                    ("recieev", "receive"),
                    ("envirnoment", "environment"),
                    ("febuary", "february"),
                    ("restarant", "restaurant"),
                    ("universty", "university"),
                ],
                id="close_damerau_levenshtein_typos",
            ),
        ],
    )
    def test_spelling_and_form_pairs_marked_as_spelling_form(self, pairs: list[tuple[str, str]]) -> None:
        items = [_item(i + 1, u, c) for i, (u, c) in enumerate(pairs)]
        labels = _classify_listening(items)
        for i, (u, c) in enumerate(pairs, 1):
            assert labels[i] == "spelling_form", f"{u!r} vs {c!r}: got {labels[i]!r}"

    def test_short_or_distant_words_not_marked_as_spelling_form(self) -> None:
        labels = _classify_listening(
            [
                _item(1, "cat", "hat"),
                _item(2, "pen", "ten"),
                _item(3, "camera", "cinema"),
                _item(4, "garden", "bridge"),
            ]
        )
        assert all(labels[q] == "needs_review" for q in range(1, 5))


class TestListeningDistractorClassification:
    def test_wrong_answer_as_whole_word_in_transcript_marked_as_distractor_trap(self) -> None:
        labels = _classify_listening(
            [
                _item(
                    1,
                    "Monday",
                    "Friday",
                    official_explanation="The club used to meet on Monday, however they moved it to Friday.",
                ),
                _item(
                    2,
                    "station",
                    "harbour",
                    official_explanation="Wait outside the old Station before heading toward the harbour.",
                ),
                _item(
                    3,
                    "red",
                    "blue",
                    official_explanation="We ordered red folders originally, actually the blue ones arrived.",
                ),
            ]
        )
        assert all(labels[q] == "distractor_trap" for q in range(1, 4))

    @pytest.mark.parametrize(
        "cases",
        [
            pytest.param(
                [
                    ("art", "music", "The department hosts weekly recitals of classical music."),
                    ("car", "ferry", "Passengers must carry boarding passes onto the ferry."),
                ],
                id="substring_inside_longer_word",
            ),
            pytest.param(
                [
                    ("in", "on", "Please sign in before placing badges on the tray."),
                    ("10", "25", "Groups of 10 used to enter early, now up to 25 can enter."),
                ],
                id="short_under_three_chars",
            ),
            pytest.param(
                [
                    ("mountain", "glacier", "Meltwater from a retreating glacier supplied mineral nutrients."),
                    ("biology", "ecology", ""),
                ],
                id="unmatched_wrong_answer",
            ),
        ],
    )
    def test_non_distractor_wrong_answers_fall_back_to_needs_review(self, cases: list[tuple[str, str, str]]) -> None:
        labels = _classify_listening([_item(i + 1, u, c, official_explanation=t) for i, (u, c, t) in enumerate(cases)])
        assert all(labels[i + 1] == "needs_review" for i in range(len(cases)))


class TestListeningCorrectAndFallbackClassification:
    def test_correct_answers_distinguish_guessed_lucky_from_clean_correct(self) -> None:
        labels = _classify_listening(
            [
                _item(1, "castle", "castle", is_correct=True, is_guessed=True),
                _item(2, "harbour", "harbour", is_correct=True, is_guessed=False),
            ]
        )
        assert labels[1] == "guessed_lucky" and labels[2] == ""

    def test_full_listening_fixture_matches_expected_error_categories(self) -> None:
        fixture = json.loads((FIXTURES_DIR / "listening_error_cases.json").read_text(encoding="utf-8"))
        raw_items = [{k: v for k, v in it.items() if k != "expected_auto_error_type"} for it in fixture["items"]]
        labels = _classify_listening(raw_items)
        for it in fixture["items"]:
            assert labels[it["q_num"]] == it["expected_auto_error_type"], (
                f"Fixture q_num={it['q_num']}: {labels[it['q_num']]!r}"
            )
