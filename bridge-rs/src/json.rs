//! Minimal zero-dependency RFC 8259 JSON parser and serializer.
//! Supports strict mode (duplicate-key rejection & finite numbers) for NOCA tool repair.

use std::collections::BTreeMap;
use std::fmt;

#[derive(Clone, Debug, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    Num(f64),
    Str(String),
    Arr(Vec<Json>),
    Obj(BTreeMap<String, Json>),
}

impl Json {
    pub fn as_str(&self) -> Option<&str> {
        match self {
            Json::Str(s) => Some(s),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Json::Num(n) => Some(*n),
            _ => None,
        }
    }

    pub fn as_i64(&self) -> Option<i64> {
        match self {
            Json::Num(n) if n.is_finite() && n.fract() == 0.0 => Some(*n as i64),
            _ => None,
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Json::Bool(b) => Some(*b),
            _ => None,
        }
    }

    pub fn as_arr(&self) -> Option<&[Json]> {
        match self {
            Json::Arr(a) => Some(a),
            _ => None,
        }
    }

    pub fn as_obj(&self) -> Option<&BTreeMap<String, Json>> {
        match self {
            Json::Obj(o) => Some(o),
            _ => None,
        }
    }

    pub fn get(&self, key: &str) -> Option<&Json> {
        self.as_obj()?.get(key)
    }

    pub fn get_str(&self, key: &str) -> Option<&str> {
        self.get(key)?.as_str()
    }

    pub fn get_bool(&self, key: &str) -> Option<bool> {
        self.get(key)?.as_bool()
    }

    pub fn get_f64(&self, key: &str) -> Option<f64> {
        self.get(key)?.as_f64()
    }

    pub fn get_i64(&self, key: &str) -> Option<i64> {
        self.get(key)?.as_i64()
    }

    pub fn strip_nulls(self) -> Json {
        match self {
            Json::Obj(map) => Json::Obj(
                map.into_iter()
                    .filter(|(_, v)| !matches!(v, Json::Null))
                    .map(|(k, v)| (k, v.strip_nulls()))
                    .collect(),
            ),
            Json::Arr(items) => Json::Arr(
                items
                    .into_iter()
                    .filter(|v| !matches!(v, Json::Null))
                    .map(Json::strip_nulls)
                    .collect(),
            ),
            other => other,
        }
    }

    pub fn to_json_string(&self) -> String {
        let mut out = String::new();
        self.write_to(&mut out);
        out
    }

    pub fn write_to(&self, out: &mut String) {
        match self {
            Json::Null => out.push_str("null"),
            Json::Bool(true) => out.push_str("true"),
            Json::Bool(false) => out.push_str("false"),
            Json::Num(n) => {
                if !n.is_finite() {
                    out.push_str("null");
                } else if n.fract() == 0.0 && n.abs() < 9_007_199_254_740_992.0 {
                    out.push_str(&format!("{}", *n as i64));
                } else {
                    out.push_str(&format!("{}", n));
                }
            }
            Json::Str(s) => write_escaped_str(s, out),
            Json::Arr(items) => {
                out.push('[');
                for (i, v) in items.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    v.write_to(out);
                }
                out.push(']');
            }
            Json::Obj(map) => {
                out.push('{');
                for (i, (k, v)) in map.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    write_escaped_str(k, out);
                    out.push(':');
                    v.write_to(out);
                }
                out.push('}');
            }
        }
    }
}

pub fn write_escaped_str(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

#[derive(Debug, Clone)]
pub struct JsonError(pub String);

impl fmt::Display for JsonError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for JsonError {}

#[derive(Clone, Copy)]
enum DupMode<'a> {
    AllowLast,
    RejectAll,
    IdenticalOnly(&'a [&'a str]),
}

pub fn parse(input: &str) -> Result<Json, JsonError> {
    parse_opts(input, DupMode::AllowLast)
}

pub fn parse_strict(input: &str) -> Result<Json, JsonError> {
    parse_opts(input, DupMode::RejectAll)
}

pub fn parse_strict_dedup_identical(input: &str, blocked_dup_keys: &[&str]) -> Result<Json, JsonError> {
    parse_opts(input, DupMode::IdenticalOnly(blocked_dup_keys))
}

fn parse_opts(input: &str, dup_mode: DupMode<'_>) -> Result<Json, JsonError> {
    let mut p = Parser {
        bytes: input.as_bytes(),
        pos: 0,
        dup_mode,
    };
    p.skip_ws();
    let v = p.parse_val(0)?;
    p.skip_ws();
    if p.pos != p.bytes.len() {
        return Err(JsonError(format!("trailing bytes at offset {}", p.pos)));
    }
    Ok(v)
}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
    dup_mode: DupMode<'a>,
}

impl<'a> Parser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\t' | b'\n' | b'\r' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn parse_val(&mut self, depth: usize) -> Result<Json, JsonError> {
        if depth > 64 {
            return Err(JsonError("nesting depth exceeded".into()));
        }
        self.skip_ws();
        match self.peek() {
            Some(b'{') => self.parse_obj(depth + 1),
            Some(b'[') => self.parse_arr(depth + 1),
            Some(b'"') => self.parse_str().map(Json::Str),
            Some(b't') => self.expect_lit(b"true", Json::Bool(true)),
            Some(b'f') => self.expect_lit(b"false", Json::Bool(false)),
            Some(b'n') => self.expect_lit(b"null", Json::Null),
            Some(b'-') | Some(b'0'..=b'9') => self.parse_num(),
            Some(c) => Err(JsonError(format!("unexpected byte '{}' at {}", c as char, self.pos))),
            None => Err(JsonError("unexpected EOF".into())),
        }
    }

    fn expect_lit(&mut self, lit: &[u8], val: Json) -> Result<Json, JsonError> {
        if self.bytes[self.pos..].starts_with(lit) {
            self.pos += lit.len();
            Ok(val)
        } else {
            Err(JsonError(format!("invalid literal at {}", self.pos)))
        }
    }

    fn parse_obj(&mut self, depth: usize) -> Result<Json, JsonError> {
        self.pos += 1; // '{'
        let mut map = BTreeMap::new();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(Json::Obj(map));
        }
        loop {
            self.skip_ws();
            if self.peek() != Some(b'"') {
                return Err(JsonError(format!("expected string key at {}", self.pos)));
            }
            let key = self.parse_str()?;
            if matches!(self.dup_mode, DupMode::RejectAll) && map.contains_key(&key) {
                return Err(JsonError(format!("duplicate JSON key: {key}")));
            }
            if let DupMode::IdenticalOnly(blocked) = self.dup_mode {
                if map.contains_key(&key) && blocked.iter().any(|b| *b == key.as_str()) {
                    return Err(JsonError(format!("duplicate security-critical JSON key: {key}")));
                }
            }
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err(JsonError(format!("expected ':' at {}", self.pos)));
            }
            self.pos += 1;
            let val = self.parse_val(depth)?;
            if let DupMode::IdenticalOnly(_) = self.dup_mode {
                if let Some(prev) = map.get(&key) {
                    if prev.to_json_string() != val.to_json_string() {
                        return Err(JsonError(format!("conflicting duplicate JSON key: {key}")));
                    }
                    self.skip_ws();
                    match self.peek() {
                        Some(b',') => {
                            self.pos += 1;
                            continue;
                        }
                        Some(b'}') => {
                            self.pos += 1;
                            return Ok(Json::Obj(map));
                        }
                        _ => return Err(JsonError(format!("expected ',' or '}}' at {}", self.pos))),
                    }
                }
            }
            map.insert(key, val);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(Json::Obj(map));
                }
                _ => return Err(JsonError(format!("expected ',' or '}}' at {}", self.pos))),
            }
        }
    }

    fn parse_arr(&mut self, depth: usize) -> Result<Json, JsonError> {
        self.pos += 1; // '['
        let mut items = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(Json::Arr(items));
        }
        loop {
            items.push(self.parse_val(depth)?);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    return Ok(Json::Arr(items));
                }
                _ => return Err(JsonError(format!("expected ',' or ']' at {}", self.pos))),
            }
        }
    }

    fn parse_str(&mut self) -> Result<String, JsonError> {
        self.pos += 1; // '"'
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b == b'"' {
                self.pos += 1;
                return Ok(out);
            }
            if b == b'\\' {
                self.pos += 1;
                let esc = self.peek().ok_or_else(|| JsonError("unterminated escape".into()))?;
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000c}'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let cp = self.parse_hex4()?;
                        let ch = if (0xD800..=0xDBFF).contains(&cp) {
                            if self.bytes[self.pos..].starts_with(b"\\u") {
                                self.pos += 2;
                                let low = self.parse_hex4()?;
                                if (0xDC00..=0xDFFF).contains(&low) {
                                    let full = 0x10000
                                        + (((cp as u32 - 0xD800) << 10) | (low as u32 - 0xDC00));
                                    char::from_u32(full).ok_or_else(|| JsonError("bad surrogate".into()))?
                                } else {
                                    return Err(JsonError("invalid low surrogate".into()));
                                }
                            } else {
                                return Err(JsonError("missing low surrogate".into()));
                            }
                        } else {
                            char::from_u32(cp as u32).ok_or_else(|| JsonError("bad unicode escape".into()))?
                        };
                        out.push(ch);
                    }
                    _ => return Err(JsonError(format!("bad escape '\\{}'", esc as char))),
                }
            } else if b < 0x20 {
                return Err(JsonError("unescaped control char in string".into()));
            } else if b < 0x80 {
                out.push(b as char);
                self.pos += 1;
            } else {
                let rem = std::str::from_utf8(&self.bytes[self.pos..])
                    .map_err(|_| JsonError("invalid UTF-8 in string".into()))?;
                let ch = rem.chars().next().unwrap();
                out.push(ch);
                self.pos += ch.len_utf8();
            }
        }
        Err(JsonError("unterminated string".into()))
    }

    fn parse_hex4(&mut self) -> Result<u16, JsonError> {
        if self.pos + 4 > self.bytes.len() {
            return Err(JsonError("truncated \\uXXXX".into()));
        }
        let s = std::str::from_utf8(&self.bytes[self.pos..self.pos + 4])
            .map_err(|_| JsonError("bad hex escape".into()))?;
        self.pos += 4;
        u16::from_str_radix(s, 16).map_err(|_| JsonError("invalid hex escape".into()))
    }

    fn parse_num(&mut self) -> Result<Json, JsonError> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        while let Some(b'0'..=b'9') = self.peek() {
            self.pos += 1;
        }
        if self.peek() == Some(b'.') {
            self.pos += 1;
            while let Some(b'0'..=b'9') = self.peek() {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            while let Some(b'0'..=b'9') = self.peek() {
                self.pos += 1;
            }
        }
        let s = std::str::from_utf8(&self.bytes[start..self.pos])
            .map_err(|_| JsonError("invalid number bytes".into()))?;
        let n: f64 = s.parse().map_err(|_| JsonError(format!("invalid number '{s}'")))?;
        if !n.is_finite() {
            return Err(JsonError(format!("non-finite number '{s}'")));
        }
        Ok(Json::Num(n))
    }
}

pub fn obj(pairs: Vec<(&str, Json)>) -> Json {
    let mut map = BTreeMap::new();
    for (k, v) in pairs {
        map.insert(k.to_string(), v);
    }
    Json::Obj(map)
}
