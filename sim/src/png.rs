//! Pure-Rust PNG encoder (Sub filter + fixed-Huffman LZ77 zlib) and base64 encoder.

const PNG_SIG: [u8; 8] = [137, 80, 78, 71, 13, 10, 26, 10];

const LEN_BASE: [u16; 29] = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131,
    163, 195, 227, 258,
];
const LEN_EXTRA: [u8; 29] = [
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
];
const DIST_BASE: [u16; 30] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537,
    2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
];
const DIST_EXTRA: [u8; 30] = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13,
    13,
];

fn crc32(data: &[u8]) -> u32 {
    let mut c = 0xffff_ffffu32;
    for &b in data {
        c ^= b as u32;
        for _ in 0..8 {
            let mask = (c & 1).wrapping_neg();
            c = (c >> 1) ^ (0xedb8_8320u32 & mask);
        }
    }
    !c
}

fn adler32(data: &[u8]) -> u32 {
    const MOD: u32 = 65521;
    let mut s1 = 1u32;
    let mut s2 = 0u32;
    for chunk in data.chunks(5552) {
        for &b in chunk {
            s1 += b as u32;
            s2 += s1;
        }
        s1 %= MOD;
        s2 %= MOD;
    }
    (s2 << 16) | s1
}

struct BitWriter {
    buf: Vec<u8>,
    acc: u32,
    bits: u8,
}

impl BitWriter {
    fn new(cap: usize) -> Self {
        Self {
            buf: Vec::with_capacity(cap),
            acc: 0,
            bits: 0,
        }
    }

    #[inline]
    fn write_bits(&mut self, val: u32, n: u8) {
        self.acc |= val << self.bits;
        self.bits += n;
        while self.bits >= 8 {
            self.buf.push(self.acc as u8);
            self.acc >>= 8;
            self.bits -= 8;
        }
    }

    #[inline]
    fn write_huff(&mut self, code_msb: u32, n: u8) {
        let mut rev = 0u32;
        let mut v = code_msb;
        for _ in 0..n {
            rev = (rev << 1) | (v & 1);
            v >>= 1;
        }
        self.write_bits(rev, n);
    }

    #[inline]
    fn write_lit(&mut self, sym: u16) {
        if sym <= 143 {
            self.write_huff(0x30 + sym as u32, 8);
        } else if sym <= 255 {
            self.write_huff(0x190 + (sym - 144) as u32, 9);
        } else if sym <= 279 {
            self.write_huff((sym - 256) as u32, 7);
        } else {
            self.write_huff(0xc0 + (sym - 280) as u32, 8);
        }
    }

    #[inline]
    fn write_match(&mut self, length: usize, dist: usize) {
        let mut li = 28usize;
        for i in 0..29 {
            let max_l = if i == 28 {
                258
            } else {
                LEN_BASE[i] as usize + (1usize << LEN_EXTRA[i]) - 1
            };
            if length <= max_l {
                li = i;
                break;
            }
        }
        self.write_lit(257 + li as u16);
        let lex = LEN_EXTRA[li];
        if lex > 0 {
            self.write_bits((length - LEN_BASE[li] as usize) as u32, lex);
        }

        let mut di = 29usize;
        for i in 0..30 {
            let max_d = DIST_BASE[i] as usize + (1usize << DIST_EXTRA[i]) - 1;
            if dist <= max_d {
                di = i;
                break;
            }
        }
        self.write_huff(di as u32, 5);
        let dex = DIST_EXTRA[di];
        if dex > 0 {
            self.write_bits((dist - DIST_BASE[di] as usize) as u32, dex);
        }
    }

    fn finish(mut self) -> Vec<u8> {
        if self.bits > 0 {
            self.buf.push(self.acc as u8);
            self.acc = 0;
            self.bits = 0;
        }
        self.buf
    }
}

fn zlib_compress_fast(raw: &[u8]) -> Vec<u8> {
    let mut bw = BitWriter::new(raw.len() / 8 + 64);
    bw.buf.push(0x78);
    bw.buf.push(0x01);
    bw.write_bits(1, 1); // BFINAL = 1
    bw.write_bits(1, 2); // BTYPE = 01 (fixed Huffman)

    const HASH_BITS: usize = 13;
    const HASH_SIZE: usize = 1 << HASH_BITS;
    let mut head = vec![u32::MAX; HASH_SIZE];
    let n = raw.len();
    let mut pos = 0usize;

    let hash3 = |p: usize| -> usize {
        let v = (raw[p] as u32) | ((raw[p + 1] as u32) << 8) | ((raw[p + 2] as u32) << 16);
        ((v.wrapping_mul(0x9e37_79b1u32)) >> (32 - HASH_BITS)) as usize
    };

    while pos < n {
        // Fast path for long zero/solid runs (common after PNG Sub filter on UI frames).
        if pos >= 3 && raw[pos] == raw[pos - 3] {
            let max_len = (n - pos).min(258);
            let mut m = 0usize;
            while m < max_len && raw[pos + m] == raw[pos - 3 + m] {
                m += 1;
            }
            if m >= 3 {
                bw.write_match(m, 3);
                pos += m;
                continue;
            }
        }
        if pos + 3 <= n {
            let h = hash3(pos);
            let prev = head[h];
            head[h] = pos as u32;
            if prev != u32::MAX {
                let pp = prev as usize;
                let dist = pos - pp;
                if dist > 0 && dist <= 32768 && raw[pp] == raw[pos] && raw[pp + 1] == raw[pos + 1] && raw[pp + 2] == raw[pos + 2] {
                    let max_len = (n - pos).min(258);
                    let mut m = 3usize;
                    while m < max_len && raw[pp + m] == raw[pos + m] {
                        m += 1;
                    }
                    bw.write_match(m, dist);
                    // Update hash sparsely for long matches to stay sub-2ms.
                    let step = if m > 16 { 4 } else { 1 };
                    let mut k = 1usize;
                    while k < m && pos + k + 3 <= n {
                        let hk = hash3(pos + k);
                        head[hk] = (pos + k) as u32;
                        k += step;
                    }
                    pos += m;
                    continue;
                }
            }
        }
        bw.write_lit(raw[pos] as u16);
        pos += 1;
    }

    bw.write_lit(256); // EOB
    let mut out = bw.finish();
    out.extend_from_slice(&adler32(raw).to_be_bytes());
    out
}

fn write_chunk(out: &mut Vec<u8>, ctype: &[u8; 4], data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    let start = out.len();
    out.extend_from_slice(ctype);
    out.extend_from_slice(data);
    let crc = crc32(&out[start..]);
    out.extend_from_slice(&crc.to_be_bytes());
}

pub fn encode_png_rgb8(width: u32, height: u32, rgb: &[u8]) -> Vec<u8> {
    let w = width as usize;
    let h = height as usize;
    let row_bytes = w * 3;
    debug_assert_eq!(rgb.len(), row_bytes * h);

    // Filter type 1 (Sub): turns horizontal solid UI spans into 0x00 runs.
    let mut filtered = Vec::with_capacity((row_bytes + 1) * h);
    for y in 0..h {
        let row = &rgb[y * row_bytes..(y + 1) * row_bytes];
        filtered.push(1);
        for x in 0..row_bytes {
            let left = if x >= 3 { row[x - 3] } else { 0 };
            filtered.push(row[x].wrapping_sub(left));
        }
    }

    let compressed = zlib_compress_fast(&filtered);
    let mut png = Vec::with_capacity(compressed.len() + 64);
    png.extend_from_slice(&PNG_SIG);

    let mut ihdr = [0u8; 13];
    ihdr[0..4].copy_from_slice(&width.to_be_bytes());
    ihdr[4..8].copy_from_slice(&height.to_be_bytes());
    ihdr[8] = 8; // bit depth
    ihdr[9] = 2; // RGB
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    write_chunk(&mut png, b"IHDR", &ihdr);
    write_chunk(&mut png, b"IDAT", &compressed);
    write_chunk(&mut png, b"IEND", &[]);
    png
}

pub fn base64_encode(data: &[u8]) -> String {
    const LUT: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((data.len() + 2) / 3) * 4);
    let mut i = 0usize;
    while i + 3 <= data.len() {
        let v = ((data[i] as u32) << 16) | ((data[i + 1] as u32) << 8) | (data[i + 2] as u32);
        out.push(LUT[((v >> 18) & 0x3f) as usize] as char);
        out.push(LUT[((v >> 12) & 0x3f) as usize] as char);
        out.push(LUT[((v >> 6) & 0x3f) as usize] as char);
        out.push(LUT[(v & 0x3f) as usize] as char);
        i += 3;
    }
    let rem = data.len() - i;
    if rem == 1 {
        let v = (data[i] as u32) << 16;
        out.push(LUT[((v >> 18) & 0x3f) as usize] as char);
        out.push(LUT[((v >> 12) & 0x3f) as usize] as char);
        out.push('=');
        out.push('=');
    } else if rem == 2 {
        let v = ((data[i] as u32) << 16) | ((data[i + 1] as u32) << 8);
        out.push(LUT[((v >> 18) & 0x3f) as usize] as char);
        out.push(LUT[((v >> 12) & 0x3f) as usize] as char);
        out.push(LUT[((v >> 6) & 0x3f) as usize] as char);
        out.push('=');
    }
    out
}
