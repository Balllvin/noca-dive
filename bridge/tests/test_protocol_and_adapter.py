"""Unit tests for protocol framing, strict pixel coordinates, and NOCA adapter."""

from __future__ import annotations

import json
import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from noca_dive_bridge.noca_adapter import (
    IMAGE_PLACEHOLDER,
    SUMMARY_PREFIX,
    build_dive_tools,
    compact_history,
    computer_use_system_prompt,
    constrained_planner_schema,
    format_user_observation,
    gemma_dsl_to_json,
    parse_gemma4_output,
    repair_json_arguments,
    translate_tool_calls,
)
from noca_dive_bridge.protocol import (
    CoordinateContractError,
    CropMeta,
    FrameMeta,
    MAX_LINE_BYTES,
    ProtocolError,
    decode_event,
    encode_event,
    ensure_pixel_coordinate_scale,
)


def _sample_frame(w: int = 3456, h: int = 2234, lw: float = 1728.0, lh: float = 1117.0, b64: str = "AAAA") -> FrameMeta:
    return FrameMeta.from_payload({
        "frame_id": "frm_001",
        "display_id": 1,
        "mime_type": "image/jpeg",
        "data_base64": b64,
        "coordinate_scale": "pixels",
        "capture_width_px": w,
        "capture_height_px": h,
        "display_origin_x_pt": -100.0,
        "display_origin_y_pt": 0.0,
        "display_width_pt": lw,
        "display_height_pt": lh,
        "backing_scale": 2.0,
    })


class TestProtocol(unittest.TestCase):
    def test_envelope_roundtrip_and_rejections(self) -> None:
        raw = encode_event("status.update", {"state": "idle"}, seq=3, session_id="sess_1", ts_ms=1234)
        obj = decode_event(raw.rstrip(b"\n"))
        self.assertEqual(obj["v"], 1)
        self.assertEqual(obj["type"], "status.update")
        self.assertEqual(obj["seq"], 3)
        self.assertEqual(obj["session_id"], "sess_1")
        self.assertEqual(obj["payload"], {"state": "idle"})

        with self.assertRaises(ProtocolError):
            decode_event(b'{"v":2,"type":"x","payload":{}}')
        with self.assertRaises(ProtocolError):
            decode_event(b"{" + b"a" * (MAX_LINE_BYTES + 10) + b"}")

    def test_retina_pixel_to_display_pt_and_no_1000_fallback(self) -> None:
        frame = _sample_frame()
        self.assertEqual(frame.to_display_pt(1728, 1117), (-100.0 + 864.0, 558.5))
        with self.assertRaises(CoordinateContractError):
            FrameMeta.from_payload({"frame_id": "f", "coordinate_scale": "1000", "capture_width_px": 100, "capture_height_px": 100, "display_width_pt": 100, "display_height_pt": 100})
        with self.assertRaises(CoordinateContractError):
            ensure_pixel_coordinate_scale({"coordinate_scale": None})
        with self.assertRaises(CoordinateContractError):
            frame.validate_pixel_point(3456, 10)
        with self.assertRaises(CoordinateContractError):
            frame.validate_pixel_point(True, 10)
        with self.assertRaises(CoordinateContractError):
            frame.validate_pixel_point(float("nan"), 10)

    def test_crop_meta_mapping(self) -> None:
        crop = CropMeta.from_payload({
            "inspect_id": "ins_1",
            "source_frame_id": "frm_001",
            "coordinate_scale": "pixels",
            "crop_origin_x_px": 400,
            "crop_origin_y_px": 200,
            "crop_source_width_px": 200,
            "crop_source_height_px": 100,
            "crop_image_width_px": 400,
            "crop_image_height_px": 200,
            "capture_width_px": 1920,
            "capture_height_px": 1080,
        })
        self.assertEqual(crop.map_to_frame_px(100, 50), (450, 225))
        with self.assertRaises(CoordinateContractError):
            crop.map_to_frame_px(400, 0)


class TestNocaAdapter(unittest.TestCase):
    def test_prompts_and_schemas_match_noca_pixels_contract(self) -> None:
        act_prompt = computer_use_system_prompt("act")
        guide_prompt = computer_use_system_prompt("guide")
        self.assertIn("capture_px", act_prompt)
        self.assertNotIn("0-1000 grid", act_prompt)
        self.assertIn("Guide mode is active", guide_prompt)

        act_tools = {t["function"]["name"] for t in build_dive_tools(mode="act")}
        guide_tools = {t["function"]["name"] for t in build_dive_tools(mode="guide")}
        self.assertIn("computer_action", act_tools)
        self.assertNotIn("computer_action", guide_tools)
        self.assertIn("draw_ink", guide_tools)

        planner = constrained_planner_schema()
        self.assertEqual(planner["required"], ["steps"])
        self.assertEqual(planner["additionalProperties"], False)

    def test_gemma4_sse_parser_and_dsl(self) -> None:
        raw = (
            "<|channel>thought\nNeed to click Export button at (812, 440).<channel|>"
            '<|tool_call>call:computer_action{state_id:<|"|>st_1<|"|>,actions:[{action:<|"|>click<|"|>,'
            'target:{point:{space:<|"|>capture_px<|"|>,x:812,y:440}}}]}<tool_call|>'
        )
        parsed = parse_gemma4_output(raw)
        self.assertEqual(parsed.reasoning, "Need to click Export button at (812, 440).")
        self.assertEqual(len(parsed.tool_calls), 1)
        self.assertEqual(parsed.tool_calls[0]["function"]["name"], "computer_action")
        args = json.loads(parsed.tool_calls[0]["function"]["arguments"])
        self.assertEqual(args["state_id"], "st_1")
        self.assertEqual(args["actions"][0]["target"]["point"], {"space": "capture_px", "x": 812, "y": 440})

        dsl_str = '{text:<|"|>hello, key:world<|"|>,count:2}'
        self.assertEqual(json.loads(gemma_dsl_to_json(dsl_str)), {"text": "hello, key:world", "count": 2})

        trailing_eq = '<|tool_call>call:draw_ink={primitives:[{kind:<|"|>ellipse<|"|>,cx:200,cy:150,rx:30,ry:20}]}<tool_call|>'
        parsed_eq = parse_gemma4_output(trailing_eq)
        self.assertEqual(parsed_eq.tool_calls[0]["function"]["name"], "draw_ink")

        # Stray quote after numeric value must raise rather than corrupting subsequent keys.
        with self.assertRaises(ValueError):
            gemma_dsl_to_json('{x:106,y:32",state_id:<|"|>s1<|"|>}')
        with self.assertRaises(ValueError):
            gemma_dsl_to_json('{text:<|"|>unterminated}')
        # parse_gemma4_output preserves malformed DSL so translate_tool_calls rejects cleanly.
        bad_parsed = parse_gemma4_output('<|tool_call>call:computer_action{x:106,y:32"}<tool_call|>')
        with self.assertRaises(ValueError):
            translate_tool_calls(bad_parsed.tool_calls, frame=_sample_frame(w=1920, h=1080, lw=1920.0, lh=1080.0))

    def test_repair_json_arguments(self) -> None:
        schema = {
            "type": "object",
            "properties": {
                "steps": {"type": "array"},
                "note": {"type": "string"},
            },
        }
        repaired = repair_json_arguments(
            '{"steps":"[{\\"id\\":\\"s1\\",\\"unused\\":null}]","note":"{\\"keep\\":true}",}',
            schema=schema,
        )
        self.assertEqual(repaired["steps"], [{"id": "s1"}])
        self.assertEqual(repaired["note"], '{"keep":true}')

        xml_leak = '<parameter name="state_id">st_9</parameter><parameter name="actions">[{"action":"wait"}]</parameter>'
        self.assertEqual(repair_json_arguments(xml_leak)["state_id"], "st_9")

        with self.assertRaises(ValueError):
            repair_json_arguments('{"a":1,"a":2}')

    def test_format_user_observation_image_before_text(self) -> None:
        frame = _sample_frame(b64="ZmFrZQ==")
        parts = format_user_observation(
            task_goal="Bold the header row",
            frame=frame,
            state_id="st_1",
            previous_ops=["clicked cell A1"],
        )
        self.assertEqual(parts[0]["type"], "image_url")
        self.assertEqual(parts[1]["type"], "text")
        self.assertIn("coordinate_scale=pixels", parts[1]["text"])
        self.assertIn("geometry=3456x2234", parts[1]["text"])

    def test_translate_tool_calls_validates_pixels_and_ink(self) -> None:
        frame = _sample_frame(w=1920, h=1080, lw=1920.0, lh=1080.0)
        turn = translate_tool_calls(
            [
                {
                    "function": {
                        "name": "computer_action",
                        "arguments": json.dumps({
                            "state_id": "st_1",
                            "actions": [
                                {"action": "click", "target": {"point": {"space": "capture_px", "x": 500, "y": 300}}, "count": 2},
                                {"action": "type_text", "target": {"focused": True}, "text": "Hello"},
                            ],
                        }),
                    }
                },
                {
                    "function": {
                        "name": "draw_ink",
                        "arguments": json.dumps({
                            "primitives": [
                                {"kind": "pill", "x": 500, "y": 280, "text": "Target"},
                                {"kind": "ellipse", "cx": 200, "cy": 150, "rx": 30, "ry": 20},
                            ]
                        }),
                    }
                },
            ],
            frame=frame,
        )
        self.assertEqual(turn.computer_commands[0]["clicks"], 2)
        self.assertEqual(turn.computer_commands[1]["text"], "Hello")
        self.assertEqual(turn.ink_primitives[0]["kind"], "pill")
        self.assertEqual((turn.ink_primitives[1]["x"], turn.ink_primitives[1]["y"]), (200, 150))

        with self.assertRaises(CoordinateContractError):
            translate_tool_calls(
                [{
                    "function": {
                        "name": "computer_action",
                        "arguments": json.dumps({
                            "state_id": "st_1",
                            "actions": [{"action": "click", "target": {"point": {"space": "grid_1000", "x": 500, "y": 500}}}],
                        }),
                    }
                }],
                frame=frame,
            )

        # Missing y in zoom_screenshot must fail loudly instead of defaulting to 0.
        with self.assertRaises(CoordinateContractError):
            translate_tool_calls(
                [{
                    "function": {
                        "name": "zoom_screenshot",
                        "arguments": json.dumps({"observation_id": "frm_1", "x": 1001, "width": 228, "height": 42}),
                    }
                }],
                frame=frame,
            )

    def test_compact_history_strips_old_images_and_keeps_coords(self) -> None:
        frame = _sample_frame(w=1920, h=1080, lw=1920.0, lh=1080.0)
        msgs = [{"role": "system", "content": "sys"}]
        for i in range(5):
            msgs.append({
                "role": "user",
                "content": [
                    {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{'A' * 200}"}},
                    {"type": "text", "text": f"step {i}"},
                ],
            })
            msgs.append({"role": "assistant", "content": f"reply {i}"})
        compacted = compact_history(
            msgs,
            frame=frame,
            pending_confirm_summary="cfm_1 awaiting user",
            keep_recent_messages=4,
        )
        self.assertIn(SUMMARY_PREFIX, compacted[1]["content"])
        self.assertIn("coordinate_scale=pixels", compacted[1]["content"])
        self.assertIn("cfm_1 awaiting user", compacted[1]["content"])
        older_images = [
            p
            for m in compacted[:-2]
            if isinstance(m.get("content"), list)
            for p in m["content"]
            if p.get("type") == "image_url"
        ]
        self.assertEqual(older_images, [])
        self.assertIn(IMAGE_PLACEHOLDER, json.dumps(compacted))


if __name__ == "__main__":
    unittest.main()
