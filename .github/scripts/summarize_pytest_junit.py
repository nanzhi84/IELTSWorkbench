#!/usr/bin/env python3
"""Summarize pytest JUnit XML results into GitHub Actions step summary and ::error annotations."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import os
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

DEFAULT_MAX_ANNOTATIONS = 10
DEFAULT_MAX_TRACEBACK_CHARS = 2000
DEFAULT_MAX_ANNOTATION_MSG_CHARS = 500
DEFAULT_MAX_SUMMARY_BYTES = 256 * 1024  # 256 KiB, well below GitHub's 1 MiB cap
DEFAULT_MAX_SUMMARY_FAILURES = 50


@dataclass(frozen=True)
class FailureDetail:
    test_id: str
    kind: str  # "FAIL" or "ERROR"
    duration_s: float
    message: str
    traceback: str


@dataclass(frozen=True)
class JUnitSummary:
    total: int
    passed: int
    failed: int
    errored: int
    skipped: int
    duration_s: float
    failures: tuple[FailureDetail, ...]


def _parse_float(raw: str | None) -> float:
    if not raw:
        return 0.0
    try:
        val = float(raw)
    except ValueError:
        return 0.0
    return val if val >= 0.0 else 0.0


def _parse_int(raw: str | None) -> int:
    if not raw:
        return 0
    try:
        val = int(raw)
    except ValueError:
        return 0
    return val if val >= 0 else 0


def _escape_workflow_data(text: str) -> str:
    """Escape message text for GitHub Actions workflow commands."""
    return (
        text.replace("%", "%25")
        .replace("\r", "%0D")
        .replace("\n", "%0A")
    )


def _escape_workflow_property(text: str) -> str:
    """Escape property values (e.g. title=...) for GitHub Actions workflow commands."""
    return (
        _escape_workflow_data(text)
        .replace(":", "%3A")
        .replace(",", "%2C")
    )


def _truncate_text(text: str, max_chars: int) -> str:
    if max_chars <= 0 or len(text) <= max_chars:
        return text
    suffix = "\n... (truncated)"
    if max_chars <= len(suffix):
        return text[:max_chars]
    return text[: max_chars - len(suffix)].rstrip() + suffix


def _format_test_id(classname: str, name: str) -> str:
    classname = classname.strip()
    name = name.strip()
    if classname and name:
        return f"{classname}::{name}"
    return name or classname or "<unnamed test>"


def _markdown_code_fence(text: str) -> str:
    longest = 0
    for match in re.finditer(r"`+", text):
        longest = max(longest, len(match.group(0)))
    return "`" * max(3, longest + 1)


def _strip_xml_namespace(tag: str) -> str:
    if "}" in tag:
        return tag.rsplit("}", 1)[1]
    return tag


def parse_junit_xml(xml_path: Path) -> JUnitSummary:
    raw_text = xml_path.read_text(encoding="utf-8", errors="replace")
    if not raw_text.strip():
        raise ValueError("JUnit XML file is empty")

    root = ET.fromstring(raw_text)
    root_tag = _strip_xml_namespace(root.tag)
    if root_tag == "testsuite":
        suites = [root]
    elif root_tag == "testsuites":
        suites = [
            elem for elem in root
            if _strip_xml_namespace(elem.tag) == "testsuite"
        ]
    else:
        raise ValueError(f"Unexpected JUnit XML root element <{root_tag}>")

    total = 0
    passed = 0
    failed = 0
    errored = 0
    skipped = 0
    suite_duration_sum = 0.0
    case_duration_sum = 0.0
    has_suite_time = False
    failures: list[FailureDetail] = []

    for suite in suites:
        if suite.attrib.get("time") is not None:
            has_suite_time = True
            suite_duration_sum += _parse_float(suite.attrib.get("time"))

        testcases = [
            elem for elem in suite.iter()
            if _strip_xml_namespace(elem.tag) == "testcase"
        ]
        if not testcases:
            suite_tests = _parse_int(suite.attrib.get("tests"))
            suite_failures = _parse_int(suite.attrib.get("failures"))
            suite_errors = _parse_int(suite.attrib.get("errors"))
            suite_skipped = _parse_int(suite.attrib.get("skipped"))
            total += suite_tests
            failed += suite_failures
            errored += suite_errors
            skipped += suite_skipped
            passed += max(0, suite_tests - suite_failures - suite_errors - suite_skipped)
            continue

        for case in testcases:
            total += 1
            duration_s = _parse_float(case.attrib.get("time"))
            case_duration_sum += duration_s
            test_id = _format_test_id(
                case.attrib.get("classname", ""),
                case.attrib.get("name", ""),
            )

            case_errors = [
                child for child in case
                if _strip_xml_namespace(child.tag) == "error"
            ]
            case_failures = [
                child for child in case
                if _strip_xml_namespace(child.tag) == "failure"
            ]
            case_skipped = [
                child for child in case
                if _strip_xml_namespace(child.tag) == "skipped"
            ]

            for err_elem in case_errors:
                failures.append(
                    FailureDetail(
                        test_id=test_id,
                        kind="ERROR",
                        duration_s=duration_s,
                        message=(err_elem.attrib.get("message") or "").strip(),
                        traceback=(err_elem.text or "").strip(),
                    )
                )
            for fail_elem in case_failures:
                failures.append(
                    FailureDetail(
                        test_id=test_id,
                        kind="FAIL",
                        duration_s=duration_s,
                        message=(fail_elem.attrib.get("message") or "").strip(),
                        traceback=(fail_elem.text or "").strip(),
                    )
                )

            if case_errors:
                errored += 1
            elif case_failures:
                failed += 1
            elif case_skipped:
                skipped += 1
            else:
                passed += 1

    duration_s = suite_duration_sum if has_suite_time else case_duration_sum
    return JUnitSummary(
        total=total,
        passed=passed,
        failed=failed,
        errored=errored,
        skipped=skipped,
        duration_s=duration_s,
        failures=tuple(failures),
    )


def render_markdown_summary(
    title: str,
    summary: JUnitSummary,
    *,
    max_traceback_chars: int = DEFAULT_MAX_TRACEBACK_CHARS,
    max_summary_failures: int = DEFAULT_MAX_SUMMARY_FAILURES,
    max_summary_bytes: int = DEFAULT_MAX_SUMMARY_BYTES,
) -> str:
    status_label = "FAILED" if (summary.failed or summary.errored) else "PASSED"
    lines: list[str] = [
        f"## {title} — {status_label}",
        "",
        "| Total | Passed | Failed | Errors | Skipped | Duration |",
        "| ---: | ---: | ---: | ---: | ---: | ---: |",
        (
            f"| {summary.total} | {summary.passed} | {summary.failed} | "
            f"{summary.errored} | {summary.skipped} | {summary.duration_s:.2f}s |"
        ),
        "",
    ]

    if summary.failures:
        lines.append("### Failing Tests")
        lines.append("")
        shown = summary.failures[:max_summary_failures]
        for detail in shown:
            header = f"- **{detail.kind}** `{detail.test_id}` ({detail.duration_s:.2f}s)"
            if detail.message:
                one_line_msg = " ".join(detail.message.splitlines()).strip()
                header += f": {_truncate_text(one_line_msg, 200)}"
            lines.append(header)

            body = detail.traceback or detail.message
            if body:
                clipped = _truncate_text(body, max_traceback_chars)
                fence = _markdown_code_fence(clipped)
                lines.append("")
                lines.append("  <details><summary>Traceback</summary>")
                lines.append("")
                lines.append(f"  {fence}text")
                for tb_line in clipped.splitlines():
                    lines.append(f"  {tb_line}")
                lines.append(f"  {fence}")
                lines.append("")
                lines.append("  </details>")
                lines.append("")

        omitted = len(summary.failures) - len(shown)
        if omitted > 0:
            lines.append(
                f"> ... and {omitted} more failure(s) omitted from this summary."
            )
            lines.append("")

    rendered = "\n".join(lines).rstrip() + "\n"
    encoded = rendered.encode("utf-8")
    if len(encoded) > max_summary_bytes:
        notice = "\n\n> Summary truncated to stay within GitHub Step Summary size limits.\n"
        budget = max(0, max_summary_bytes - len(notice.encode("utf-8")))
        truncated = encoded[:budget].decode("utf-8", errors="ignore").rstrip()
        rendered = truncated + notice
    return rendered


def render_warning_summary(title: str, reason: str) -> str:
    return (
        f"## {title}\n\n"
        f"> Warning: Unable to parse pytest JUnit XML report ({reason}).\n"
    )


def format_error_annotations(
    summary: JUnitSummary,
    *,
    max_annotations: int = DEFAULT_MAX_ANNOTATIONS,
    max_message_chars: int = DEFAULT_MAX_ANNOTATION_MSG_CHARS,
) -> list[str]:
    annotations: list[str] = []
    for detail in summary.failures[: max(0, max_annotations)]:
        title_prop = _escape_workflow_property(f"{detail.kind}: {detail.test_id}")
        raw_msg = detail.message or detail.traceback or f"{detail.test_id} failed"
        clipped_msg = _truncate_text(raw_msg, max_message_chars)
        body = f"{detail.test_id} ({detail.duration_s:.2f}s): {clipped_msg}"
        escaped_body = _escape_workflow_data(body)
        annotations.append(f"::error title={title_prop}::{escaped_body}")
    return annotations


def _append_summary(summary_file: str | None, markdown: str) -> None:
    if not summary_file:
        return
    try:
        path = Path(summary_file)
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as fh:
            fh.write(markdown)
    except OSError as exc:
        print(f"Warning: failed to write GitHub step summary to {summary_file}: {exc}", file=sys.stderr)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Publish pytest JUnit XML results to GITHUB_STEP_SUMMARY and ::error annotations."
    )
    parser.add_argument(
        "--xml",
        required=True,
        help="Path to the JUnit XML report generated by pytest --junitxml.",
    )
    parser.add_argument(
        "--title",
        default="Pytest Results",
        help="Heading title for the Markdown step summary.",
    )
    parser.add_argument(
        "--summary-file",
        default=None,
        help="Override path for GITHUB_STEP_SUMMARY (defaults to $GITHUB_STEP_SUMMARY).",
    )
    parser.add_argument(
        "--max-annotations",
        type=int,
        default=DEFAULT_MAX_ANNOTATIONS,
        help="Maximum number of ::error workflow annotations to emit.",
    )
    args = parser.parse_args(argv)

    summary_file = args.summary_file if args.summary_file is not None else os.environ.get("GITHUB_STEP_SUMMARY")
    xml_path = Path(args.xml)

    if not xml_path.is_file():
        reason = f"file not found: {xml_path}"
        _append_summary(summary_file, render_warning_summary(args.title, reason))
        print(f"Warning: {reason}", file=sys.stderr)
        return 0

    try:
        summary = parse_junit_xml(xml_path)
    except (ET.ParseError, ValueError, OSError) as exc:
        reason = str(exc)
        _append_summary(summary_file, render_warning_summary(args.title, reason))
        print(f"Warning: failed to parse JUnit XML {xml_path}: {reason}", file=sys.stderr)
        return 0

    markdown = render_markdown_summary(args.title, summary)
    _append_summary(summary_file, markdown)

    for line in format_error_annotations(summary, max_annotations=args.max_annotations):
        print(line)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
