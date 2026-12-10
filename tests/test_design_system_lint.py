"""Static Swift UI design-system lint & foundation contract suite for IELTS Workbench.

Enforces the locked Apple-minimal redesign specification
(`docs/reference/ui-design-system.md`) across:
  - `app/Sources/App/*.swift`
  - `app/Sources/Views/**/*.swift` (excluding `app/Sources/Views/DesignSystem/**`)
  - `app/Sources/Web/KoolearnPurifier.swift` (CSS `#007AFF` & Koolearn off-palette brand hex check)

Modes
-----
- **Strict mode (DEFAULT — permanent regression gate)**:
  `uv run --with pytest python -m pytest tests/test_design_system_lint.py -v`
  Enforces 0 design-system violations across all App/View/Purifier files plus
  all foundation contracts. Workers can verify only their own slice via `-k`:
    - Role B (Shell + Dashboard): `-k "shell or dashboard"`
    - Role C (Practice + Purifier): `-k "practice or purifier"`
    - Role D (Review Objective): `-k review_objective`
    - Role E (Review Subjective): `-k review_subjective`
    - Role F (Clips): `-k clips`
    - Single file: `-k MainWindowView`
- **Report-only opt-out (non-failing diagnostic summary)**:
  `IELTS_DESIGN_LINT_STRICT=0 uv run --with pytest python -m pytest tests/test_design_system_lint.py -v -s`
- **Standalone CLI**:
  `python3 tests/test_design_system_lint.py [--strict | --no-strict] [--slice <name>]`
"""

from __future__ import annotations

import argparse
import os
import re
import sys
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable

try:
    import pytest
except ImportError:  # pragma: no cover - allows standalone `python3 tests/test_design_system_lint.py` CLI
    pytest = None  # type: ignore[assignment]

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_SOURCES = REPO_ROOT / "app" / "Sources"
APP_DIR = APP_SOURCES / "App"
VIEWS_DIR = APP_SOURCES / "Views"
DESIGN_SYSTEM_DIR = VIEWS_DIR / "DesignSystem"
FONTS_DIR = VIEWS_DIR / "Resources" / "Fonts"
PACKAGE_SWIFT = REPO_ROOT / "app" / "Package.swift"
PURIFIER_SWIFT = APP_SOURCES / "Web" / "KoolearnPurifier.swift"

# ---------------------------------------------------------------------------
# Data Types
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class LintViolation:
    path: str
    line: int
    rule: str
    message: str
    snippet: str

    def format(self) -> str:
        return f"{self.path}:{self.line} [{self.rule}] {self.message} -> {self.snippet}"


# ---------------------------------------------------------------------------
# Swift & CSS Lexers (Preserve Exact Line Numbers)
# ---------------------------------------------------------------------------


def _blank_preserving_newlines(text: str) -> str:
    return "".join("\n" if ch == "\n" else " " for ch in text)


def strip_swift_comments_and_strings(source: str) -> str:
    """Replace Swift comments and string literal interiors with spaces, preserving newlines.

    Handles:
    - `// ...` single-line comments
    - Nested `/* ... /* ... */ ... */` block comments
    - Multiline `\"\"\"...\"\"\"` and raw multiline `#\"\"\"...\"\"\"#` strings
    - Single-line `\"...\"` and raw single-line `#\"...\"#` strings
    """
    n = len(source)
    out: list[str] = []
    i = 0

    while i < n:
        ch = source[i]

        # Single-line comment
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue

        # Nested block comment
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            out.append("  ")
            i += 2
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    out.append("  ")
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
            continue

        # Raw string literal: one or more `#` followed by `"` or `"""`
        if ch == "#":
            j = i
            while j < n and source[j] == "#":
                j += 1
            hash_count = j - i
            if j < n and source[j] == '"':
                is_multiline = source[j : j + 3] == '"""'
                delim = ('"""' if is_multiline else '"') + ("#" * hash_count)
                opener_len = hash_count + (3 if is_multiline else 1)
                out.append('"' + " " * (opener_len - 1))
                i += opener_len
                while i < n:
                    if source.startswith(delim, i):
                        out.append(" " * (len(delim) - 1) + '"')
                        i += len(delim)
                        break
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
                continue

        # Standard multiline string `"""..."""`
        if source[i : i + 3] == '"""':
            out.append('"  ')
            i += 3
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append(" ")
                    out.append("\n" if source[i + 1] == "\n" else " ")
                    i += 2
                    continue
                if source[i : i + 3] == '"""':
                    out.append('  "')
                    i += 3
                    break
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue

        # Standard single-line string `"..."`
        if ch == '"':
            out.append('"')
            i += 1
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append(" ")
                    out.append("\n" if source[i + 1] == "\n" else " ")
                    i += 2
                    continue
                if source[i] == '"':
                    out.append('"')
                    i += 1
                    break
                if source[i] == "\n":
                    out.append("\n")
                    i += 1
                    break
                out.append(" ")
                i += 1
            continue

        out.append(ch)
        i += 1

    return "".join(out)


def strip_css_and_swift_comments(source: str) -> str:
    """Strip `//` and `/* ... */` comments while keeping string contents intact (for CSS checks)."""
    n = len(source)
    out: list[str] = []
    i = 0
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
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            # Avoid stripping `https://` URLs inside CSS strings
            if i == 0 or source[i - 1] != ":":
                while i < n and source[i] != "\n":
                    out.append(" ")
                    i += 1
                continue
        out.append(ch)
        i += 1
    return "".join(out)


# ---------------------------------------------------------------------------
# Expression & Numeric Literal Helpers
# ---------------------------------------------------------------------------

_NUMERIC_LITERAL_RE = re.compile(r"(?<![A-Za-z0-9_.])(-?\d+(?:\.\d+)?)(?![A-Za-z0-9_])")
_COMPARISON_RHS_RE = re.compile(r"(?:==|!=|<=|>=|<|>)\s*-?\d+(?:\.\d+)?")
_SUBSCRIPT_NUM_RE = re.compile(r"\[\s*-?\d+(?:\.\d+)?\s*\]")
_HAIRLINE_COMMENT_RE = re.compile(r"//.*(?:hairline|1px|1pt|ds-lint:ignore)", re.IGNORECASE)
_LINE_PRIMITIVE_COMMENT_RE = re.compile(
    r"//.*(?:hairline|line\s*primitive|stroke|progress|scrubber|tick|dot|divider|ds-lint:ignore)",
    re.IGNORECASE,
)


def _extract_balanced_parens(text: str, open_idx: int) -> tuple[str, int]:
    """Given index of `(`, return `(inner_text, close_idx)` matching balanced parens."""
    depth = 0
    i = open_idx
    n = len(text)
    while i < n:
        c = text[i]
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return text[open_idx + 1 : i], i
        i += 1
    return text[open_idx + 1 :], n - 1


def _extract_arg_expr(text: str, start_idx: int) -> str:
    """Extract a Swift argument expression starting at `start_idx` up to top-level `,` or `)` or newline end."""
    depth_paren = 0
    depth_bracket = 0
    depth_brace = 0
    i = start_idx
    n = len(text)
    while i < n:
        c = text[i]
        if c == "(":
            depth_paren += 1
        elif c == ")":
            if depth_paren == 0 and depth_bracket == 0 and depth_brace == 0:
                break
            depth_paren = max(0, depth_paren - 1)
        elif c == "[":
            depth_bracket += 1
        elif c == "]":
            depth_bracket = max(0, depth_bracket - 1)
        elif c == "{":
            depth_brace += 1
        elif c == "}":
            if depth_brace == 0 and depth_paren == 0 and depth_bracket == 0:
                break
            depth_brace = max(0, depth_brace - 1)
        elif c == "," and depth_paren == 0 and depth_bracket == 0 and depth_brace == 0:
            break
        i += 1
    return text[start_idx:i]


def _split_top_level(expr: str, sep: str) -> list[str]:
    """Split `expr` by single-character `sep` at nesting depth 0."""
    parts: list[str] = []
    depth_paren = 0
    depth_bracket = 0
    depth_brace = 0
    start = 0
    for idx, ch in enumerate(expr):
        if ch == "(":
            depth_paren += 1
        elif ch == ")":
            depth_paren = max(0, depth_paren - 1)
        elif ch == "[":
            depth_bracket += 1
        elif ch == "]":
            depth_bracket = max(0, depth_bracket - 1)
        elif ch == "{":
            depth_brace += 1
        elif ch == "}":
            depth_brace = max(0, depth_brace - 1)
        elif ch == sep and depth_paren == 0 and depth_bracket == 0 and depth_brace == 0:
            parts.append(expr[start:idx])
            start = idx + 1
    parts.append(expr[start:])
    return parts


def _strip_ternary_conditions(expr: str) -> str:
    """Keep only result branches of ternary `cond ? a : b` expressions (recursively).

    Prevents false positives from numeric literals inside conditions, e.g.:
      `.padding(.top, items.count > 1 ? 12 : 0)` -> inspects `12` and `0`, ignoring `1`.
    """
    expr = expr.strip()
    if not expr:
        return ""

    # Unwrap outer parentheses if the entire expression is parenthesized
    while expr.startswith("(") and expr.endswith(")"):
        inner, close_idx = _extract_balanced_parens(expr, 0)
        if close_idx == len(expr) - 1:
            expr = inner.strip()
        else:
            break

    # Find top-level `?` (ignoring optional chaining `?.` and nil-coalescing `??`)
    depth_p = depth_b = depth_c = 0
    q_idx = -1
    for i, ch in enumerate(expr):
        if ch == "(":
            depth_p += 1
        elif ch == ")":
            depth_p = max(0, depth_p - 1)
        elif ch == "[":
            depth_b += 1
        elif ch == "]":
            depth_b = max(0, depth_b - 1)
        elif ch == "{":
            depth_c += 1
        elif ch == "}":
            depth_c = max(0, depth_c - 1)
        elif ch == "?" and depth_p == 0 and depth_b == 0 and depth_c == 0:
            nxt = expr[i + 1] if i + 1 < len(expr) else ""
            prv = expr[i - 1] if i > 0 else ""
            if nxt in {".", "?"} or prv == "?":
                continue
            q_idx = i
            break

    if q_idx == -1:
        return expr

    # Find matching `:` for this ternary
    ternary_depth = 0
    depth_p = depth_b = depth_c = 0
    colon_idx = -1
    for i in range(q_idx + 1, len(expr)):
        ch = expr[i]
        if ch == "(":
            depth_p += 1
        elif ch == ")":
            depth_p = max(0, depth_p - 1)
        elif ch == "[":
            depth_b += 1
        elif ch == "]":
            depth_b = max(0, depth_b - 1)
        elif ch == "{":
            depth_c += 1
        elif ch == "}":
            depth_c = max(0, depth_c - 1)
        elif depth_p == 0 and depth_b == 0 and depth_c == 0:
            if ch == "?":
                nxt = expr[i + 1] if i + 1 < len(expr) else ""
                prv = expr[i - 1] if i > 0 else ""
                if nxt not in {".", "?"} and prv != "?":
                    ternary_depth += 1
            elif ch == ":":
                if ternary_depth == 0:
                    colon_idx = i
                    break
                ternary_depth -= 1

    if colon_idx == -1:
        return expr[q_idx + 1 :]

    true_branch = _strip_ternary_conditions(expr[q_idx + 1 : colon_idx])
    false_branch = _strip_ternary_conditions(expr[colon_idx + 1 :])
    return f"{true_branch} , {false_branch}"


def _extract_value_numbers(expr: str) -> list[float]:
    """Return numeric literals representing layout values in `expr`."""
    cleaned = _strip_ternary_conditions(expr)
    cleaned = _COMPARISON_RHS_RE.sub(" ", cleaned)
    cleaned = _SUBSCRIPT_NUM_RE.sub(" ", cleaned)
    values: list[float] = []
    for match in _NUMERIC_LITERAL_RE.finditer(cleaned):
        try:
            values.append(float(match.group(1)))
        except ValueError:
            continue
    return values


def _is_divisible_by_4(value: float) -> bool:
    return abs(value - round(value / 4.0) * 4.0) <= 1e-6


def _format_num(value: float) -> str:
    if abs(value - round(value)) <= 1e-6:
        return str(int(round(value)))
    return f"{value:g}"


def _line_number_at(source: str, offset: int) -> int:
    return source.count("\n", 0, offset) + 1


# ---------------------------------------------------------------------------
# Lint Rules
# ---------------------------------------------------------------------------

_FORBIDDEN_FONT_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(r"\.font\s*\(\s*\.system\s*\("),
        "System font `.font(.system(...))` is forbidden; use `DS.Font.*` (Geist)",
    ),
    (
        re.compile(r"\bFont\.system\s*\("),
        "System font `Font.system(...)` is forbidden; use `DS.Font.*` (Geist)",
    ),
    (
        re.compile(r"\bNSFont\.(?:monospacedDigitS|s)ystemFont\s*\("),
        "AppKit `NSFont.systemFont`/`monospacedDigitSystemFont` is forbidden; use `DS.Font.*` NSFont tokens",
    ),
    (
        re.compile(r"\.italic\s*\("),
        "`.italic()` is forbidden; Geist typography spec forbids italics",
    ),
    (
        re.compile(r"\.monospaced\s*\("),
        "`.monospaced()` is forbidden; use Geist tabular tokens (`DS.Font.*Tabular`) or `.monospacedDigit()`",
    ),
    (
        re.compile(r"\.fontDesign\s*\("),
        "`.fontDesign(...)` is forbidden; use `DS.Font.*` (Geist) only",
    ),
    (
        re.compile(r"(?<![A-Za-z0-9_.])Font\.custom\s*\("),
        "`Font.custom(...)` is forbidden outside DesignSystem; use `DS.Font.*` tokens",
    ),
    (
        re.compile(
            r"\.font\s*\(\s*\.(?:caption2?|headline|subheadline|footnote|title[23]?|callout|largeTitle|body)\b"
        ),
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
    (
        re.compile(r"\bNSColor\.system[A-Za-z]+\b"),
        "`NSColor.system*` is forbidden; use `DS.Color.*` NSColor tokens",
    ),
    (
        re.compile(
            r"(?:(?<![A-Za-z0-9_])|\b(?:Color|NSColor))\."
            r"(?:systemGreen|systemRed|systemOrange|systemYellow|"
            r"systemIndigo|systemTeal|systemPurple|orange|yellow|green|red|purple|indigo|teal)\b(?!\s*:)"
        ),
        "Non-accent hue color literal is forbidden (90/10 monochrome + single accent discipline)",
    ),
    (
        re.compile(r"\bColor\.(?:black|white)\b"),
        "Raw `Color.black` / `Color.white` is forbidden outside DesignSystem; use `DS.Color.*` (e.g. `DS.Color.ink`, `DS.Color.canvas`, `DS.Color.mediaMat`)",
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
        "Raw `.underlineColor` / `.underlineStyle` is forbidden outside `DesignSystem/TextMarks.swift` and `Shared/Text/**`; use `DS.TextMark`",
    ),
    (
        re.compile(r"\.(?:strikethroughColor|strikethroughStyle)\b"),
        "Raw `.strikethroughColor` / `.strikethroughStyle` is forbidden outside `DesignSystem/TextMarks.swift` and `Shared/Text/**`; use `DS.TextMark`",
    ),
)

_TEXT_MARK_EXEMPT_PREFIXES: tuple[str, ...] = (
    "app/Sources/Views/DesignSystem/",
    "DesignSystem/",
    "app/Sources/Views/Shared/Text/",
    "Shared/Text/",
)


def _is_text_mark_exempt(rel_path: str) -> bool:
    normalized = rel_path.replace("\\", "/")
    return any(normalized.startswith(prefix) for prefix in _TEXT_MARK_EXEMPT_PREFIXES)

_CORNER_RADIUS_RE = re.compile(r"\bcornerRadius\s*:\s*")
_PADDING_CALL_RE = re.compile(r"\.padding\s*\(")
_SPACING_ARG_RE = re.compile(r"\b(?:horizontalSpacing|verticalSpacing|spacing)\s*:\s*")
_PURIFIER_OLD_BLUE_RE = re.compile(r"#007aff\b", re.IGNORECASE)
_PURIFIER_OFF_PALETTE_HEX_RE = re.compile(
    r"#(?:6766dd|5c5cc7|897ae3|e31837|347efa|10b3b8|ff7415|9c5314|3c00bb|4c91ff|4c88ff)\b",
    re.IGNORECASE,
)


_NEXT_SHAPE_OR_BLOCK_RE = re.compile(r"\b(?:RoundedRectangle|Rectangle|Capsule|Circle|Text|HStack|VStack|ZStack)\b|[{}]")
_FRAME_CALL_RE = re.compile(r"\.frame\s*\(")
_FRAME_WIDTH_OR_HEIGHT_RE = re.compile(
    r"\b(?:width|height|maxWidth|maxHeight)\s*:\s*(\d+(?:\.\d+)?)\b"
)


def _is_d3_line_or_dot_primitive(
    radius: float,
    match_end: int,
    line_num: int,
    raw_lines: list[str],
    code: str,
) -> bool:
    """Spec D3: lines/dots <= 4pt thick (radius <= 2pt) are exempt from the 8pt container radius floor."""
    if radius > 2.0 + 1e-6:
        return False

    raw_line = raw_lines[line_num - 1] if 1 <= line_num <= len(raw_lines) else ""
    if _LINE_PRIMITIVE_COMMENT_RE.search(raw_line):
        return True

    # Inspect modifiers chained directly onto THIS shape (stop at next shape/view/block or 4 lines ahead).
    tail = code[match_end : match_end + 320]
    tail_lines = tail.splitlines()
    bounded = "\n".join(tail_lines[:5])
    stop_match = _NEXT_SHAPE_OR_BLOCK_RE.search(bounded)
    chain = bounded[: stop_match.start()] if stop_match else bounded

    frame_match = _FRAME_CALL_RE.search(chain)
    if not frame_match:
        return False
    frame_inner, _ = _extract_balanced_parens(chain, frame_match.end() - 1)
    for dim_match in _FRAME_WIDTH_OR_HEIGHT_RE.finditer(frame_inner):
        try:
            if float(dim_match.group(1)) <= 4.0 + 1e-6:
                return True
        except ValueError:
            continue
    return False


def lint_swift_source(source: str, rel_path: str) -> list[LintViolation]:
    """Run all design-system static lint rules against a single Swift view/app file."""
    code = strip_swift_comments_and_strings(source)
    raw_lines = source.splitlines()
    violations: list[LintViolation] = []

    def add(offset: int, rule: str, message: str) -> None:
        line_no = _line_number_at(code, offset)
        snippet = raw_lines[line_no - 1].strip() if 1 <= line_no <= len(raw_lines) else ""
        violations.append(
            LintViolation(
                path=rel_path,
                line=line_no,
                rule=rule,
                message=message,
                snippet=snippet,
            )
        )

    # 1. Forbidden system fonts
    for pattern, msg in _FORBIDDEN_FONT_PATTERNS:
        for m in pattern.finditer(code):
            add(m.start(), "forbidden-font", msg)

    # 2. Forbidden SF Symbols
    for pattern, msg in _FORBIDDEN_SF_SYMBOL_PATTERNS:
        for m in pattern.finditer(code):
            add(m.start(), "forbidden-sf-symbol", msg)

    # 3. Forbidden inline shadows
    for m in _FORBIDDEN_SHADOW_RE.finditer(code):
        add(
            m.start(),
            "forbidden-shadow",
            "Inline `.shadow(...)` is forbidden outside DesignSystem; use `.floatingSurface(...)` for floating layers only",
        )

    # 4. Forbidden colors (`.tertiary`, `Color(nsColor: .system*)`, raw hues)
    seen_color_spans: set[tuple[int, int]] = set()
    for pattern, msg in _FORBIDDEN_COLOR_PATTERNS:
        for m in pattern.finditer(code):
            span = (m.start(), m.end())
            # Avoid double-reporting `.systemOrange` inside `Color(nsColor: .systemOrange)`
            if any(s <= span[0] and span[1] <= e for s, e in seen_color_spans):
                continue
            seen_color_spans.add(span)
            add(m.start(), "forbidden-color", msg)

    # 5. Forbidden cornerRadius < 8 (excluding 0, DS.Radius.*, and D3 <=4pt line/dot primitives)
    for m in _CORNER_RADIUS_RE.finditer(code):
        expr = _extract_arg_expr(code, m.end())
        line_no = _line_number_at(code, m.start())
        for val in _extract_value_numbers(expr):
            if 0.0 < val < 8.0 - 1e-6:
                if _is_d3_line_or_dot_primitive(val, m.end(), line_no, raw_lines, code):
                    continue
                add(
                    m.start(),
                    "forbidden-corner-radius",
                    f"`cornerRadius: {_format_num(val)}` is below the 8pt minimum; use `DS.Radius.r8/r12/r16/r24`",
                )

    # 6a. Off-grid `.padding(...)` numeric literals
    for m in _PADDING_CALL_RE.finditer(code):
        open_idx = m.end() - 1
        inner, _ = _extract_balanced_parens(code, open_idx)
        stripped_inner = inner.strip()
        if not stripped_inner:
            continue

        top_args = _split_top_level(stripped_inner, ",")
        # `.padding(.horizontal, <value>)` -> inspect only the value arg;
        # `.padding(EdgeInsets(...))` or `.padding(12)` -> inspect the single arg.
        value_args = top_args[1:] if len(top_args) >= 2 else top_args
        line_no = _line_number_at(code, m.start())
        raw_line = raw_lines[line_no - 1] if 1 <= line_no <= len(raw_lines) else ""

        for arg in value_args:
            for val in _extract_value_numbers(arg):
                if _is_divisible_by_4(val):
                    continue
                if abs(val - 1.0) <= 1e-6 and _HAIRLINE_COMMENT_RE.search(raw_line):
                    continue
                add(
                    m.start(),
                    "off-grid-spacing",
                    f"`.padding(...)` literal `{_format_num(val)}` is not divisible by 4; use `DS.Space.*`",
                )

    # 6b. Off-grid `spacing:` / `horizontalSpacing:` / `verticalSpacing:` numeric literals
    for m in _SPACING_ARG_RE.finditer(code):
        expr = _extract_arg_expr(code, m.end())
        line_no = _line_number_at(code, m.start())
        raw_line = raw_lines[line_no - 1] if 1 <= line_no <= len(raw_lines) else ""
        for val in _extract_value_numbers(expr):
            if _is_divisible_by_4(val):
                continue
            if abs(val - 1.0) <= 1e-6 and _HAIRLINE_COMMENT_RE.search(raw_line):
                continue
            add(
                m.start(),
                "off-grid-spacing",
                f"`spacing:` literal `{_format_num(val)}` is not divisible by 4; use `DS.Space.*`",
            )

    # 7. Forbidden raw text marks (`.underline(`, `.strikethrough(`, `.underlineColor/Style`, `.strikethroughColor/Style`)
    if not _is_text_mark_exempt(rel_path):
        for pattern, msg in _FORBIDDEN_TEXT_MARK_PATTERNS:
            for m in pattern.finditer(code):
                add(m.start(), "forbidden-text-mark", msg)

    violations.sort(key=lambda v: (v.line, v.rule, v.message))
    return violations


def lint_koolearn_purifier(source: str, rel_path: str) -> list[LintViolation]:
    """Check that `KoolearnPurifier.swift` CSS contains no hardcoded `#007AFF` or Koolearn off-palette brand hexes."""
    uncommented = strip_css_and_swift_comments(source)
    raw_lines = source.splitlines()
    violations: list[LintViolation] = []
    for m in _PURIFIER_OLD_BLUE_RE.finditer(uncommented):
        line_no = _line_number_at(uncommented, m.start())
        snippet = raw_lines[line_no - 1].strip() if 1 <= line_no <= len(raw_lines) else ""
        violations.append(
            LintViolation(
                path=rel_path,
                line=line_no,
                rule="purifier-hardcoded-blue",
                message="Hardcoded `#007AFF` in KoolearnPurifier CSS; replace with `var(--accent)` (`#0071E3`)",
                snippet=snippet,
            )
        )
    for m in _PURIFIER_OFF_PALETTE_HEX_RE.finditer(uncommented):
        line_no = _line_number_at(uncommented, m.start())
        snippet = raw_lines[line_no - 1].strip() if 1 <= line_no <= len(raw_lines) else ""
        violations.append(
            LintViolation(
                path=rel_path,
                line=line_no,
                rule="purifier-off-palette-color",
                message=(
                    f"Off-palette brand hex `{m.group(0)}` in KoolearnPurifier CSS; "
                    "map to Apple-minimal CSS variables (`--ink`, `--ink-2`, `--surface`, `--hairline`, `--accent`)"
                ),
                snippet=snippet,
            )
        )
    violations.sort(key=lambda v: (v.line, v.rule, v.message))
    return violations


# ---------------------------------------------------------------------------
# Target Discovery & Role-Slice Classification
# ---------------------------------------------------------------------------


def classify_slice(path: Path) -> str:
    rel = path.relative_to(APP_SOURCES)
    parts = rel.parts
    if parts[0] == "App":
        return "shell"
    if parts[0] == "Web" and path.name == "KoolearnPurifier.swift":
        return "purifier"
    if parts[0] == "Views":
        subdir = parts[1] if len(parts) > 1 else ""
        if subdir == "Dashboard":
            return "dashboard"
        if subdir == "Practice":
            return "practice"
        if subdir == "Shared":
            return "shared"
        if subdir == "Clips":
            return "clips"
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
    """Collect all Swift files subject to UI design-system lint (excluding DesignSystem/)."""
    targets: list[Path] = []
    if APP_DIR.is_dir():
        targets.extend(sorted(APP_DIR.glob("*.swift")))
    if VIEWS_DIR.is_dir():
        for swift_file in sorted(VIEWS_DIR.rglob("*.swift")):
            try:
                swift_file.relative_to(DESIGN_SYSTEM_DIR)
                continue  # Excluded: DesignSystem owns the primitives and tokens
            except ValueError:
                targets.append(swift_file)
    if PURIFIER_SWIFT.is_file():
        targets.append(PURIFIER_SWIFT)
    return [(classify_slice(p), p) for p in targets]


def lint_target_file(path: Path) -> list[LintViolation]:
    rel_path = str(path.relative_to(REPO_ROOT))
    source = path.read_text(encoding="utf-8")
    if path == PURIFIER_SWIFT:
        return lint_koolearn_purifier(source, rel_path)
    return lint_swift_source(source, rel_path)


def is_strict_mode() -> bool:
    """Strict enforcement is ON by default; set `IELTS_DESIGN_LINT_STRICT=0` to opt out."""
    raw = os.environ.get("IELTS_DESIGN_LINT_STRICT", "").strip().lower()
    if raw in {"0", "false", "no", "off"}:
        return False
    return True


# ---------------------------------------------------------------------------
# 1. Lint Engine Self-Tests (Always Enforced)
# ---------------------------------------------------------------------------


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
                        Text("Title")
                            .font(DS.Font.title)
                            .foregroundStyle(DS.Color.ink)
                        HStack(spacing: DS.Space.s3) {
                            Reicon(.clock2, color: DS.Color.inkSecondary, frameSize: 24, glyphSize: 18, strokeWidth: 1.5)
                            Reicon(.arrowLeft5)
                            DSIconButton(.more, label: "更多", tooltip: "更多") {}
                            DSPrimaryButton("抓取", icon: .play3, compact: true) {}
                            Text("Body")
                                .font(DS.Font.body)
                                .foregroundStyle(DS.Color.inkSecondary)
                        }
                        .padding(.horizontal, DS.Space.s4)
                        .padding(.vertical, DS.Space.s2)
                        .padding(.horizontal, -12)
                        .padding(.top, items.count > 1 ? 12 : 0)
                        .padding(.bottom, 1) // hairline alignment
                        .padding(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                        .background(
                            RoundedRectangle(
                                cornerRadius: DS.Radius.concentric(outer: DS.Radius.r12, inset: DS.Space.s1),
                                style: .continuous
                            )
                            .fill(DS.Color.fillSelected)
                        )
                        .floatingSurface(cornerRadius: DS.Radius.r12)
                        // D3 exemptions: 1pt hairline, 2pt progress bar, 4pt scrubber track, 2x8 tick
                        DS.Color.hairline.frame(height: 1)
                        RoundedRectangle(cornerRadius: 1)
                            .fill(DS.Color.accent)
                            .frame(maxWidth: .infinity, maxHeight: 2)
                        RoundedRectangle(cornerRadius: 1)
                            .fill(DS.Color.accent)
                            .frame(width: 24, height: 2)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(DS.Color.hairline)
                            .frame(height: 4)
                        RoundedRectangle(cornerRadius: 1)
                            .fill(DS.Color.ink)
                            .frame(width: 2, height: 8)
                        RoundedRectangle(cornerRadius: 8)
                            .fill(DS.Color.canvas)
                        Button("删除", role: .destructive) {}
                    }
                    .padding(0)
                    .padding(DS.Space.s12)
                }
            }
            """
            violations = lint_swift_source(compliant, "SampleCompliantView.swift")
            assert violations == [], "\n".join(v.format() for v in violations)

        def test_catches_system_fonts(self) -> None:
            code = """
            let a = Text("x").font(.system(size: 13, weight: .regular))
            let b = Font.system(size: 18, weight: .semibold)
            let c = NSFont.systemFont(ofSize: 14)
            let d = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            """
            violations = lint_swift_source(code, "Fonts.swift")
            assert [v.rule for v in violations] == ["forbidden-font"] * 4

        def test_catches_sf_symbols_and_ignores_comments(self) -> None:
            code = """
            // Image(systemName: "clock")
            let a = Image(systemName: "bookmark")
            let b = Label("删除", systemImage: "trash")
            let c = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
            """
            violations = lint_swift_source(code, "Icons.swift")
            assert [v.rule for v in violations] == ["forbidden-sf-symbol"] * 3

        def test_catches_shadows(self) -> None:
            code = """
            RoundedRectangle(cornerRadius: 12)
                .shadow(color: .black.opacity(0.1), radius: 8, y: 4)
            """
            violations = lint_swift_source(code, "Shadow.swift")
            assert [v.rule for v in violations] == ["forbidden-shadow"]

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
            # Line `f` has `green:` parameter label, NOT `.green` member literal, so must NOT be flagged.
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
            violations = lint_swift_source(code, "Radii.swift")
            assert [(v.line, v.rule) for v in violations] == [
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
            violations = lint_swift_source(code, "Grid.swift")
            assert [(v.line, v.rule) for v in violations] == [
                (2, "off-grid-spacing"),  # spacing: 10
                (3, "off-grid-spacing"),  # spacing: 6
                (5, "off-grid-spacing"),  # .padding(.horizontal, 14)
                (6, "off-grid-spacing"),  # .padding(.vertical, 3.5)
                (7, "off-grid-spacing"),  # .padding(10)
                (8, "off-grid-spacing"),  # flag ? 6 : 12 -> 6
                (12, "off-grid-spacing"),  # verticalSpacing: 6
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
                    --ink: #181818;
                    --ink-2: #6A6A6A;
                    --canvas: #FFFFFF;
                    --surface: #F5F5F7;
                    --hairline: #E8E8ED;
                    --chart-muted: #D2D2D7;
                    --accent: #0071E3;
                }
                html.ielts-wb-pure .bad { color: #6766dd; background: #9C5314; border-color: #e31837; }
                html.ielts-wb-pure .bad2 { background: #ff7415; }
                """#
            }
            '''
            violations = lint_koolearn_purifier(css_swift, "KoolearnPurifier.swift")
            assert [(v.line, v.rule) for v in violations] == [
                (15, "purifier-off-palette-color"),
                (15, "purifier-off-palette-color"),
                (15, "purifier-off-palette-color"),
                (16, "purifier-off-palette-color"),
            ]

        def test_catches_phase_d_typography_modifiers_and_raw_styles(self) -> None:
            bad = """
            let a = Text("x").italic()
            let b = Text("x").monospaced()
            let c = Text("x").fontDesign(.rounded)
            let d = Font.custom("Geist-Regular", size: 14)
            let e = Text("x").font(.caption)
            let f = Text("x").font(.caption2)
            let g = Text("x").font(.headline)
            let h = Text("x").font(.subheadline)
            let i = Text("x").font(.footnote)
            let j = Text("x").font(.title2)
            let k = Text("x").font(.title3)
            let l = Text("x").font(.callout)
            let m = Text("x").font(.largeTitle)
            let n = Text("x").font(.title)
            let o = Text("x").font(.body)
            """
            violations = lint_swift_source(bad, "app/Sources/Views/Review/TypographyBad.swift")
            assert [(v.line, v.rule) for v in violations] == [
                (line, "forbidden-font") for line in range(2, 17)
            ]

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
            violations = lint_swift_source(bad, "app/Sources/Views/Review/ColorsBad.swift")
            assert [(v.line, v.rule) for v in violations] == [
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
            violations = lint_swift_source(bad, "app/Sources/Views/Clips/MarksBad.swift")
            assert [(v.line, v.rule) for v in violations] == [
                (2, "forbidden-text-mark"),
                (3, "forbidden-text-mark"),
                (5, "forbidden-text-mark"),
                (6, "forbidden-text-mark"),
                (7, "forbidden-text-mark"),
                (8, "forbidden-text-mark"),
            ]

            # Exempt paths: DesignSystem/TextMarks.swift and Shared/Text/**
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


# ---------------------------------------------------------------------------
# 2. DesignSystem Foundation Contract Test (Always Enforced Once Present)
# ---------------------------------------------------------------------------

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
    # Colors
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
    # Typography
    "focal",
    "title",
    "reading",
    "readingStrong",
    "body",
    "bodyStrong",
    # Spacing
    "s1",
    "s2",
    "s3",
    "s4",
    "s6",
    "s9",
    "s12",
    "s16",
    # Radii
    "r8",
    "r12",
    "r16",
    "r24",
    "r40",
)

if pytest is not None:

    class TestDesignSystemFoundation:
        def test_design_system_foundation_contracts(self) -> None:
            """Validate `app/Sources/Views/DesignSystem/` and bundled Geist fonts once present."""
            if not DESIGN_SYSTEM_DIR.is_dir():
                if is_strict_mode():
                    pytest.fail(f"DesignSystem foundation directory missing: {DESIGN_SYSTEM_DIR}")
                pytest.skip(
                    "DesignSystem foundation not yet landed by Role A (set IELTS_DESIGN_LINT_STRICT=1 to require it)"
                )

            # 1. Required Swift foundation files + DesktopMenu engine
            missing_files = [
                name for name in EXPECTED_FOUNDATION_FILES if not (DESIGN_SYSTEM_DIR / name).is_file()
            ]
            if missing_files and not is_strict_mode():
                pytest.skip(
                    f"DesignSystem foundation still in progress (missing {missing_files}; "
                    "set IELTS_DESIGN_LINT_STRICT=1 to enforce)"
                )
            assert not missing_files, f"Missing DesignSystem foundation files: {missing_files}"

            desktop_menu_files = sorted(DESIGN_SYSTEM_DIR.rglob("*DesktopMenu*.swift"))
            if not desktop_menu_files and not is_strict_mode():
                pytest.skip(
                    "DesktopMenu engine not yet landed by Role A (set IELTS_DESIGN_LINT_STRICT=1 to enforce)"
                )
            assert len(desktop_menu_files) >= 2, (
                f"Expected DesktopMenu Swift sources under {DESIGN_SYSTEM_DIR}, found {desktop_menu_files}"
            )
            assert any(p.name == "DesktopMenuSafeAim.swift" for p in desktop_menu_files), (
                "Missing DesktopMenuSafeAim.swift in DesignSystem"
            )

            # 2. Geist font resources present and valid TrueType/OpenType binaries
            assert FONTS_DIR.is_dir(), f"Missing bundled Geist fonts directory: {FONTS_DIR}"
            valid_magics = (b"\x00\x01\x00\x00", b"OTTO", b"true")
            for font_name in EXPECTED_GEIST_FONTS:
                font_path = FONTS_DIR / font_name
                assert font_path.is_file(), f"Missing Geist font file: {font_path}"
                header = font_path.read_bytes()[:4]
                assert header in valid_magics, f"Invalid TTF/OTF header for {font_name}: {header!r}"

            # 3. Package.swift bundles Resources/Fonts
            package_text = PACKAGE_SWIFT.read_text(encoding="utf-8")
            assert "Resources/Fonts" in package_text, (
                "app/Package.swift must bundle `Resources/Fonts` in IELTSViews target"
            )

            # 4. Theme.swift defines all required DS tokens
            theme_code = strip_swift_comments_and_strings(
                (DESIGN_SYSTEM_DIR / "Theme.swift").read_text(encoding="utf-8")
            )
            missing_tokens = [
                tok for tok in REQUIRED_THEME_TOKENS if not re.search(rf"\b{re.escape(tok)}\b", theme_code)
            ]
            assert not missing_tokens, f"Theme.swift is missing required DS tokens: {missing_tokens}"

            # 5. DesktopMenu supports IELTS_MENU_DEBUG visual verification overlay
            desktop_menu_combined = "\n".join(p.read_text(encoding="utf-8") for p in desktop_menu_files)
            assert "IELTS_MENU_DEBUG" in desktop_menu_combined, (
                "DesktopMenu must honor `IELTS_MENU_DEBUG=1` to render the Safe Aim Triangle debug overlay"
            )

            # 6. DesignSystem itself must never reference SF Symbols or forbidden system hues
            forbidden_ds_hue_re = re.compile(
                r"\b(?:NSColor|Color)\s*(?:\(\s*nsColor\s*:\s*|\.)"
                r"system(?:Green|Red|Orange|Yellow|Indigo|Teal|Purple)\b"
            )
            for swift_file in sorted(DESIGN_SYSTEM_DIR.rglob("*.swift")):
                rel = str(swift_file.relative_to(REPO_ROOT))
                code = strip_swift_comments_and_strings(swift_file.read_text(encoding="utf-8"))
                for pat, desc in _FORBIDDEN_SF_SYMBOL_PATTERNS:
                    assert not pat.search(code), f"{rel} must not contain SF Symbols ({desc})"
                assert not forbidden_ds_hue_re.search(code), (
                    f"{rel} must not use forbidden multi-hue system colors"
                )

    # ---------------------------------------------------------------------------
    # 3. Per-File View & Purifier Design Lint Tests (Strict via IELTS_DESIGN_LINT_STRICT=1)
    # ---------------------------------------------------------------------------

    _LINT_TARGETS: list[tuple[str, Path]] = collect_lint_targets()
    _LINT_PARAMS = [
        pytest.param(slice_name, path, id=f"{slice_name}__{path.stem}")
        for slice_name, path in _LINT_TARGETS
    ]

    class TestViewsDesignLint:
        @pytest.mark.parametrize(("slice_name", "target_path"), _LINT_PARAMS)
        def test_views_design_lint_zero_violations(self, slice_name: str, target_path: Path) -> None:
            """Enforce zero design-system violations per file when `IELTS_DESIGN_LINT_STRICT=1`."""
            violations = lint_target_file(target_path)
            rel = str(target_path.relative_to(REPO_ROOT))

            if not violations:
                return

            counts = Counter(v.rule for v in violations)
            summary = ", ".join(f"{rule}={count}" for rule, count in sorted(counts.items()))

            if is_strict_mode():
                preview = "\n".join(v.format() for v in violations[:40])
                extra = f"\n... (+{len(violations) - 40} more)" if len(violations) > 40 else ""
                pytest.fail(
                    f"[{slice_name}] {rel} has {len(violations)} design-system violation(s) ({summary}):\n"
                    f"{preview}{extra}"
                )
            else:
                print(f"[report:{slice_name}] {rel}: {len(violations)} violation(s) ({summary})")

        def test_views_design_lint_summary_report(self) -> None:
            """Emit a consolidated per-slice / per-file violation table (never fails in report mode)."""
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
                rule_counts = Counter(v.rule for v in violations)
                by_rule.update(rule_counts)
                rel = str(target_path.relative_to(REPO_ROOT))
                rule_str = ", ".join(f"{r}={c}" for r, c in sorted(rule_counts.items()))
                per_file_lines.append(f"  {slice_name:18s} {len(violations):4d}  {rel} ({rule_str})")

            print(
                f"\n=== Design System Lint Summary (strict={is_strict_mode()}, total={total}) ==="
            )
            if total == 0:
                print("  0 violations across all scanned files.")
            else:
                print("  By slice:", ", ".join(f"{k}={v}" for k, v in sorted(by_slice.items())))
                print("  By rule: ", ", ".join(f"{k}={v}" for k, v in sorted(by_rule.items())))
                for line in per_file_lines:
                    print(line)

            if is_strict_mode() and total > 0:
                pytest.fail(f"Design system lint found {total} total violation(s) across the codebase.")


# ---------------------------------------------------------------------------
# Standalone CLI Entrypoint
# ---------------------------------------------------------------------------


def _main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="IELTS Workbench Swift UI design-system linter")
    parser.add_argument(
        "--strict",
        dest="strict",
        action="store_true",
        default=True,
        help="Exit non-zero if any violation is found (default)",
    )
    parser.add_argument(
        "--no-strict",
        dest="strict",
        action="store_false",
        help="Report violations without failing exit code",
    )
    parser.add_argument(
        "--slice",
        dest="slices",
        action="append",
        default=[],
        help="Restrict check to one or more slices (shell, dashboard, practice, shared, purifier, review_objective, review_subjective, clips)",
    )
    parser.add_argument(
        "--verbose",
        "-v",
        action="store_true",
        help="Print every individual violation line",
    )
    args = parser.parse_args(list(argv) if argv is not None else None)

    wanted_slices = {s.strip() for s in args.slices if s.strip()}
    total = 0
    for slice_name, path in collect_lint_targets():
        if wanted_slices and slice_name not in wanted_slices:
            continue
        violations = lint_target_file(path)
        rel = str(path.relative_to(REPO_ROOT))
        if not violations:
            if args.verbose:
                print(f"[ok:{slice_name}] {rel}")
            continue
        total += len(violations)
        counts = Counter(v.rule for v in violations)
        summary = ", ".join(f"{r}={c}" for r, c in sorted(counts.items()))
        print(f"[{slice_name}] {rel}: {len(violations)} ({summary})")
        if args.verbose:
            for v in violations:
                print(f"    {v.format()}")

    print(f"Total violations: {total}")
    return 1 if (args.strict and total > 0) else 0


if __name__ == "__main__":
    sys.exit(_main())
