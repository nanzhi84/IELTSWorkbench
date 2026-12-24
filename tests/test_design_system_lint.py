from __future__ import annotations

import argparse
import functools
import os
import re
import sys
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable

try:
    import pytest
except ImportError:
    pytest = None

from conftest import APP_SOURCES, PURIFIER_SWIFT, REPO_ROOT, VIEWS_DIR, line_number_at

APP_DIR = APP_SOURCES / "App"
DESIGN_SYSTEM_DIR = VIEWS_DIR / "DesignSystem"
FONTS_DIR = VIEWS_DIR / "Resources" / "Fonts"
PACKAGE_SWIFT = REPO_ROOT / "app" / "Package.swift"


@dataclass(frozen=True)
class LintViolation:
    path: str
    line: int
    rule: str
    message: str
    snippet: str

    def format(self) -> str:
        return f"{self.path}:{self.line} [{self.rule}] {self.message} -> {self.snippet}"


def strip_swift_comments_and_strings(source: str) -> str:
    n, out, i = len(source), [], 0

    def emit(text: str, step: int) -> int:
        out.append(text)
        return i + step

    while i < n:
        ch = source[i]
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            while i < n and source[i] != "\n":
                i = emit(" ", 1)
        elif ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            i = emit("  ", 2)
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    i = emit("  ", 2)
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    i = emit("  ", 2)
                else:
                    i = emit("\n" if source[i] == "\n" else " ", 1)
        elif ch == "#":
            j = i
            while j < n and source[j] == "#":
                j += 1
            hc = j - i
            if j < n and source[j] == '"':
                is_ml = source[j : j + 3] == '"""'
                delim = ('"""' if is_ml else '"') + ("#" * hc)
                opener_len = hc + (3 if is_ml else 1)
                i = emit('"' + " " * (opener_len - 1), opener_len)
                while i < n:
                    if source.startswith(delim, i):
                        i = emit(" " * (len(delim) - 1) + '"', len(delim))
                        break
                    i = emit("\n" if source[i] == "\n" else " ", 1)
            else:
                i = emit(ch, 1)
        elif source[i : i + 3] == '"""':
            i = emit('"  ', 3)
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    i = emit(" " + ("\n" if source[i + 1] == "\n" else " "), 2)
                elif source[i : i + 3] == '"""':
                    i = emit('  "', 3)
                    break
                else:
                    i = emit("\n" if source[i] == "\n" else " ", 1)
        elif ch == '"':
            i = emit('"', 1)
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    i = emit(" " + ("\n" if source[i + 1] == "\n" else " "), 2)
                elif source[i] == '"':
                    i = emit('"', 1)
                    break
                elif source[i] == "\n":
                    i = emit("\n", 1)
                    break
                else:
                    i = emit(" ", 1)
        else:
            i = emit(ch, 1)
    return "".join(out)


def strip_css_and_swift_comments(source: str) -> str:
    n, out, i = len(source), [], 0
    while i < n:
        ch = source[i]
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            out.append("  ")
            i += 2
            while i < n:
                if source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    out.append("  ")
                    i += 2
                    break
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
        elif ch == "/" and i + 1 < n and source[i + 1] == "/" and (i == 0 or source[i - 1] != ":"):
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
        else:
            out.append(ch)
            i += 1
    return "".join(out)


_NUMERIC_LITERAL_RE = re.compile(r"(?<![A-Za-z0-9_.])(-?\d+(?:\.\d+)?)(?![A-Za-z0-9_])")
_COMPARISON_RHS_RE = re.compile(r"(?:==|!=|<=|>=|<|>)\s*-?\d+(?:\.\d+)?")
_SUBSCRIPT_NUM_RE = re.compile(r"\[\s*-?\d+(?:\.\d+)?\s*\]")
_HAIRLINE_COMMENT_RE = re.compile(r"//.*(?:hairline|1px|1pt|ds-lint:ignore)", re.IGNORECASE)
_LINE_PRIMITIVE_COMMENT_RE = re.compile(
    r"//.*(?:hairline|line\s*primitive|stroke|progress|scrubber|tick|dot|divider|ds-lint:ignore)", re.IGNORECASE
)
_OPEN_DELIMS = {"(": 0, "[": 1, "{": 2}
_CLOSE_DELIMS = {")": 0, "]": 1, "}": 2}


def _extract_balanced_parens(text: str, open_idx: int) -> tuple[str, int]:
    depth = 0
    for i in range(open_idx, len(text)):
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                return text[open_idx + 1 : i], i
    return text[open_idx + 1 :], len(text) - 1


def _extract_arg_expr(text: str, start_idx: int) -> str:
    depths = [0, 0, 0]
    for i in range(start_idx, len(text)):
        c = text[i]
        if c in _OPEN_DELIMS:
            depths[_OPEN_DELIMS[c]] += 1
        elif c in _CLOSE_DELIMS:
            k = _CLOSE_DELIMS[c]
            if k != 1 and depths == [0, 0, 0]:
                return text[start_idx:i]
            depths[k] = max(0, depths[k] - 1)
        elif c == "," and depths == [0, 0, 0]:
            return text[start_idx:i]
    return text[start_idx:]


def _split_top_level(expr: str, sep: str) -> list[str]:
    parts, depths, start = [], [0, 0, 0], 0
    for i, ch in enumerate(expr):
        if ch in _OPEN_DELIMS:
            depths[_OPEN_DELIMS[ch]] += 1
        elif ch in _CLOSE_DELIMS:
            depths[_CLOSE_DELIMS[ch]] = max(0, depths[_CLOSE_DELIMS[ch]] - 1)
        elif ch == sep and depths == [0, 0, 0]:
            parts.append(expr[start:i])
            start = i + 1
    parts.append(expr[start:])
    return parts


def _is_ternary_q(expr: str, i: int) -> bool:
    nxt = expr[i + 1] if i + 1 < len(expr) else ""
    prv = expr[i - 1] if i > 0 else ""
    return nxt not in {".", "?"} and prv != "?"


def _strip_ternary_conditions(expr: str) -> str:
    expr = expr.strip()
    if not expr:
        return ""
    while expr.startswith("(") and expr.endswith(")"):
        inner, close_idx = _extract_balanced_parens(expr, 0)
        if close_idx == len(expr) - 1:
            expr = inner.strip()
        else:
            break

    depths, q_idx = [0, 0, 0], -1
    for i, ch in enumerate(expr):
        if ch in _OPEN_DELIMS:
            depths[_OPEN_DELIMS[ch]] += 1
        elif ch in _CLOSE_DELIMS:
            depths[_CLOSE_DELIMS[ch]] = max(0, depths[_CLOSE_DELIMS[ch]] - 1)
        elif ch == "?" and depths == [0, 0, 0] and _is_ternary_q(expr, i):
            q_idx = i
            break
    if q_idx == -1:
        return expr

    ternary_depth, depths, colon_idx = 0, [0, 0, 0], -1
    for i in range(q_idx + 1, len(expr)):
        ch = expr[i]
        if ch in _OPEN_DELIMS:
            depths[_OPEN_DELIMS[ch]] += 1
        elif ch in _CLOSE_DELIMS:
            depths[_CLOSE_DELIMS[ch]] = max(0, depths[_CLOSE_DELIMS[ch]] - 1)
        elif depths == [0, 0, 0]:
            if ch == "?" and _is_ternary_q(expr, i):
                ternary_depth += 1
            elif ch == ":":
                if ternary_depth == 0:
                    colon_idx = i
                    break
                ternary_depth -= 1
    if colon_idx == -1:
        return expr[q_idx + 1 :]
    return (
        f"{_strip_ternary_conditions(expr[q_idx + 1 : colon_idx])} , {_strip_ternary_conditions(expr[colon_idx + 1 :])}"
    )


def _extract_value_numbers(expr: str) -> list[float]:
    cleaned = _SUBSCRIPT_NUM_RE.sub(" ", _COMPARISON_RHS_RE.sub(" ", _strip_ternary_conditions(expr)))
    out: list[float] = []
    for m in _NUMERIC_LITERAL_RE.finditer(cleaned):
        try:
            out.append(float(m.group(1)))
        except ValueError:
            continue
    return out


def _is_divisible_by_4(value: float) -> bool:
    return abs(value - round(value / 4.0) * 4.0) <= 1e-6


def _format_num(value: float) -> str:
    return str(int(round(value))) if abs(value - round(value)) <= 1e-6 else f"{value:g}"


_FORBIDDEN_FONT_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(r"\.font\s*\(\s*\.system\s*\("),
        "System font `.font(.system(...))` is forbidden; use `DS.Font.*` (Geist)",
    ),
    (re.compile(r"\bFont\.system\s*\("), "System font `Font.system(...)` is forbidden; use `DS.Font.*` (Geist)"),
    (
        re.compile(r"\bNSFont\.(?:monospacedDigitS|s)ystemFont\s*\("),
        "AppKit `NSFont.systemFont`/`monospacedDigitSystemFont` is forbidden; use `DS.Font.*` NSFont tokens",
    ),
    (re.compile(r"\.italic\s*\("), "`.italic()` is forbidden; Geist typography spec forbids italics"),
    (
        re.compile(r"\.monospaced\s*\("),
        "`.monospaced()` is forbidden; use Geist tabular tokens (`DS.Font.*Tabular`) or `.monospacedDigit()`",
    ),
    (re.compile(r"\.fontDesign\s*\("), "`.fontDesign(...)` is forbidden; use `DS.Font.*` (Geist) only"),
    (
        re.compile(r"(?<![A-Za-z0-9_.])Font\.custom\s*\("),
        "`Font.custom(...)` is forbidden outside DesignSystem; use `DS.Font.*` tokens",
    ),
    (
        re.compile(r"\.font\s*\(\s*\.(?:caption2?|headline|subheadline|footnote|title[23]?|callout|largeTitle|body)\b"),
        "Raw SwiftUI semantic font `.font(.caption|.headline|...)` is forbidden; use `DS.Font.*` (Geist)",
    ),
)
_FORBIDDEN_SF_SYMBOL_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(r"\bImage\s*\(\s*systemName\s*:"),
        "SF Symbol `Image(systemName:)` is forbidden; use `Reicon` stroke icon",
    ),
    (
        re.compile(r"\bLabel\s*\([^)\n]*\bsystemImage\s*:"),
        "SF Symbol `Label(..., systemImage:)` is forbidden; use `Reicon` stroke icon",
    ),
    (
        re.compile(r"\bNSImage\s*\(\s*systemSymbolName\s*:"),
        "SF Symbol `NSImage(systemSymbolName:)` is forbidden; use `Reicon`",
    ),
)
_FORBIDDEN_SHADOW_RE = re.compile(r"\.shadow\s*\(")
_FORBIDDEN_COLOR_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(r"(?<![A-Za-z0-9_])\.tertiary\b(?!\s*:)"),
        "`.tertiary` third-tier grey is forbidden; use `DS.Color.ink` or `DS.Color.inkSecondary`",
    ),
    (
        re.compile(r"\bColor\s*\(\s*nsColor\s*:\s*\.system[A-Za-z]*"),
        "`Color(nsColor: .system...)` is forbidden; use `DS.Color.*` tokens",
    ),
    (re.compile(r"\bNSColor\.system[A-Za-z]+\b"), "`NSColor.system*` is forbidden; use `DS.Color.*` NSColor tokens"),
    (
        re.compile(
            r"(?:(?<![A-Za-z0-9_])|\b(?:Color|NSColor))\.(?:systemGreen|systemRed|systemOrange|systemYellow|systemIndigo|systemTeal|systemPurple|orange|yellow|green|red|purple|indigo|teal)\b(?!\s*:)"
        ),
        "Non-accent hue color literal is forbidden (90/10 monochrome + single accent discipline)",
    ),
    (
        re.compile(r"\bColor\.(?:black|white)\b"),
        "Raw `Color.black` / `Color.white` is forbidden outside DesignSystem; use `DS.Color.*`",
    ),
    (
        re.compile(r"\bColor\s*\(\s*(?:red|white)\s*:"),
        "Raw `Color(red:...)` / `Color(white:...)` is forbidden outside DesignSystem; use `DS.Color.*` tokens",
    ),
    (
        re.compile(r"\bNSColor\.(?:black|white)\b"),
        "Raw `NSColor.black` / `NSColor.white` is forbidden outside DesignSystem; use `DS.Color.ns*` tokens",
    ),
)
_FORBIDDEN_TEXT_MARK_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(r"\.underline\s*\("),
        "Raw `.underline(...)` is forbidden outside `DesignSystem/TextMarks.swift` and `Shared/Text/**`; use `DS.TextMark`",
    ),
    (
        re.compile(r"\.strikethrough\s*\("),
        "Raw `.strikethrough(...)` is forbidden outside `DesignSystem/TextMarks.swift` and `Shared/Text/**`; use `DS.TextMark`",
    ),
    (
        re.compile(r"\.(?:underlineColor|underlineStyle)\b"),
        (
            "Raw `.underlineColor` / `.underlineStyle` is forbidden outside "
            "`DesignSystem/TextMarks.swift` and `Shared/Text/**`; use `DS.TextMark`"
        ),
    ),
    (
        re.compile(r"\.(?:strikethroughColor|strikethroughStyle)\b"),
        (
            "Raw `.strikethroughColor` / `.strikethroughStyle` is forbidden outside "
            "`DesignSystem/TextMarks.swift` and `Shared/Text/**`; use `DS.TextMark`"
        ),
    ),
)
_TEXT_MARK_EXEMPT_PREFIXES: tuple[str, ...] = (
    "app/Sources/Views/DesignSystem/",
    "DesignSystem/",
    "app/Sources/Views/Shared/Text/",
    "Shared/Text/",
)
_CORNER_RADIUS_RE = re.compile(r"\bcornerRadius\s*:\s*")
_PADDING_CALL_RE = re.compile(r"\.padding\s*\(")
_SPACING_ARG_RE = re.compile(r"\b(?:horizontalSpacing|verticalSpacing|spacing)\s*:\s*")
_PURIFIER_OLD_BLUE_RE = re.compile(r"#007aff\b", re.IGNORECASE)
_PURIFIER_OFF_PALETTE_HEX_RE = re.compile(
    r"#(?:6766dd|5c5cc7|897ae3|e31837|347efa|10b3b8|ff7415|9c5314|3c00bb|4c91ff|4c88ff)\b",
    re.IGNORECASE,
)
_NEXT_SHAPE_OR_BLOCK_RE = re.compile(
    r"\b(?:RoundedRectangle|Rectangle|Capsule|Circle|Text|HStack|VStack|ZStack)\b|[{}]"
)
_FRAME_CALL_RE = re.compile(r"\.frame\s*\(")
_FRAME_WIDTH_OR_HEIGHT_RE = re.compile(r"\b(?:width|height|maxWidth|maxHeight)\s*:\s*(\d+(?:\.\d+)?)\b")


def _is_text_mark_exempt(rel_path: str) -> bool:
    norm = rel_path.replace("\\", "/")
    return any(norm.startswith(p) for p in _TEXT_MARK_EXEMPT_PREFIXES)


def _is_d3_line_or_dot_primitive(radius: float, match_end: int, line_num: int, raw_lines: list[str], code: str) -> bool:
    if radius > 2.0 + 1e-6:
        return False
    raw_line = raw_lines[line_num - 1] if 1 <= line_num <= len(raw_lines) else ""
    if _LINE_PRIMITIVE_COMMENT_RE.search(raw_line):
        return True
    bounded = "\n".join(code[match_end : match_end + 320].splitlines()[:5])
    stop = _NEXT_SHAPE_OR_BLOCK_RE.search(bounded)
    chain = bounded[: stop.start()] if stop else bounded
    fm = _FRAME_CALL_RE.search(chain)
    if not fm:
        return False
    inner, _ = _extract_balanced_parens(chain, fm.end() - 1)
    for dm in _FRAME_WIDTH_OR_HEIGHT_RE.finditer(inner):
        try:
            if float(dm.group(1)) <= 4.0 + 1e-6:
                return True
        except ValueError:
            continue
    return False


def lint_swift_source(source: str, rel_path: str) -> list[LintViolation]:
    code = strip_swift_comments_and_strings(source)
    raw_lines = source.splitlines()
    violations: list[LintViolation] = []

    def add(offset: int, rule: str, message: str) -> None:
        ln = line_number_at(code, offset)
        snippet = raw_lines[ln - 1].strip() if 1 <= ln <= len(raw_lines) else ""
        violations.append(LintViolation(path=rel_path, line=ln, rule=rule, message=message, snippet=snippet))

    for pat, msg in _FORBIDDEN_FONT_PATTERNS:
        for m in pat.finditer(code):
            add(m.start(), "forbidden-font", msg)
    for pat, msg in _FORBIDDEN_SF_SYMBOL_PATTERNS:
        for m in pat.finditer(code):
            add(m.start(), "forbidden-sf-symbol", msg)
    for m in _FORBIDDEN_SHADOW_RE.finditer(code):
        add(
            m.start(),
            "forbidden-shadow",
            "Inline `.shadow(...)` is forbidden outside DesignSystem; use `.floatingSurface(...)` for floating layers only",
        )

    seen_color_spans: set[tuple[int, int]] = set()
    for pat, msg in _FORBIDDEN_COLOR_PATTERNS:
        for m in pat.finditer(code):
            span = (m.start(), m.end())
            if any(s <= span[0] and span[1] <= e for s, e in seen_color_spans):
                continue
            seen_color_spans.add(span)
            add(m.start(), "forbidden-color", msg)

    for m in _CORNER_RADIUS_RE.finditer(code):
        ln = line_number_at(code, m.start())
        for val in _extract_value_numbers(_extract_arg_expr(code, m.end())):
            if 0.0 < val < 8.0 - 1e-6 and not _is_d3_line_or_dot_primitive(val, m.end(), ln, raw_lines, code):
                add(
                    m.start(),
                    "forbidden-corner-radius",
                    f"`cornerRadius: {_format_num(val)}` is below the 8pt minimum; use `DS.Radius.r8/r12/r16/r24`",
                )

    for m in _PADDING_CALL_RE.finditer(code):
        inner = _extract_balanced_parens(code, m.end() - 1)[0].strip()
        if not inner:
            continue
        top_args = _split_top_level(inner, ",")
        ln = line_number_at(code, m.start())
        raw_line = raw_lines[ln - 1] if 1 <= ln <= len(raw_lines) else ""
        for arg in top_args[1:] if len(top_args) >= 2 else top_args:
            for val in _extract_value_numbers(arg):
                if not _is_divisible_by_4(val) and not (
                    abs(val - 1.0) <= 1e-6 and _HAIRLINE_COMMENT_RE.search(raw_line)
                ):
                    add(
                        m.start(),
                        "off-grid-spacing",
                        f"`.padding(...)` literal `{_format_num(val)}` is not divisible by 4; use `DS.Space.*`",
                    )

    for m in _SPACING_ARG_RE.finditer(code):
        ln = line_number_at(code, m.start())
        raw_line = raw_lines[ln - 1] if 1 <= ln <= len(raw_lines) else ""
        for val in _extract_value_numbers(_extract_arg_expr(code, m.end())):
            if not _is_divisible_by_4(val) and not (abs(val - 1.0) <= 1e-6 and _HAIRLINE_COMMENT_RE.search(raw_line)):
                add(
                    m.start(),
                    "off-grid-spacing",
                    f"`spacing:` literal `{_format_num(val)}` is not divisible by 4; use `DS.Space.*`",
                )

    if not _is_text_mark_exempt(rel_path):
        for pat, msg in _FORBIDDEN_TEXT_MARK_PATTERNS:
            for m in pat.finditer(code):
                add(m.start(), "forbidden-text-mark", msg)

    violations.sort(key=lambda v: (v.line, v.rule, v.message))
    return violations


def lint_koolearn_purifier(source: str, rel_path: str) -> list[LintViolation]:
    uncommented = strip_css_and_swift_comments(source)
    raw_lines = source.splitlines()
    violations: list[LintViolation] = []
    for regex, rule, msg_fn in (
        (
            _PURIFIER_OLD_BLUE_RE,
            "purifier-hardcoded-blue",
            lambda _: "Hardcoded `#007AFF` in KoolearnPurifier CSS; replace with `var(--accent)` (`#0071E3`)",
        ),
        (
            _PURIFIER_OFF_PALETTE_HEX_RE,
            "purifier-off-palette-color",
            lambda m: (
                f"Off-palette brand hex `{m.group(0)}` in KoolearnPurifier CSS; "
                "map to Apple-minimal CSS variables (`--ink`, `--ink-2`, `--surface`, `--hairline`, `--accent`)"
            ),
        ),
    ):
        for m in regex.finditer(uncommented):
            ln = line_number_at(uncommented, m.start())
            snippet = raw_lines[ln - 1].strip() if 1 <= ln <= len(raw_lines) else ""
            violations.append(LintViolation(path=rel_path, line=ln, rule=rule, message=msg_fn(m), snippet=snippet))
    violations.sort(key=lambda v: (v.line, v.rule, v.message))
    return violations


def classify_slice(path: Path) -> str:
    parts = path.relative_to(APP_SOURCES).parts
    if parts[0] == "App":
        return "shell"
    if parts[0] == "Web" and path.name == "KoolearnPurifier.swift":
        return "purifier"
    if parts[0] == "Views":
        subdir = parts[1] if len(parts) > 1 else ""
        if subdir in {"Dashboard", "Practice", "Shared", "Clips"}:
            return subdir.lower()
        if subdir == "Review":
            if (
                "Writing" in parts
                or "Speaking" in parts
                or path.name in {"WritingReviewView.swift", "SpeakingReviewView.swift"}
            ):
                return "review_subjective"
            return "review_objective"
    return "other"


def collect_lint_targets() -> list[tuple[str, Path]]:
    targets: list[Path] = []
    if APP_DIR.is_dir():
        targets.extend(sorted(APP_DIR.glob("*.swift")))
    if VIEWS_DIR.is_dir():
        for sf in sorted(VIEWS_DIR.rglob("*.swift")):
            if DESIGN_SYSTEM_DIR not in sf.parents:
                targets.append(sf)
    if PURIFIER_SWIFT.is_file():
        targets.append(PURIFIER_SWIFT)
    return [(classify_slice(p), p) for p in targets]


@functools.lru_cache(maxsize=None)
def _lint_target_file_cached(path: Path, mtime_ns: int) -> tuple[LintViolation, ...]:
    rel_path = str(path.relative_to(REPO_ROOT))
    source = path.read_text(encoding="utf-8")
    return tuple(
        lint_koolearn_purifier(source, rel_path) if path == PURIFIER_SWIFT else lint_swift_source(source, rel_path)
    )


def lint_target_file(path: Path) -> list[LintViolation]:
    return list(_lint_target_file_cached(path, path.stat().st_mtime_ns))


def is_strict_mode() -> bool:
    return os.environ.get("IELTS_DESIGN_LINT_STRICT", "").strip().lower() not in {"0", "false", "no", "off"}


EXPECTED_GEIST_FONTS: tuple[str, ...] = (
    "Geist-Regular.ttf",
    "Geist-Medium.ttf",
    "Geist-SemiBold.ttf",
    "Geist-Bold.ttf",
    "Geist[wght].ttf",
)
EXPECTED_FOUNDATION_FILES: tuple[str, ...] = (
    "Theme.swift",
    "GeistFonts.swift",
    "Reicon.swift",
    "ReiconPaths.generated.swift",
    "IntentReveal.swift",
    "Primitives.swift",
)
REQUIRED_THEME_TOKENS: tuple[str, ...] = (
    "ink",
    "inkSecondary",
    "canvas",
    "surface",
    "fillHover",
    "fillSelected",
    "fillPressed",
    "hairline",
    "chartMuted",
    "accent",
    "accentTint",
    "accentHighlight",
    "focal",
    "title",
    "reading",
    "readingStrong",
    "body",
    "bodyStrong",
    "s1",
    "s2",
    "s3",
    "s4",
    "s6",
    "s9",
    "s12",
    "s16",
    "r8",
    "r12",
    "r16",
    "r24",
    "r40",
)

if pytest is not None:

    class TestDesignSystemLintEngine:
        def test_compliant_design_system_code_has_zero_violations(self) -> None:
            compliant = """
            import SwiftUI
            // Comments mentioning Image(systemName: "clock"), .shadow(radius: 4), .font(.system(size: 11)) are ignored!
            /* Nested /* .foregroundStyle(.tertiary) Color(nsColor: .systemRed) */ block comment */
            struct SampleCompliantView: View {
                let items = [1, 2, 3]
                let isCompact = false
                let note = "Do not flag spacing: 5 or .orange or cornerRadius: 3 inside strings"
                var body: some View {
                    VStack(alignment: .leading, spacing: DS.Space.s4) {
                        Text("Title").font(DS.Font.title).foregroundStyle(DS.Color.ink)
                        HStack(spacing: DS.Space.s3) {
                            Reicon(.clock2, color: DS.Color.inkSecondary, frameSize: 24, glyphSize: 18, strokeWidth: 1.5)
                            Reicon(.arrowLeft5)
                            DSIconButton(.more, label: "更多", tooltip: "更多") {}
                            DSPrimaryButton("抓取", icon: .play3, compact: true) {}
                            Text("Body").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                        }
                        .padding(.horizontal, DS.Space.s4).padding(.vertical, DS.Space.s2).padding(.horizontal, -12)
                        .padding(.top, items.count > 1 ? 12 : 0)
                        .padding(.bottom, 1) // hairline alignment
                        .padding(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                        .background(
                            RoundedRectangle(
                                cornerRadius: DS.Radius.concentric(outer: DS.Radius.r12, inset: DS.Space.s1),
                                style: .continuous
                            ).fill(DS.Color.fillSelected)
                        )
                        .floatingSurface(cornerRadius: DS.Radius.r12)
                        DS.Color.hairline.frame(height: 1)
                        RoundedRectangle(cornerRadius: 1).fill(DS.Color.accent).frame(maxWidth: .infinity, maxHeight: 2)
                        RoundedRectangle(cornerRadius: 1).fill(DS.Color.accent).frame(width: 24, height: 2)
                        RoundedRectangle(cornerRadius: 2).fill(DS.Color.hairline).frame(height: 4)
                        RoundedRectangle(cornerRadius: 1).fill(DS.Color.ink).frame(width: 2, height: 8)
                        RoundedRectangle(cornerRadius: 8).fill(DS.Color.canvas)
                        Button("删除", role: .destructive) {}
                    }
                    .padding(0).padding(DS.Space.s12)
                }
            }
            """
            assert lint_swift_source(compliant, "SampleCompliantView.swift") == []

        def test_catches_system_fonts(self) -> None:
            code = """
            let a = Text("x").font(.system(size: 13, weight: .regular))
            let b = Font.system(size: 18, weight: .semibold)
            let c = NSFont.systemFont(ofSize: 14)
            let d = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            """
            assert [v.rule for v in lint_swift_source(code, "Fonts.swift")] == ["forbidden-font"] * 4

        def test_catches_sf_symbols_and_ignores_comments(self) -> None:
            code = """
            // Image(systemName: "clock")
            let a = Image(systemName: "bookmark")
            let b = Label("删除", systemImage: "trash")
            let c = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
            """
            assert [v.rule for v in lint_swift_source(code, "Icons.swift")] == ["forbidden-sf-symbol"] * 3

        def test_catches_shadows(self) -> None:
            code = "RoundedRectangle(cornerRadius: 12).shadow(color: .black.opacity(0.1), radius: 8, y: 4)\n"
            assert [v.rule for v in lint_swift_source(code, "Shadow.swift")] == ["forbidden-shadow"]

        def test_catches_forbidden_colors_and_tertiary(self) -> None:
            code = """
            let a = Text("x").foregroundStyle(.tertiary)
            let b = Color(nsColor: .systemOrange)
            let c = NSColor.systemGreen.withAlphaComponent(0.2)
            let d = Text("y").foregroundStyle(.red)
            let e = Color.teal
            let f = Color(nsColor: NSColor(srgbRed: 0.1, green: 0.2, blue: 0.3, alpha: 1))
            """
            violations = lint_swift_source(code, "Colors.swift")
            assert [v.line for v in violations] == [2, 3, 4, 5, 6]
            assert all(v.rule == "forbidden-color" for v in violations)

        def test_catches_small_corner_radius_but_exempts_d3_lines(self) -> None:
            code = """
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Color.canvas)
            RoundedRectangle(cornerRadius: 4.5).fill(DS.Color.canvas)
            RoundedRectangle(cornerRadius: 2).fill(DS.Color.canvas).frame(width: 24, height: 24)
            RoundedRectangle(cornerRadius: 2).fill(DS.Color.hairline).frame(height: 4)
            RoundedRectangle(cornerRadius: 1.25).fill(DS.Color.ink).frame(width: 2.5, height: 10)
            RoundedRectangle(cornerRadius: DS.Radius.r8).fill(DS.Color.canvas)
            """
            assert [(v.line, v.rule) for v in lint_swift_source(code, "Radii.swift")] == [
                (2, "forbidden-corner-radius"),
                (3, "forbidden-corner-radius"),
                (4, "forbidden-corner-radius"),
            ]

        def test_catches_off_grid_padding_and_spacing(self) -> None:
            code = """
            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    Text("a")
                        .padding(.horizontal, 14)
                        .padding(.vertical, 3.5)
                        .padding(10)
                        .padding(.top, flag ? 6 : 12)
                        .padding(.bottom, flag ? 8 : 16)
                        .lineSpacing(6)
                }
                FlowLayout(horizontalSpacing: 8, verticalSpacing: 6) {}
            }
            """
            assert [(v.line, v.rule) for v in lint_swift_source(code, "Grid.swift")] == [
                (ln, "off-grid-spacing") for ln in (2, 3, 5, 6, 7, 8, 12)
            ]

        def test_catches_purifier_hardcoded_blue_outside_comments(self) -> None:
            css_swift = '''
            public enum KoolearnPurifier {
                // Legacy comment referencing #007AFF is ignored
                public static let focusCSS = #"""
                /* CSS comment #007AFF is ignored */
                html.ielts-wb-pure .btn { color: #007AFF; border-color: #007aff; }
                html.ielts-wb-pure .ok  { color: var(--accent); }
                """#
            }
            '''
            violations = lint_koolearn_purifier(css_swift, "KoolearnPurifier.swift")
            assert len(violations) == 2
            assert all(v.rule == "purifier-hardcoded-blue" and v.line == 6 for v in violations)

        def test_catches_purifier_off_palette_brand_hexes_outside_comments(self) -> None:
            css_swift = '''
            public enum KoolearnPurifier {
                // Comment referencing Koolearn #6766dd and #9c5314 is ignored
                public static let focusCSS = #"""
                /* CSS comment mentioning #ff7415 / #e31837 is ignored */
                html.ielts-wb-pure {
                    --ink: #181818; --ink-2: #6A6A6A; --canvas: #FFFFFF; --surface: #F5F5F7;
                    --hairline: #E8E8ED; --chart-muted: #D2D2D7; --accent: #0071E3;
                }
                html.ielts-wb-pure .bad { color: #6766dd; background: #9C5314; border-color: #e31837; }
                html.ielts-wb-pure .bad2 { background: #ff7415; }
                """#
            }
            '''
            assert [(v.line, v.rule) for v in lint_koolearn_purifier(css_swift, "KoolearnPurifier.swift")] == [
                (10, "purifier-off-palette-color"),
                (10, "purifier-off-palette-color"),
                (10, "purifier-off-palette-color"),
                (11, "purifier-off-palette-color"),
            ]

        def test_catches_phase_d_typography_modifiers_and_raw_styles(self) -> None:
            bad = "\n" + "\n".join(
                [
                    'let a = Text("x").italic()',
                    'let b = Text("x").monospaced()',
                    'let c = Text("x").fontDesign(.rounded)',
                    'let d = Font.custom("Geist-Regular", size: 14)',
                    *[
                        f'let v{i} = Text("x").font(.{s})'
                        for i, s in enumerate(
                            (
                                "caption",
                                "caption2",
                                "headline",
                                "subheadline",
                                "footnote",
                                "title2",
                                "title3",
                                "callout",
                                "largeTitle",
                                "title",
                                "body",
                            )
                        )
                    ],
                ]
            )
            assert [
                (v.line, v.rule) for v in lint_swift_source(bad, "app/Sources/Views/Review/TypographyBad.swift")
            ] == [(line, "forbidden-font") for line in range(2, 17)]
            clean = """
            // .italic() .monospaced() .fontDesign(.serif) Font.custom("X", size: 12) .font(.caption)
            let ok1 = Text("12:34").font(DS.Font.bodyTabular).monospacedDigit()
            let ok2 = Text("Heading").font(DS.Font.title)
            let ok3 = Text("Body").font(DS.Font.body)
            let ok4 = "literal .font(.headline) .italic()"
            """
            assert lint_swift_source(clean, "app/Sources/Views/Review/TypographyClean.swift") == []

        def test_catches_phase_d_raw_monochrome_and_rgb_colors(self) -> None:
            bad = """
            let a = Rectangle().fill(Color.black)
            let b = Rectangle().fill(Color.white)
            let c = Rectangle().fill(Color(red: 0.1, green: 0.2, blue: 0.3))
            let d = Rectangle().fill(Color(white: 0.95))
            let e = NSColor.black
            let f = NSColor.white
            """
            assert [(v.line, v.rule) for v in lint_swift_source(bad, "app/Sources/Views/Review/ColorsBad.swift")] == [
                (line, "forbidden-color") for line in range(2, 8)
            ]
            clean = """
            // Color.white Color.black Color(red: 0, green: 0, blue: 0) Color(white: 1)
            let ok1 = Rectangle().fill(DS.Color.mediaMat)
            let ok2 = Rectangle().fill(DS.Color.canvas)
            let ok3 = Rectangle().fill(isActive ? DS.Color.fillSelected : Color.clear)
            """
            assert lint_swift_source(clean, "app/Sources/Views/Review/ColorsClean.swift") == []

        def test_catches_phase_d_raw_text_marks_and_exempts_shared_text(self) -> None:
            bad = """
            let a = Text("x").underline(true, color: DS.Color.accent)
            let b = Text("x").strikethrough(true, color: DS.Color.inkSecondary)
            var attr = AttributedString("x")
            attr.underlineColor = DS.Color.nsAccent
            attr.strikethroughColor = DS.Color.nsInkSecondary
            attr.underlineStyle = .single
            attr.strikethroughStyle = .single
            """
            assert [(v.line, v.rule) for v in lint_swift_source(bad, "app/Sources/Views/Clips/MarksBad.swift")] == [
                (ln, "forbidden-text-mark") for ln in (2, 3, 5, 6, 7, 8)
            ]
            assert lint_swift_source(bad, "app/Sources/Views/Shared/Text/ReviewSelectableTextView.swift") == []
            assert lint_swift_source(bad, "app/Sources/Views/DesignSystem/TextMarks.swift") == []
            clean = """
            // .underline(true) .strikethrough(true) .underlineColor .strikethroughColor
            let ok1 = Text("wrong").textMark(.deleted)
            let ok2 = Text("saved").textMark(.saved)
            var attr = AttributedString("clip")
            DS.TextMark.saved.apply(to: &attr)
            DS.TextMark.clearUnderlineAttributes(in: storage, range: range)
            """
            assert lint_swift_source(clean, "app/Sources/Views/Clips/MarksClean.swift") == []

    class TestDesignSystemFoundation:
        def test_design_system_foundation_contracts(self) -> None:
            if not DESIGN_SYSTEM_DIR.is_dir():
                if is_strict_mode():
                    pytest.fail(f"DesignSystem foundation directory missing: {DESIGN_SYSTEM_DIR}")
                pytest.skip("DesignSystem foundation not yet landed")

            missing_files = [n for n in EXPECTED_FOUNDATION_FILES if not (DESIGN_SYSTEM_DIR / n).is_file()]
            if missing_files and not is_strict_mode():
                pytest.skip(f"DesignSystem foundation still in progress (missing {missing_files})")
            assert not missing_files, f"Missing DesignSystem foundation files: {missing_files}"

            desktop_menu_files = sorted(DESIGN_SYSTEM_DIR.rglob("*DesktopMenu*.swift"))
            if not desktop_menu_files and not is_strict_mode():
                pytest.skip("DesktopMenu engine not yet landed")
            assert len(desktop_menu_files) >= 2
            assert any(p.name == "DesktopMenuSafeAim.swift" for p in desktop_menu_files)

            assert FONTS_DIR.is_dir(), f"Missing bundled Geist fonts directory: {FONTS_DIR}"
            for font_name in EXPECTED_GEIST_FONTS:
                fp = FONTS_DIR / font_name
                assert fp.is_file(), f"Missing Geist font file: {fp}"
                assert fp.read_bytes()[:4] in (b"\x00\x01\x00\x00", b"OTTO", b"true")

            assert "Resources/Fonts" in PACKAGE_SWIFT.read_text(encoding="utf-8")

            theme_code = strip_swift_comments_and_strings(
                (DESIGN_SYSTEM_DIR / "Theme.swift").read_text(encoding="utf-8")
            )
            missing_tokens = [
                tok for tok in REQUIRED_THEME_TOKENS if not re.search(rf"\b{re.escape(tok)}\b", theme_code)
            ]
            assert not missing_tokens, f"Theme.swift is missing required DS tokens: {missing_tokens}"

            assert "IELTS_MENU_DEBUG" in "\n".join(p.read_text(encoding="utf-8") for p in desktop_menu_files)

            forbidden_ds_hue_re = re.compile(
                r"\b(?:NSColor|Color)\s*(?:\(\s*nsColor\s*:\s*|\.)system(?:Green|Red|Orange|Yellow|Indigo|Teal|Purple)\b"
            )
            for sf in sorted(DESIGN_SYSTEM_DIR.rglob("*.swift")):
                rel = str(sf.relative_to(REPO_ROOT))
                code = strip_swift_comments_and_strings(sf.read_text(encoding="utf-8"))
                for pat, desc in _FORBIDDEN_SF_SYMBOL_PATTERNS:
                    assert not pat.search(code), f"{rel} must not contain SF Symbols ({desc})"
                assert not forbidden_ds_hue_re.search(code), f"{rel} must not use forbidden multi-hue system colors"

        def test_design_system_additive_polish_primitives_exist(self) -> None:
            components_dir = DESIGN_SYSTEM_DIR / "Components"
            for name in (
                "DSSkeletonBar.swift",
                "DSInlineDisclosure.swift",
                "DSProgressHairline.swift",
                "DSMetricColumn.swift",
            ):
                assert (components_dir / name).is_file(), f"Missing DesignSystem component: {name}"
            prim_code = strip_swift_comments_and_strings(
                (DESIGN_SYSTEM_DIR / "Primitives.swift").read_text(encoding="utf-8")
            )
            assert "actionTitle: String? = nil" in prim_code
            assert "detail: String? = nil" in prim_code
            hairline_code = strip_swift_comments_and_strings(
                (components_dir / "DSProgressHairline.swift").read_text(encoding="utf-8")
            )
            assert "struct DSIndeterminateHairline: View" in hairline_code
            metric_code = strip_swift_comments_and_strings(
                (components_dir / "DSMetricColumn.swift").read_text(encoding="utf-8")
            )
            assert "struct DSMetricColumn: View, Equatable" in metric_code
            assert "var detail:" not in metric_code

    _LINT_TARGETS: list[tuple[str, Path]] = collect_lint_targets()
    _LINT_PARAMS = [pytest.param(s, p, id=f"{s}__{p.stem}") for s, p in _LINT_TARGETS]

    class TestViewsDesignLint:
        @pytest.mark.parametrize(("slice_name", "target_path"), _LINT_PARAMS)
        def test_views_design_lint_zero_violations(self, slice_name: str, target_path: Path) -> None:
            violations = lint_target_file(target_path)
            if not violations:
                return
            rel = str(target_path.relative_to(REPO_ROOT))
            summary = ", ".join(f"{r}={c}" for r, c in sorted(Counter(v.rule for v in violations).items()))
            if is_strict_mode():
                preview = "\n".join(v.format() for v in violations[:40])
                extra = f"\n... (+{len(violations) - 40} more)" if len(violations) > 40 else ""
                pytest.fail(
                    f"[{slice_name}] {rel} has {len(violations)} design-system violation(s) ({summary}):\n{preview}{extra}"
                )
            print(f"[report:{slice_name}] {rel}: {len(violations)} violation(s) ({summary})")

        def test_views_design_lint_summary_report(self) -> None:
            by_slice: Counter[str] = Counter()
            by_rule: Counter[str] = Counter()
            total = 0
            per_file_lines: list[str] = []
            for slice_name, target_path in _LINT_TARGETS:
                violations = lint_target_file(target_path)
                if not violations:
                    continue
                total += len(violations)
                by_slice[slice_name] += len(violations)
                rc = Counter(v.rule for v in violations)
                by_rule.update(rc)
                rule_str = ", ".join(f"{r}={c}" for r, c in sorted(rc.items()))
                per_file_lines.append(
                    f"  {slice_name:18s} {len(violations):4d}  {target_path.relative_to(REPO_ROOT)} ({rule_str})"
                )
            print(f"\n=== Design System Lint Summary (strict={is_strict_mode()}, total={total}) ===")
            if total == 0:
                print("  0 violations across all scanned files.")
            else:
                print("  By slice:", ", ".join(f"{k}={v}" for k, v in sorted(by_slice.items())))
                print("  By rule: ", ", ".join(f"{k}={v}" for k, v in sorted(by_rule.items())))
                for line in per_file_lines:
                    print(line)
            if is_strict_mode() and total > 0:
                pytest.fail(f"Design system lint found {total} total violation(s) across the codebase.")


def _main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="IELTS Workbench Swift UI design-system linter")
    parser.add_argument("--strict", dest="strict", action="store_true", default=True)
    parser.add_argument("--no-strict", dest="strict", action="store_false")
    parser.add_argument("--slice", dest="slices", action="append", default=[])
    parser.add_argument("--verbose", "-v", action="store_true")
    args = parser.parse_args(list(argv) if argv is not None else None)

    wanted = {s.strip() for s in args.slices if s.strip()}
    total = 0
    for slice_name, path in collect_lint_targets():
        if wanted and slice_name not in wanted:
            continue
        violations = lint_target_file(path)
        rel = str(path.relative_to(REPO_ROOT))
        if not violations:
            if args.verbose:
                print(f"[ok:{slice_name}] {rel}")
            continue
        total += len(violations)
        summary = ", ".join(f"{r}={c}" for r, c in sorted(Counter(v.rule for v in violations).items()))
        print(f"[{slice_name}] {rel}: {len(violations)} ({summary})")
        if args.verbose:
            for v in violations:
                print(f"    {v.format()}")
    print(f"Total violations: {total}")
    return 1 if (args.strict and total > 0) else 0


if __name__ == "__main__":
    sys.exit(_main())
