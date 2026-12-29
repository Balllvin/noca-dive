"""Dual-route deterministic fast command router (<5 ms, zero VLM calls)."""

from __future__ import annotations

from dataclasses import dataclass
import re
from typing import Any


@dataclass(frozen=True)
class FastCommand:
    name: str
    control_action: str | None = None
    control_value: Any = None
    computer_command: dict[str, Any] | None = None
    clear_annotations: bool = False
    message: str = ""


_PUNCT_TRIM = re.compile(r"^[.,!?;:\s\"'`]+|[.,!?;:\s\"'`]+$")
_WS = re.compile(r"\s+")
_SCROLL_RE = re.compile(
    r"^(?:please\s+)?scroll\s+(?P<dir>up|down|left|right)"
    r"(?:\s+(?:by\s+)?(?P<amt>\d+|a\s+bit|a\s+little|a\s+lot|page|all\s+the\s+way))?$"
)
_SPEED_SET_RE = re.compile(
    r"^(?:please\s+)?(?:set\s+)?(?:action\s+)?speed(?:\s+to)?\s+"
    r"(?P<speed>deliberate|slow|balanced|normal|default|fast|quick)$"
)
_MODE_SET_RE = re.compile(
    r"^(?:please\s+)?(?:switch\s+to\s+|enter\s+|enable\s+)?(?P<mode>guide|act)(?:\s+mode)?$"
)


def _normalize(text: str) -> str:
    cleaned = _PUNCT_TRIM.sub("", text.strip().lower())
    return _WS.sub(" ", cleaned)


def _scroll_amount(token: str | None) -> int:
    if not token:
        return 360
    t = _WS.sub(" ", token)
    if t.isdigit():
        return max(40, min(2400, int(t) * 120 if int(t) <= 20 else int(t)))
    if t in {"a bit", "a little"}:
        return 180
    if t in {"a lot", "page"}:
        return 720
    if t == "all the way":
        return 2400
    return 360


def match_fast_command(text: str) -> FastCommand | None:
    """Match unambiguous instant commands handled locally with zero VLM calls.

    App-launch phrases ("open <app>") intentionally return None so they flow
    through the model + safety gate rather than executing shell `open` directly.
    """
    norm = _normalize(text)
    if not norm:
        return None

    # Stop / abort (highest priority).
    if norm in {"stop", "abort", "cancel", "halt", "stop now", "stop everything", "emergency stop"}:
        return FastCommand(name="stop", control_action="stop", clear_annotations=True, message="Stopped.")

    if norm in {"pause", "hold on", "wait a second", "freeze"}:
        return FastCommand(name="pause", control_action="pause", message="Paused.")

    if norm in {"resume", "continue", "unpause", "keep going", "go ahead"}:
        return FastCommand(name="resume", control_action="resume", message="Resumed.")

    if norm in {"mute", "mute mic", "mute microphone", "stop listening", "silence mic"}:
        return FastCommand(name="mute", control_action="mute", message="Microphone muted.")

    if norm in {"unmute", "unmute mic", "unmute microphone", "start listening", "listen"}:
        return FastCommand(name="unmute", control_action="unmute", message="Microphone unmuted.")

    if norm in {
        "clear",
        "clear annotations",
        "clear drawings",
        "clear ink",
        "clear overlay",
        "clear screen",
        "erase annotations",
        "hide annotations",
    }:
        return FastCommand(
            name="clear_annotations",
            clear_annotations=True,
            message="Annotations cleared.",
        )

    if norm in {"slow down", "slower"}:
        return FastCommand(
            name="set_action_speed",
            control_action="set_action_speed",
            control_value="deliberate",
            message="Action speed set to deliberate.",
        )
    if norm in {"speed up", "faster"}:
        return FastCommand(
            name="set_action_speed",
            control_action="set_action_speed",
            control_value="fast",
            message="Action speed set to fast.",
        )

    if m := _SPEED_SET_RE.match(norm):
        raw = m.group("speed")
        mapped = {
            "deliberate": "deliberate",
            "slow": "deliberate",
            "balanced": "balanced",
            "normal": "balanced",
            "default": "balanced",
            "fast": "fast",
            "quick": "fast",
        }[raw]
        return FastCommand(
            name="set_action_speed",
            control_action="set_action_speed",
            control_value=mapped,
            message=f"Action speed set to {mapped}.",
        )

    if m := _MODE_SET_RE.match(norm):
        mode = m.group("mode")
        return FastCommand(
            name="set_mode",
            control_action="set_mode",
            control_value=mode,
            message=f"Switched to {mode} mode.",
        )

    if m := _SCROLL_RE.match(norm):
        direction = m.group("dir")
        amount = _scroll_amount(m.group("amt"))
        dx, dy = {
            "up": (0, amount),
            "down": (0, -amount),
            "left": (amount, 0),
            "right": (-amount, 0),
        }[direction]
        return FastCommand(
            name=f"scroll_{direction}",
            computer_command={
                "cmd_id": f"fast_scroll_{direction}",
                "kind": "scroll",
                "direction": direction,
                "amount": amount,
                "delta_x": dx,
                "delta_y": dy,
            },
            message=f"Scrolled {direction}.",
        )

    return None
