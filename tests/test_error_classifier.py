from __future__ import annotations

import json
import subprocess
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
CLI_BIN = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"


def _classify_listening(items: list[dict[str, Any]]) -> dict[int, str]:
    assert CLI_BIN.exists(), f"Core CLI executable not built yet: {CLI_BIN}"
    result = subprocess.run(
        [str(CLI_BIN), "classify-listening"],
        input=json.dumps(items),
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert result.returncode == 0, (
        f"ielts-cli classify-listening failed with code {result.returncode}\n"
        f"stdout: {result.stdout}\nstderr: {result.stderr}"
    )
    parsed = json.loads(result.stdout)
    assert isinstance(parsed, list)
    assert len(parsed) == len(items)
    return {entry["q_num"]: entry["auto_error_type"] for entry in parsed}


def _make_item(
    q_num: int,
    user_answer: str,
    correct_answer: str,
    *,
    part: int = 1,
    is_correct: bool = False,
    is_guessed: bool = False,
    transcript_excerpt: str = "",
) -> dict[str, Any]:
    return {
        "q_num": q_num,
        "part": part,
        "user_answer": user_answer,
        "correct_answer": correct_answer,
        "is_correct": is_correct,
        "is_guessed": is_guessed,
        "transcript_excerpt": transcript_excerpt,
    }


class TestListeningBlankClassification:
    def test_isolated_empty_and_whitespace_answers_marked_as_missed_blank(self) -> None:
        items = [
            _make_item(1, "harbour", "harbour", is_correct=True),
            _make_item(2, "", "reception"),
            _make_item(3, "bridge", "bridge", is_correct=True),
            _make_item(4, "   \t\n ", "ticket"),
            _make_item(5, "garden", "garden", is_correct=True),
        ]
        labels = _classify_listening(items)
        assert labels[2] == "missed_blank"
        assert labels[4] == "missed_blank"

    def test_two_or_more_consecutive_blanks_all_marked_as_lost_track(self) -> None:
        items = [
            _make_item(1, "harbour", "harbour", is_correct=True),
            _make_item(2, "", "pavilion"),
            _make_item(3, "   ", "orchard"),
            _make_item(4, "fountain", "fountain", is_correct=True),
            _make_item(5, "\t", "greenhouse"),
            _make_item(6, "", "terrace"),
            _make_item(7, "  \n", "pond"),
            _make_item(8, "gate", "gate", is_correct=True),
            _make_item(9, "", "bench"),
        ]
        labels = _classify_listening(items)
        assert labels[2] == "lost_track"
        assert labels[3] == "lost_track"
        assert labels[5] == "lost_track"
        assert labels[6] == "lost_track"
        assert labels[7] == "lost_track"
        assert labels[9] == "missed_blank"


class TestListeningSpellingAndFormClassification:
    def test_inflection_suffix_differences_and_normalization_marked_as_spelling_form(self) -> None:
        items = [
            _make_item(1, "book", "books"),
            _make_item(2, "  Books! ", "book"),
            _make_item(3, "bus", "buses"),
            _make_item(4, "boxes", "box"),
            _make_item(5, "walk", "walked"),
            _make_item(6, "developed.", "develop"),
            _make_item(7, "park", "parking"),
            _make_item(8, "Parking,", "park"),
        ]

        labels = _classify_listening(items)
        for q_num in range(1, 9):
            assert labels[q_num] == "spelling_form", f"q_num={q_num} got {labels[q_num]!r}"

    def test_teen_and_ty_number_pairs_marked_as_spelling_form(self) -> None:
        pairs = [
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
        ]
        items = [
            _make_item(idx + 1, user_ans, correct_ans)
            for idx, (user_ans, correct_ans) in enumerate(pairs)
        ]
        labels = _classify_listening(items)
        for idx, (user_ans, correct_ans) in enumerate(pairs):
            q_num = idx + 1
            assert labels[q_num] == "spelling_form", (
                f"Expected spelling_form for {user_ans!r} vs {correct_ans!r}, got {labels[q_num]!r}"
            )

    def test_close_damerau_levenshtein_typos_marked_as_spelling_form(self) -> None:
        items = [
            _make_item(1, "libary", "library"),           # deletion distance 1
            _make_item(2, "accomodation", "accommodation"),  # deletion distance 1
            _make_item(3, "recieve", "receive"),          # adjacent transposition DL=1
            _make_item(4, "recieev", "receive"),          # 2 adjacent transpositions DL=2 (Levenshtein=4)
            _make_item(5, "envirnoment", "environment"),  # transposition DL=1
            _make_item(6, "febuary", "february"),         # deletion DL=1
            _make_item(7, "restarant", "restaurant"),     # deletion DL=1
            _make_item(8, "universty", "university"),     # deletion DL=1
        ]
        labels = _classify_listening(items)
        for item in items:
            q_num = item["q_num"]
            assert labels[q_num] == "spelling_form", (
                f"Expected spelling_form for {item['user_answer']!r} vs {item['correct_answer']!r}, "
                f"got {labels[q_num]!r}"
            )

    def test_short_or_distant_words_not_marked_as_spelling_form(self) -> None:
        items = [
            _make_item(1, "cat", "hat"),          # length 3 < 4
            _make_item(2, "pen", "ten"),          # length 3 < 4
            _make_item(3, "camera", "cinema"),    # DL = 3 > 2
            _make_item(4, "garden", "bridge"),    # completely different
        ]
        labels = _classify_listening(items)
        for q_num in range(1, 5):
            assert labels[q_num] == "needs_review", f"q_num={q_num} got {labels[q_num]!r}"


class TestListeningDistractorClassification:
    def test_wrong_answer_as_whole_word_in_transcript_marked_as_distractor_trap(self) -> None:
        items = [
            _make_item(
                1,
                "Monday",
                "Friday",
                transcript_excerpt="The club used to meet on Monday, however they moved it to Friday.",
            ),
            _make_item(
                2,
                "station",
                "harbour",
                transcript_excerpt="Wait outside the old Station before heading toward the harbour.",
            ),
            _make_item(
                3,
                "red",
                "blue",
                transcript_excerpt="We ordered red folders originally, actually the blue ones arrived.",
            ),
        ]
        labels = _classify_listening(items)
        for q_num in range(1, 4):
            assert labels[q_num] == "distractor_trap", f"q_num={q_num} got {labels[q_num]!r}"

    def test_substring_inside_longer_word_not_marked_as_distractor_trap(self) -> None:
        items = [
            _make_item(
                1,
                "art",
                "music",
                transcript_excerpt="The department hosts weekly recitals of classical music.",
            ),
            _make_item(
                2,
                "car",
                "ferry",
                transcript_excerpt="Passengers must carry boarding passes onto the ferry.",
            ),
        ]
        labels = _classify_listening(items)
        assert labels[1] == "needs_review"
        assert labels[2] == "needs_review"

    def test_short_wrong_answer_under_three_characters_not_marked_as_distractor_trap(self) -> None:
        items = [
            _make_item(
                1,
                "in",
                "on",
                transcript_excerpt="Please sign in before placing badges on the tray.",
            ),
            _make_item(
                2,
                "10",
                "25",
                transcript_excerpt="Groups of 10 used to enter early, now up to 25 can enter.",
            ),
        ]
        labels = _classify_listening(items)
        assert labels[1] == "needs_review"
        assert labels[2] == "needs_review"


class TestListeningCorrectAndFallbackClassification:
    def test_correct_answers_distinguish_guessed_lucky_from_clean_correct(self) -> None:
        items = [
            _make_item(1, "castle", "castle", is_correct=True, is_guessed=True),
            _make_item(2, "harbour", "harbour", is_correct=True, is_guessed=False),
        ]
        labels = _classify_listening(items)
        assert labels[1] == "guessed_lucky"
        assert labels[2] == ""

    def test_unmatched_wrong_answer_falls_back_to_needs_review(self) -> None:
        items = [
            _make_item(
                1,
                "mountain",
                "glacier",
                transcript_excerpt="Meltwater from a retreating glacier supplied mineral nutrients.",
            ),
            _make_item(
                2,
                "biology",
                "ecology",
                transcript_excerpt="",
            ),
        ]
        labels = _classify_listening(items)
        assert labels[1] == "needs_review"
        assert labels[2] == "needs_review"

    def test_full_listening_fixture_matches_expected_error_categories(self) -> None:
        fixture = json.loads(
            (FIXTURES_DIR / "listening_error_cases.json").read_text(encoding="utf-8")
        )
        raw_items = [
            {k: v for k, v in item.items() if k != "expected_auto_error_type"}
            for item in fixture["items"]
        ]
        labels = _classify_listening(raw_items)
        for item in fixture["items"]:
            q_num = item["q_num"]
            expected = item["expected_auto_error_type"]
            assert labels[q_num] == expected, (
                f"Fixture q_num={q_num} ({item['user_answer']!r} vs {item['correct_answer']!r}): "
                f"expected {expected!r}, got {labels[q_num]!r}"
            )
