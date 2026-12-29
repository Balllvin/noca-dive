//! Pure-Rust crisp 5x7 ASCII bitmap font and 2D framebuffer primitives (RGB8).

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rgb(pub u8, pub u8, pub u8);

impl Rgb {
    pub const fn hex(v: u32) -> Self {
        Self(((v >> 16) & 0xff) as u8, ((v >> 8) & 0xff) as u8, (v & 0xff) as u8)
    }
}

#[derive(Clone, Debug)]
pub struct Canvas {
    pub width: u32,
    pub height: u32,
    pub pixels: Vec<u8>,
}

impl Canvas {
    pub fn new(width: u32, height: u32, bg: Rgb) -> Self {
        let mut pixels = vec![0u8; (width as usize) * (height as usize) * 3];
        for px in pixels.chunks_exact_mut(3) {
            px[0] = bg.0;
            px[1] = bg.1;
            px[2] = bg.2;
        }
        Self { width, height, pixels }
    }

    #[inline]
    pub fn set_px(&mut self, x: i32, y: i32, c: Rgb) {
        if x < 0 || y < 0 || x >= self.width as i32 || y >= self.height as i32 {
            return;
        }
        let idx = ((y as usize) * (self.width as usize) + (x as usize)) * 3;
        self.pixels[idx] = c.0;
        self.pixels[idx + 1] = c.1;
        self.pixels[idx + 2] = c.2;
    }

    #[allow(dead_code)]
    #[inline]
    pub fn blend_px(&mut self, x: i32, y: i32, c: Rgb, alpha_num: u32) {
        if x < 0 || y < 0 || x >= self.width as i32 || y >= self.height as i32 {
            return;
        }
        let idx = ((y as usize) * (self.width as usize) + (x as usize)) * 3;
        let inv = 256 - alpha_num;
        self.pixels[idx] = ((self.pixels[idx] as u32 * inv + c.0 as u32 * alpha_num) >> 8) as u8;
        self.pixels[idx + 1] = ((self.pixels[idx + 1] as u32 * inv + c.1 as u32 * alpha_num) >> 8) as u8;
        self.pixels[idx + 2] = ((self.pixels[idx + 2] as u32 * inv + c.2 as u32 * alpha_num) >> 8) as u8;
    }

    pub fn fill_rect(&mut self, x: u32, y: u32, w: u32, h: u32, c: Rgb) {
        let x0 = x.min(self.width) as usize;
        let y0 = y.min(self.height) as usize;
        let x1 = x.saturating_add(w).min(self.width) as usize;
        let y1 = y.saturating_add(h).min(self.height) as usize;
        let stride = self.width as usize * 3;
        for row in y0..y1 {
            let off = row * stride;
            for col in x0..x1 {
                let i = off + col * 3;
                self.pixels[i] = c.0;
                self.pixels[i + 1] = c.1;
                self.pixels[i + 2] = c.2;
            }
        }
    }

    pub fn dim_overlay(&mut self, alpha_num: u32, tint: Rgb) {
        let inv = 256 - alpha_num;
        for px in self.pixels.chunks_exact_mut(3) {
            px[0] = ((px[0] as u32 * inv + tint.0 as u32 * alpha_num) >> 8) as u8;
            px[1] = ((px[1] as u32 * inv + tint.1 as u32 * alpha_num) >> 8) as u8;
            px[2] = ((px[2] as u32 * inv + tint.2 as u32 * alpha_num) >> 8) as u8;
        }
    }

    pub fn stroke_rect(&mut self, x: u32, y: u32, w: u32, h: u32, t: u32, c: Rgb) {
        if w == 0 || h == 0 || t == 0 {
            return;
        }
        self.fill_rect(x, y, w, t, c);
        self.fill_rect(x, y + h.saturating_sub(t), w, t, c);
        self.fill_rect(x, y, t, h, c);
        self.fill_rect(x + w.saturating_sub(t), y, t, h, c);
    }

    pub fn fill_round_rect(&mut self, x: u32, y: u32, w: u32, h: u32, r: u32, c: Rgb) {
        let rad = r.min(w / 2).min(h / 2) as i32;
        if rad <= 1 {
            self.fill_rect(x, y, w, h, c);
            return;
        }
        self.fill_rect(x + rad as u32, y, w - (rad * 2) as u32, h, c);
        self.fill_rect(x, y + rad as u32, rad as u32, h - (rad * 2) as u32, c);
        self.fill_rect(x + w - rad as u32, y + rad as u32, rad as u32, h - (rad * 2) as u32, c);
        let r2 = rad * rad;
        for dy in 0..rad {
            for dx in 0..rad {
                let d2 = (rad - dx - 1) * (rad - dx - 1) + (rad - dy - 1) * (rad - dy - 1);
                if d2 <= r2 {
                    self.set_px(x as i32 + dx, y as i32 + dy, c);
                    self.set_px(x as i32 + w as i32 - 1 - dx, y as i32 + dy, c);
                    self.set_px(x as i32 + dx, y as i32 + h as i32 - 1 - dy, c);
                    self.set_px(x as i32 + w as i32 - 1 - dx, y as i32 + h as i32 - 1 - dy, c);
                }
            }
        }
    }

    pub fn stroke_round_rect(&mut self, x: u32, y: u32, w: u32, h: u32, r: u32, c: Rgb) {
        let rad = r.min(w / 2).min(h / 2);
        if rad <= 1 {
            self.stroke_rect(x, y, w, h, 1, c);
            return;
        }
        self.fill_rect(x + rad, y, w - rad * 2, 1, c);
        self.fill_rect(x + rad, y + h - 1, w - rad * 2, 1, c);
        self.fill_rect(x, y + rad, 1, h - rad * 2, c);
        self.fill_rect(x + w - 1, y + rad, 1, h - rad * 2, c);
        let ri = rad as i32;
        for dy in 0..ri {
            for dx in 0..ri {
                let fx = ri - dx - 1;
                let fy = ri - dy - 1;
                let d2 = fx * fx + fy * fy;
                if d2 <= ri * ri && d2 >= (ri - 1) * (ri - 1) {
                    self.set_px(x as i32 + dx, y as i32 + dy, c);
                    self.set_px(x as i32 + w as i32 - 1 - dx, y as i32 + dy, c);
                    self.set_px(x as i32 + dx, y as i32 + h as i32 - 1 - dy, c);
                    self.set_px(x as i32 + w as i32 - 1 - dx, y as i32 + h as i32 - 1 - dy, c);
                }
            }
        }
    }

    pub fn fill_circle(&mut self, cx: i32, cy: i32, r: i32, c: Rgb) {
        let r2 = r * r;
        for dy in -r..=r {
            for dx in -r..=r {
                if dx * dx + dy * dy <= r2 {
                    self.set_px(cx + dx, cy + dy, c);
                }
            }
        }
    }

    pub fn draw_line(&mut self, mut x0: i32, mut y0: i32, x1: i32, y1: i32, c: Rgb) {
        let dx = (x1 - x0).abs();
        let sx = if x0 < x1 { 1 } else { -1 };
        let dy = -(y1 - y0).abs();
        let sy = if y0 < y1 { 1 } else { -1 };
        let mut err = dx + dy;
        loop {
            self.set_px(x0, y0, c);
            if x0 == x1 && y0 == y1 {
                break;
            }
            let e2 = 2 * err;
            if e2 >= dy {
                err += dy;
                x0 += sx;
            }
            if e2 <= dx {
                err += dx;
                y0 += sy;
            }
        }
    }

    pub fn draw_text(&mut self, x: u32, y: u32, text: &str, scale: u32, c: Rgb) {
        self.draw_text_max_w(x, y, text, scale, c, self.width.saturating_sub(x));
    }

    pub fn draw_text_max_w(&mut self, x: u32, y: u32, text: &str, scale: u32, c: Rgb, max_w: u32) {
        let s = scale.max(1);
        let step = 6 * s;
        let mut cx = x;
        for ch in text.chars() {
            if cx + 5 * s > x.saturating_add(max_w) {
                break;
            }
            if ch == '\n' {
                break;
            }
            let glyph = glyph_5x7(ch);
            for (row, &bits) in glyph.iter().enumerate() {
                if bits == 0 {
                    continue;
                }
                for col in 0..5 {
                    if (bits & (1 << (4 - col))) != 0 {
                        self.fill_rect(cx + col * s, y + (row as u32) * s, s, s, c);
                    }
                }
            }
            cx += step;
        }
    }

    pub fn draw_text_wrapped(&mut self, x: u32, y: u32, text: &str, scale: u32, c: Rgb, max_w: u32, max_lines: u32) -> u32 {
        let s = scale.max(1);
        let step = (6 * s).max(1);
        let chars_per_line = (max_w / step).max(1) as usize;
        let line_h = 9 * s;
        let mut line_idx = 0u32;
        for para in text.split('\n') {
            if line_idx >= max_lines {
                break;
            }
            let mut cur = String::new();
            for word in para.split_whitespace() {
                if cur.is_empty() {
                    if word.chars().count() > chars_per_line {
                        let clipped: String = word.chars().take(chars_per_line).collect();
                        self.draw_text(x, y + line_idx * line_h, &clipped, s, c);
                        line_idx += 1;
                        if line_idx >= max_lines {
                            return line_idx;
                        }
                    } else {
                        cur.push_str(word);
                    }
                } else if cur.chars().count() + 1 + word.chars().count() <= chars_per_line {
                    cur.push(' ');
                    cur.push_str(word);
                } else {
                    self.draw_text(x, y + line_idx * line_h, &cur, s, c);
                    line_idx += 1;
                    if line_idx >= max_lines {
                        return line_idx;
                    }
                    cur.clear();
                    cur.push_str(word);
                }
            }
            if !cur.is_empty() && line_idx < max_lines {
                self.draw_text(x, y + line_idx * line_h, &cur, s, c);
                line_idx += 1;
            } else if para.is_empty() {
                line_idx += 1;
            }
        }
        line_idx
    }

    pub fn text_width(text: &str, scale: u32) -> u32 {
        let n = text.chars().count() as u32;
        if n == 0 {
            0
        } else {
            (n * 6 - 1) * scale.max(1)
        }
    }

    pub fn draw_button(&mut self, x: u32, y: u32, w: u32, h: u32, label: &str, bg: Rgb, fg: Rgb, border: Option<Rgb>, scale: u32) {
        self.fill_round_rect(x, y, w, h, 6, bg);
        if let Some(bc) = border {
            self.stroke_round_rect(x, y, w, h, 6, bc);
        }
        let s = scale.max(1);
        let tw = Self::text_width(label, s);
        let th = 7 * s;
        let tx = x + w.saturating_sub(tw) / 2;
        let ty = y + h.saturating_sub(th) / 2;
        self.draw_text_max_w(tx.max(x + 4), ty, label, s, fg, w.saturating_sub(8));
    }

    pub fn crop_upscaled(&self, rx: u32, ry: u32, rw: u32, rh: u32, max_out_w: u32) -> (u32, u32, Vec<u8>) {
        let x0 = rx.min(self.width.saturating_sub(1));
        let y0 = ry.min(self.height.saturating_sub(1));
        let w = rw.max(1).min(self.width - x0);
        let h = rh.max(1).min(self.height - y0);
        let scale = (max_out_w / w).clamp(1, 6);
        let ow = w * scale;
        let oh = h * scale;
        let mut out = vec![0u8; (ow as usize) * (oh as usize) * 3];
        for yy in 0..oh {
            let sy = (y0 + yy / scale) as usize;
            for xx in 0..ow {
                let sx = (x0 + xx / scale) as usize;
                let si = (sy * self.width as usize + sx) * 3;
                let di = (yy as usize * ow as usize + xx as usize) * 3;
                out[di..di + 3].copy_from_slice(&self.pixels[si..si + 3]);
            }
        }
        (ow, oh, out)
    }

    #[allow(dead_code)]
    pub fn draw_highlight_box(&mut self, x: u32, y: u32, w: u32, h: u32, c: Rgb) {
        self.stroke_rect(x, y, w, h, 3, c);
    }

    #[allow(dead_code)]
    pub fn draw_check(&mut self, x: u32, y: u32, s: u32, c: Rgb) {
        let xi = x as i32;
        let yi = y as i32;
        let si = s as i32;
        self.draw_line(xi + si / 5, yi + si / 2, xi + si * 2 / 5, yi + si * 3 / 4, c);
        self.draw_line(xi + si * 2 / 5, yi + si * 3 / 4, xi + si * 4 / 5, yi + si / 4, c);
        self.draw_line(xi + si / 5, yi + si / 2 + 1, xi + si * 2 / 5, yi + si * 3 / 4 + 1, c);
        self.draw_line(xi + si * 2 / 5, yi + si * 3 / 4 + 1, xi + si * 4 / 5, yi + si / 4 + 1, c);
    }
}

/// Crisp 5x7 bitmap font for printable ASCII (32..=126). Each byte holds 5 bits (LSB=right).
pub fn glyph_5x7(ch: char) -> [u8; 7] {
    match ch {
        ' ' => [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
        '!' => [0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04],
        '"' => [0x0A, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00],
        '#' => [0x0A, 0x1F, 0x0A, 0x0A, 0x1F, 0x0A, 0x00],
        '$' => [0x04, 0x0F, 0x14, 0x0E, 0x05, 0x1E, 0x04],
        '%' => [0x19, 0x19, 0x02, 0x04, 0x08, 0x13, 0x13],
        '&' => [0x0C, 0x12, 0x14, 0x08, 0x15, 0x12, 0x0D],
        '\'' => [0x04, 0x04, 0x08, 0x00, 0x00, 0x00, 0x00],
        '(' => [0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02],
        ')' => [0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08],
        '*' => [0x00, 0x04, 0x15, 0x0E, 0x15, 0x04, 0x00],
        '+' => [0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00],
        ',' => [0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08],
        '-' => [0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00],
        '.' => [0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C],
        '/' => [0x01, 0x02, 0x02, 0x04, 0x08, 0x08, 0x10],
        '0' => [0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E],
        '1' => [0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E],
        '2' => [0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F],
        '3' => [0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E],
        '4' => [0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02],
        '5' => [0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E],
        '6' => [0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E],
        '7' => [0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08],
        '8' => [0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E],
        '9' => [0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C],
        ':' => [0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00],
        ';' => [0x00, 0x04, 0x04, 0x00, 0x04, 0x04, 0x08],
        '<' => [0x02, 0x04, 0x08, 0x10, 0x08, 0x04, 0x02],
        '=' => [0x00, 0x00, 0x1F, 0x00, 0x1F, 0x00, 0x00],
        '>' => [0x08, 0x04, 0x02, 0x01, 0x02, 0x04, 0x08],
        '?' => [0x0E, 0x11, 0x01, 0x02, 0x04, 0x00, 0x04],
        '@' => [0x0E, 0x11, 0x17, 0x15, 0x17, 0x10, 0x0E],
        'A' => [0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11],
        'B' => [0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E],
        'C' => [0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E],
        'D' => [0x1E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x1E],
        'E' => [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F],
        'F' => [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10],
        'G' => [0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F],
        'H' => [0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11],
        'I' => [0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E],
        'J' => [0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C],
        'K' => [0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11],
        'L' => [0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F],
        'M' => [0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11],
        'N' => [0x11, 0x11, 0x19, 0x15, 0x13, 0x11, 0x11],
        'O' => [0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E],
        'P' => [0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10],
        'Q' => [0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D],
        'R' => [0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11],
        'S' => [0x0E, 0x11, 0x10, 0x0E, 0x01, 0x11, 0x0E],
        'T' => [0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04],
        'U' => [0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E],
        'V' => [0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04],
        'W' => [0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11],
        'X' => [0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11],
        'Y' => [0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04],
        'Z' => [0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F],
        '[' => [0x0E, 0x08, 0x08, 0x08, 0x08, 0x08, 0x0E],
        '\\' => [0x10, 0x08, 0x08, 0x04, 0x02, 0x02, 0x01],
        ']' => [0x0E, 0x02, 0x02, 0x02, 0x02, 0x02, 0x0E],
        '^' => [0x04, 0x0A, 0x11, 0x00, 0x00, 0x00, 0x00],
        '_' => [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1F],
        '`' => [0x08, 0x04, 0x02, 0x00, 0x00, 0x00, 0x00],
        'a' => [0x00, 0x00, 0x0E, 0x01, 0x0F, 0x11, 0x0F],
        'b' => [0x10, 0x10, 0x1E, 0x11, 0x11, 0x11, 0x1E],
        'c' => [0x00, 0x00, 0x0E, 0x10, 0x10, 0x10, 0x0E],
        'd' => [0x01, 0x01, 0x0F, 0x11, 0x11, 0x11, 0x0F],
        'e' => [0x00, 0x00, 0x0E, 0x11, 0x1F, 0x10, 0x0E],
        'f' => [0x06, 0x09, 0x08, 0x1C, 0x08, 0x08, 0x08],
        'g' => [0x00, 0x00, 0x0F, 0x11, 0x0F, 0x01, 0x0E],
        'h' => [0x10, 0x10, 0x1E, 0x11, 0x11, 0x11, 0x11],
        'i' => [0x04, 0x00, 0x0C, 0x04, 0x04, 0x04, 0x0E],
        'j' => [0x02, 0x00, 0x06, 0x02, 0x02, 0x12, 0x0C],
        'k' => [0x10, 0x10, 0x12, 0x14, 0x18, 0x14, 0x12],
        'l' => [0x0C, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E],
        'm' => [0x00, 0x00, 0x1A, 0x15, 0x15, 0x11, 0x11],
        'n' => [0x00, 0x00, 0x1E, 0x11, 0x11, 0x11, 0x11],
        'o' => [0x00, 0x00, 0x0E, 0x11, 0x11, 0x11, 0x0E],
        'p' => [0x00, 0x00, 0x1E, 0x11, 0x11, 0x1E, 0x10],
        'q' => [0x00, 0x00, 0x0F, 0x11, 0x11, 0x0F, 0x01],
        'r' => [0x00, 0x00, 0x16, 0x19, 0x10, 0x10, 0x10],
        's' => [0x00, 0x00, 0x0F, 0x10, 0x0E, 0x01, 0x1E],
        't' => [0x08, 0x08, 0x1C, 0x08, 0x08, 0x09, 0x06],
        'u' => [0x00, 0x00, 0x11, 0x11, 0x11, 0x13, 0x0D],
        'v' => [0x00, 0x00, 0x11, 0x11, 0x11, 0x0A, 0x04],
        'w' => [0x00, 0x00, 0x11, 0x11, 0x15, 0x15, 0x0A],
        'x' => [0x00, 0x00, 0x11, 0x0A, 0x04, 0x0A, 0x11],
        'y' => [0x00, 0x00, 0x11, 0x11, 0x0F, 0x01, 0x0E],
        'z' => [0x00, 0x00, 0x1F, 0x02, 0x04, 0x08, 0x1F],
        '{' => [0x02, 0x04, 0x04, 0x08, 0x04, 0x04, 0x02],
        '|' => [0x04, 0x04, 0x04, 0x00, 0x04, 0x04, 0x04],
        '}' => [0x08, 0x04, 0x04, 0x02, 0x04, 0x04, 0x08],
        '~' => [0x00, 0x00, 0x08, 0x15, 0x02, 0x00, 0x00],
        _ => [0x0E, 0x11, 0x02, 0x04, 0x00, 0x04, 0x00],
    }
}
