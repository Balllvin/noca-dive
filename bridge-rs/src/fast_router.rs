//! Zero-allocation byte/slice deterministic fast-path command router (<10 us).

use crate::protocol::NdFastCmd;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FastAction {
    Stop,
    Pause,
    Resume,
    Mute,
    Unmute,
    ClearAnnotations,
    SetMode(&'static str),
    SetSpeed(&'static str),
    Scroll {
        direction: &'static str,
        dx: i32,
        dy: i32,
        amount: i32,
    },
    StartPtt,
    StopPtt,
    TtsStop,
}

impl FastAction {
    pub fn name(self) -> &'static str {
        match self {
            FastAction::Stop => "stop",
            FastAction::Pause => "pause",
            FastAction::Resume => "resume",
            FastAction::Mute => "mute",
            FastAction::Unmute => "unmute",
            FastAction::ClearAnnotations => "clear_annotations",
            FastAction::SetMode("guide") => "mode_guide",
            FastAction::SetMode(_) => "mode_act",
            FastAction::SetSpeed("deliberate") => "speed_deliberate",
            FastAction::SetSpeed("fast") => "speed_fast",
            FastAction::SetSpeed(_) => "speed_balanced",
            FastAction::Scroll { direction: "up", .. } => "scroll_up",
            FastAction::Scroll { direction: "down", .. } => "scroll_down",
            FastAction::Scroll { direction: "left", .. } => "scroll_left",
            FastAction::Scroll { direction: "right", .. } => "scroll_right",
            FastAction::Scroll { .. } => "scroll",
            FastAction::StartPtt => "start_ptt",
            FastAction::StopPtt => "stop_ptt",
            FastAction::TtsStop => "tts_stop",
        }
    }

    pub fn message(self) -> &'static str {
        match self {
            FastAction::Stop => "Stopped.",
            FastAction::Pause => "Paused.",
            FastAction::Resume => "Resumed.",
            FastAction::Mute => "Microphone muted.",
            FastAction::Unmute => "Microphone unmuted.",
            FastAction::ClearAnnotations => "Annotations cleared.",
            FastAction::SetMode("guide") => "Switched to guide mode.",
            FastAction::SetMode(_) => "Switched to act mode.",
            FastAction::SetSpeed("deliberate") => "Action speed set to deliberate.",
            FastAction::SetSpeed("fast") => "Action speed set to fast.",
            FastAction::SetSpeed(_) => "Action speed set to balanced.",
            FastAction::Scroll { direction: "up", .. } => "Scrolled up.",
            FastAction::Scroll { direction: "down", .. } => "Scrolled down.",
            FastAction::Scroll { direction: "left", .. } => "Scrolled left.",
            FastAction::Scroll { direction: "right", .. } => "Scrolled right.",
            FastAction::Scroll { .. } => "Scrolled.",
            FastAction::StartPtt => "Listening.",
            FastAction::StopPtt => "Stopped listening.",
            FastAction::TtsStop => "Speech stopped.",
        }
    }
}

pub fn match_fast_opcode(cmd: &NdFastCmd) -> Option<FastAction> {
    match cmd.opcode {
        1 => Some(FastAction::Stop),
        2 => Some(FastAction::Pause),
        3 => Some(FastAction::Resume),
        4 => Some(FastAction::Mute),
        5 => Some(FastAction::Unmute),
        6 => Some(FastAction::SetMode("guide")),
        7 => Some(FastAction::SetMode("act")),
        8 => Some(FastAction::ClearAnnotations),
        9 => {
            let (dir, amt) = if cmd.arg1 > 0 {
                ("up", cmd.arg1)
            } else if cmd.arg1 < 0 {
                ("down", -cmd.arg1)
            } else if cmd.arg0 > 0 {
                ("left", cmd.arg0)
            } else {
                ("right", (-cmd.arg0).max(1))
            };
            Some(FastAction::Scroll {
                direction: dir,
                dx: cmd.arg0,
                dy: cmd.arg1,
                amount: amt,
            })
        }
        10 => match cmd.arg0 {
            1 => Some(FastAction::SetSpeed("deliberate")),
            3 => Some(FastAction::SetSpeed("fast")),
            _ => Some(FastAction::SetSpeed("balanced")),
        },
        11 => Some(FastAction::StartPtt),
        12 => Some(FastAction::StopPtt),
        13 => Some(FastAction::TtsStop),
        _ => None,
    }
}

/// Zero-allocation matcher over raw UTF-8 command bytes.
/// Uses a fixed 128-byte stack buffer (zero heap allocation in hot path).
pub fn match_fast_command(input: &str) -> Option<FastAction> {
    let mut buf = [0u8; 128];
    let mut len = 0usize;
    let mut prev_space = true;
    for b in input.bytes() {
        let low = b.to_ascii_lowercase();
        let is_trim = matches!(low, b'.' | b',' | b'!' | b'?' | b';' | b':' | b' ' | b'\t' | b'\r' | b'\n' | b'"' | b'\'' | b'`');
        if is_trim {
            if !prev_space && len > 0 && len < buf.len() {
                buf[len] = b' ';
                len += 1;
                prev_space = true;
            }
            continue;
        }
        if len >= buf.len() {
            return None; // Long utterance -> model route.
        }
        buf[len] = low;
        len += 1;
        prev_space = false;
    }
    while len > 0 && buf[len - 1] == b' ' {
        len -= 1;
    }
    if len == 0 {
        return None;
    }
    let s = &buf[..len];
    let s = s.strip_prefix(b"please ").unwrap_or(s);

    match s {
        b"stop" | b"abort" | b"cancel" | b"halt" | b"stop now" | b"stop everything" | b"emergency stop" => {
            return Some(FastAction::Stop);
        }
        b"pause" | b"hold on" | b"wait a second" | b"freeze" => return Some(FastAction::Pause),
        b"resume" | b"continue" | b"unpause" | b"keep going" | b"go ahead" => return Some(FastAction::Resume),
        b"mute" | b"mute mic" | b"mute microphone" | b"stop listening" | b"silence mic" => return Some(FastAction::Mute),
        b"unmute" | b"unmute mic" | b"unmute microphone" | b"start listening" | b"listen" => return Some(FastAction::Unmute),
        b"clear"
        | b"clear annotations"
        | b"clear drawings"
        | b"clear ink"
        | b"clear overlay"
        | b"clear screen"
        | b"erase annotations"
        | b"hide annotations" => return Some(FastAction::ClearAnnotations),
        b"slow down" | b"slower" => return Some(FastAction::SetSpeed("deliberate")),
        b"speed up" | b"faster" => return Some(FastAction::SetSpeed("fast")),
        _ => {}
    }

    // Mode switch: [switch to | enter | enable] (guide|act) [mode]
    let m = s
        .strip_prefix(b"switch to ")
        .or_else(|| s.strip_prefix(b"enter "))
        .or_else(|| s.strip_prefix(b"enable "))
        .unwrap_or(s);
    let m = m.strip_suffix(b" mode").unwrap_or(m);
    if m == b"guide" {
        return Some(FastAction::SetMode("guide"));
    }
    if m == b"act" {
        return Some(FastAction::SetMode("act"));
    }

    // Speed set: [set] [action] speed [to] <speed>
    let sp = s.strip_prefix(b"set ").unwrap_or(s);
    let sp = sp.strip_prefix(b"action ").unwrap_or(sp);
    if let Some(rest) = sp.strip_prefix(b"speed ") {
        let rest = rest.strip_prefix(b"to ").unwrap_or(rest);
        let speed = match rest {
            b"deliberate" | b"slow" => "deliberate",
            b"balanced" | b"normal" | b"default" => "balanced",
            b"fast" | b"quick" => "fast",
            _ => return None,
        };
        return Some(FastAction::SetSpeed(speed));
    }

    // Scroll: scroll (up|down|left|right) [by] [amt]
    if let Some(rest) = s.strip_prefix(b"scroll ") {
        let (dir, tail) = if let Some(t) = rest.strip_prefix(b"up") {
            ("up", t)
        } else if let Some(t) = rest.strip_prefix(b"down") {
            ("down", t)
        } else if let Some(t) = rest.strip_prefix(b"left") {
            ("left", t)
        } else if let Some(t) = rest.strip_prefix(b"right") {
            ("right", t)
        } else {
            return None;
        };
        let tail = if tail.is_empty() {
            tail
        } else if let Some(t) = tail.strip_prefix(b" ") {
            t.strip_prefix(b"by ").unwrap_or(t)
        } else {
            return None;
        };
        let amount = parse_scroll_amount(tail)?;
        let (dx, dy) = match dir {
            "up" => (0, amount),
            "down" => (0, -amount),
            "left" => (amount, 0),
            _ => (-amount, 0),
        };
        return Some(FastAction::Scroll {
            direction: dir,
            dx,
            dy,
            amount,
        });
    }

    None
}

fn parse_scroll_amount(tail: &[u8]) -> Option<i32> {
    if tail.is_empty() {
        return Some(360);
    }
    match tail {
        b"a bit" | b"a little" => return Some(180),
        b"a lot" | b"page" => return Some(720),
        b"all the way" => return Some(2400),
        _ => {}
    }
    if tail.iter().all(|b| b.is_ascii_digit()) {
        let mut n = 0i32;
        for &b in tail {
            n = n.saturating_mul(10).saturating_add((b - b'0') as i32);
        }
        let scaled = if n <= 20 { n * 120 } else { n };
        return Some(scaled.clamp(40, 2400));
    }
    None
}
