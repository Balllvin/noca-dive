"""NDJSON IPC envelope and strict pixel-coordinate contract helpers."""

from __future__ import annotations

from dataclasses import dataclass, field
import json
import time
from typing import Any

PROTOCOL_VERSION = 1
MAX_LINE_BYTES = 16 * 1024 * 1024  # 16 MiB for base64 PNG/JPEG frames & inspect crops.
COORDINATE_SCALE_PIXELS = "pixels"

VALID_MODES = frozenset({"guide", "act"})
VALID_ACTION_SPEEDS = frozenset({"deliberate", "balanced", "fast"})
VALID_VOICE_MODES = frozenset({"ptt", "vad"})
VALID_CONFIRM_DECISIONS = frozenset({"approve", "reject", "reject_and_stop"})
ACTUATING_KINDS = frozenset({
    "move",
    "click",
    "left_click",
    "right_click",
    "double_click",
    "triple_click",
    "middle_click",
    "mouse_down",
    "mouse_up",
    "drag",
    "scroll",
    "type",
    "key",
    "hotkey",
})


class ProtocolError(ValueError):
    """Raised when an incoming IPC frame violates the v1 envelope contract."""


class CoordinateContractError(ValueError):
    """Raised when coordinates violate coordinate_scale='pixels' or frame bounds."""


def now_ms() -> int:
    return int(time.time() * 1000)


def encode_event(
    event_type: str,
    payload: dict[str, Any],
    *,
    seq: int,
    session_id: str = "",
    ts_ms: int | None = None,
) -> bytes:
    if not isinstance(payload, dict):
        raise ProtocolError(f"payload for {event_type} must be a dict")
    envelope = {
        "v": PROTOCOL_VERSION,
        "type": event_type,
        "seq": seq,
        "session_id": session_id,
        "ts_ms": now_ms() if ts_ms is None else ts_ms,
        "payload": payload,
    }
    raw = (json.dumps(envelope, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
    if len(raw) > MAX_LINE_BYTES:
        raise ProtocolError(f"encoded event {event_type} exceeds {MAX_LINE_BYTES} bytes")
    return raw


def decode_event(line: bytes) -> dict[str, Any]:
    if len(line) > MAX_LINE_BYTES:
        raise ProtocolError(f"line exceeds {MAX_LINE_BYTES} bytes")
    try:
        obj = json.loads(line.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ProtocolError(f"invalid UTF-8 JSON: {exc}") from exc
    if not isinstance(obj, dict):
        raise ProtocolError("envelope must be a JSON object")
    if obj.get("v") != PROTOCOL_VERSION:
        raise ProtocolError(f"unsupported protocol version: {obj.get('v')!r}")
    event_type = obj.get("type")
    if not isinstance(event_type, str) or not event_type:
        raise ProtocolError("missing or invalid event type")
    payload = obj.get("payload")
    if not isinstance(payload, dict):
        raise ProtocolError("envelope payload must be a JSON object")
    return obj


@dataclass(frozen=True)
class DisplayInfo:
    display_id: int
    display_origin_x_pt: float
    display_origin_y_pt: float
    display_width_pt: float
    display_height_pt: float
    backing_scale: float

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "DisplayInfo":
        width_pt = float(data.get("display_width_pt", 0.0))
        height_pt = float(data.get("display_height_pt", 0.0))
        backing = float(data.get("backing_scale", 1.0))
        if width_pt <= 0 or height_pt <= 0:
            raise CoordinateContractError("display_width_pt and display_height_pt must be > 0")
        if backing <= 0:
            raise CoordinateContractError("backing_scale must be > 0")
        return cls(
            display_id=int(data.get("display_id", 0)),
            display_origin_x_pt=float(data.get("display_origin_x_pt", 0.0)),
            display_origin_y_pt=float(data.get("display_origin_y_pt", 0.0)),
            display_width_pt=width_pt,
            display_height_pt=height_pt,
            backing_scale=backing,
        )

    def to_dict(self) -> dict[str, Any]:
        return {
            "display_id": self.display_id,
            "display_origin_x_pt": self.display_origin_x_pt,
            "display_origin_y_pt": self.display_origin_y_pt,
            "display_width_pt": self.display_width_pt,
            "display_height_pt": self.display_height_pt,
            "backing_scale": self.backing_scale,
        }


@dataclass(frozen=True)
class FrameMeta:
    frame_id: str
    display: DisplayInfo
    capture_width_px: int
    capture_height_px: int
    mime_type: str
    change_score: float = 0.0
    monotonic_ms: int = 0
    coordinate_scale: str = COORDINATE_SCALE_PIXELS
    data_base64: str = field(default="", repr=False)

    @classmethod
    def from_payload(cls, payload: dict[str, Any]) -> "FrameMeta":
        scale = payload.get("coordinate_scale")
        if scale != COORDINATE_SCALE_PIXELS:
            raise CoordinateContractError(
                f"frame.capture requires coordinate_scale='pixels', got {scale!r}"
            )
        w = int(payload.get("capture_width_px", 0))
        h = int(payload.get("capture_height_px", 0))
        if w <= 0 or h <= 0:
            raise CoordinateContractError("capture_width_px and capture_height_px must be > 0")
        frame_id = str(payload.get("frame_id", ""))
        if not frame_id:
            raise CoordinateContractError("frame_id is required")
        data_b64 = payload.get("data_base64", "")
        if not isinstance(data_b64, str):
            raise ProtocolError("data_base64 must be a string")
        return cls(
            frame_id=frame_id,
            display=DisplayInfo.from_dict(payload),
            capture_width_px=w,
            capture_height_px=h,
            mime_type=str(payload.get("mime_type", "image/jpeg")),
            change_score=float(payload.get("change_score", 0.0)),
            monotonic_ms=int(payload.get("monotonic_ms", 0)),
            coordinate_scale=COORDINATE_SCALE_PIXELS,
            data_base64=data_b64,
        )

    def coord_header(self) -> dict[str, Any]:
        return {
            "coordinate_scale": COORDINATE_SCALE_PIXELS,
            "source_frame_id": self.frame_id,
            "capture_width_px": self.capture_width_px,
            "capture_height_px": self.capture_height_px,
            **self.display.to_dict(),
        }

    def validate_pixel_point(self, x: float | int, y: float | int, *, label: str = "point") -> tuple[int, int]:
        if isinstance(x, bool) or isinstance(y, bool):
            raise CoordinateContractError(f"{label} coordinates must be numeric, not bool")
        fx, fy = float(x), float(y)
        if not (fx == fx and fy == fy):  # NaN check
            raise CoordinateContractError(f"{label} coordinates contain NaN")
        if fx < 0 or fy < 0 or fx >= self.capture_width_px or fy >= self.capture_height_px:
            raise CoordinateContractError(
                f"{label} ({fx}, {fy}) out of bounds for {self.capture_width_px}x{self.capture_height_px} pixels"
            )
        return int(round(fx)), int(round(fy))

    def validate_pixel_rect(
        self, x: float | int, y: float | int, width: float | int, height: float | int
    ) -> tuple[int, int, int, int]:
        ix, iy = self.validate_pixel_point(x, y, label="rect origin")
        iw, ih = int(round(float(width))), int(round(float(height)))
        if iw <= 0 or ih <= 0:
            raise CoordinateContractError(f"rect size ({iw}x{ih}) must be > 0")
        if ix + iw > self.capture_width_px or iy + ih > self.capture_height_px:
            raise CoordinateContractError(
                f"rect ({ix}, {iy}, {iw}, {ih}) exceeds {self.capture_width_px}x{self.capture_height_px} pixels"
            )
        return ix, iy, iw, ih

    def to_display_pt(self, x_px: float, y_px: float) -> tuple[float, float]:
        self.validate_pixel_point(x_px, y_px)
        x_pt = self.display.display_origin_x_pt + (
            float(x_px) * self.display.display_width_pt / self.capture_width_px
        )
        y_pt = self.display.display_origin_y_pt + (
            float(y_px) * self.display.display_height_pt / self.capture_height_px
        )
        return (x_pt, y_pt)


@dataclass(frozen=True)
class CropMeta:
    inspect_id: str
    source_frame_id: str
    crop_origin_x_px: int
    crop_origin_y_px: int
    crop_source_width_px: int
    crop_source_height_px: int
    crop_image_width_px: int
    crop_image_height_px: int
    capture_width_px: int
    capture_height_px: int
    mime_type: str = "image/png"
    data_base64: str = field(default="", repr=False)

    @classmethod
    def from_payload(cls, payload: dict[str, Any]) -> "CropMeta":
        if payload.get("coordinate_scale") != COORDINATE_SCALE_PIXELS:
            raise CoordinateContractError(
                f"inspect.result requires coordinate_scale='pixels', got {payload.get('coordinate_scale')!r}"
            )
        cw = int(payload.get("crop_image_width_px", 0))
        ch = int(payload.get("crop_image_height_px", 0))
        sw = int(payload.get("crop_source_width_px", 0))
        sh = int(payload.get("crop_source_height_px", 0))
        fw = int(payload.get("capture_width_px", 0))
        fh = int(payload.get("capture_height_px", 0))
        ox = int(payload.get("crop_origin_x_px", -1))
        oy = int(payload.get("crop_origin_y_px", -1))
        if min(cw, ch, sw, sh, fw, fh) <= 0:
            raise CoordinateContractError("crop and frame dimensions must be > 0")
        if ox < 0 or oy < 0 or ox + sw > fw or oy + sh > fh:
            raise CoordinateContractError("crop origin/source size exceeds parent frame bounds")
        return cls(
            inspect_id=str(payload.get("inspect_id", "")),
            source_frame_id=str(payload.get("source_frame_id", "")),
            crop_origin_x_px=ox,
            crop_origin_y_px=oy,
            crop_source_width_px=sw,
            crop_source_height_px=sh,
            crop_image_width_px=cw,
            crop_image_height_px=ch,
            capture_width_px=fw,
            capture_height_px=fh,
            mime_type=str(payload.get("mime_type", "image/png")),
            data_base64=str(payload.get("data_base64", "")),
        )

    def map_to_frame_px(self, crop_x: float, crop_y: float) -> tuple[int, int]:
        if crop_x < 0 or crop_y < 0 or crop_x >= self.crop_image_width_px or crop_y >= self.crop_image_height_px:
            raise CoordinateContractError(
                f"crop point ({crop_x}, {crop_y}) out of bounds for {self.crop_image_width_px}x{self.crop_image_height_px}"
            )
        fx = self.crop_origin_x_px + (crop_x * self.crop_source_width_px / self.crop_image_width_px)
        fy = self.crop_origin_y_px + (crop_y * self.crop_source_height_px / self.crop_image_height_px)
        return int(round(fx)), int(round(fy))


def ensure_pixel_coordinate_scale(obj: dict[str, Any], *, context: str = "action") -> None:
    """Reject missing or non-pixel coordinate_scale (never silently assume 1000-grid)."""
    scale = obj.get("coordinate_scale")
    if scale != COORDINATE_SCALE_PIXELS:
        raise CoordinateContractError(
            f"{context} requires explicit coordinate_scale='pixels', got {scale!r}"
        )
