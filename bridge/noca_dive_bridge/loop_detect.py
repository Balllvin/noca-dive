"""Genuine repetition-loop detection for Natural Thinking generation.

Runaway outputs are stopped only by repetition-loop detection, never by
arbitrary token-count clamps.
"""

from __future__ import annotations

from dataclasses import dataclass
import re

_WS_RE = re.compile(r"\s+")


@dataclass(frozen=True)
class LoopDetection:
    detected: bool
    kind: str = ""
    sample: str = ""


def detect_repetition_loop(
    text: str,
    *,
    min_chars: int = 160,
    min_repeats: int = 4,
    max_period: int = 240,
) -> LoopDetection:
    """Detect degenerate exact or near-exact suffix cycles in streamed text."""
    if len(text) < min_chars:
        return LoopDetection(False)

    tail = text[-4096:]
    # 1. Exact character-span cycle at the tail (catches repeated JSON/tokens/thinking lines).
    max_p = min(max_period, len(tail) // min_repeats)
    for period in range(12, max_p + 1):
        chunk = tail[-period:]
        if not chunk.strip():
            continue
        if tail.endswith(chunk * min_repeats):
            return LoopDetection(True, kind="suffix_cycle", sample=chunk.strip()[:120])

    # 2. Repeated normalized lines (catches whitespace-jitter loops).
    lines = [_WS_RE.sub(" ", ln).strip() for ln in tail.splitlines() if ln.strip()]
    if len(lines) >= min_repeats:
        last = lines[-1]
        if len(last) >= 16:
            count = 0
            for ln in reversed(lines):
                if ln == last:
                    count += 1
                else:
                    break
            if count >= min_repeats:
                return LoopDetection(True, kind="repeated_line", sample=last[:120])

    # 3. Repeated 2-line block.
    if len(lines) >= min_repeats * 2:
        pair = (lines[-2], lines[-1])
        if len(pair[0]) + len(pair[1]) >= 24:
            pairs = 1
            idx = len(lines) - 4
            while idx >= 0 and (lines[idx], lines[idx + 1]) == pair:
                pairs += 1
                idx -= 2
            if pairs >= min_repeats:
                return LoopDetection(True, kind="repeated_pair", sample=f"{pair[0]} / {pair[1]}"[:120])

    return LoopDetection(False)


def detect_tool_call_loop(signatures: list[str], *, min_repeats: int = 3) -> LoopDetection:
    """Detect identical consecutive model tool calls."""
    if len(signatures) < min_repeats:
        return LoopDetection(False)
    last = signatures[-1]
    if last and all(sig == last for sig in signatures[-min_repeats:]):
        return LoopDetection(True, kind="repeated_tool_call", sample=last[:120])
    return LoopDetection(False)
