// The r2r wire runtime (codec r2r1): the safe, std-only Rust every emitted record leans on. One copy, pasted into a
// crate by R2rCore::Wire.runtime. Byte rules (shared with the Ruby fingerprint in wire.rb):
//   varint  minimal unsigned LEB128 (overlong and over-10-byte forms refused); signed values zigzag, no bias
//   i32     a zigzag varint that must fit i32
//   f64     8 little-endian bytes; every NaN is written as 0x7ff8000000000000, any other NaN is refused; -0.0 is kept
//   bool    one byte, exactly 0 or 1; an option tag is the same
//   string  varint byte length + UTF-8 (validated, never normalised); list = varint count + items
//   record  nested: its fields inline in declaration order (no length, no fingerprint); list(Record) = count + items
//   map     varint count + (string key, value) pairs; keys strictly increasing by UTF-8 bytes (unsorted or duplicate refused)
//   count   checked against the input left before anything is allocated; constraints (range, length, enum, item count) on decode
//   frame   fingerprint(8) | payload length (varint) | payload | CRC-32 IEEE (4 bytes LE, over everything before it)
// A refusal names the CRC-32 of every byte received (`crc`), so a report points at one exact input.
pub mod wire {
    use std::fmt;

    pub const NAN_BITS: u64 = 0x7ff8_0000_0000_0000;

    const CRC_TABLE: [u32; 256] = crc_table();

    const fn crc_table() -> [u32; 256] {
        let mut t = [0u32; 256];
        let mut i = 0;
        while i < 256 {
            let mut c = i as u32;
            let mut k = 0;
            while k < 8 {
                c = if c & 1 != 0 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 };
                k += 1;
            }
            t[i] = c;
            i += 1;
        }
        t
    }

    pub fn crc32(bytes: &[u8]) -> u32 {
        let mut c = !0u32;
        for &b in bytes {
            c = CRC_TABLE[((c ^ b as u32) & 0xff) as usize] ^ (c >> 8);
        }
        !c
    }

    pub fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|b| format!("{b:02x}")).collect()
    }

    pub fn zigzag(v: i64) -> u64 {
        ((v << 1) ^ (v >> 63)) as u64
    }

    pub fn unzigzag(u: u64) -> i64 {
        ((u >> 1) as i64) ^ -((u & 1) as i64)
    }

    pub fn put_u64(out: &mut Vec<u8>, mut v: u64) {
        while v >= 0x80 {
            out.push((v as u8 & 0x7f) | 0x80);
            v >>= 7;
        }
        out.push(v as u8);
    }

    pub fn put_i64(out: &mut Vec<u8>, v: i64) {
        put_u64(out, zigzag(v));
    }

    pub fn put_i32(out: &mut Vec<u8>, v: i32) {
        put_u64(out, zigzag(i64::from(v)));
    }

    /// The bits a float has on the wire: every NaN is one value.
    pub fn bits(v: f64) -> u64 {
        if v.is_nan() { NAN_BITS } else { v.to_bits() }
    }

    pub fn put_f64(out: &mut Vec<u8>, v: f64) {
        out.extend_from_slice(&bits(v).to_le_bytes());
    }

    pub fn put_bool(out: &mut Vec<u8>, v: bool) {
        out.push(u8::from(v));
    }

    pub fn put_str(out: &mut Vec<u8>, v: &str) {
        put_u64(out, v.len() as u64);
        out.extend_from_slice(v.as_bytes());
    }

    /// How deep a decode is inside each `max_depth` field (key `Record.field`) along the current path.
    #[derive(Default)]
    pub struct Depth(Vec<(&'static str, u32)>);

    impl Depth {
        pub fn new() -> Self {
            Self(Vec::new())
        }

        /// Enters the field `key`; false when the chain would be more than `max` records deep (the record itself is 1).
        pub fn enter(&mut self, key: &'static str, max: u32) -> bool {
            let at = match self.0.iter().position(|(k, _)| *k == key) {
                Some(i) => i,
                None => {
                    self.0.push((key, 0));
                    self.0.len() - 1
                }
            };
            if self.0[at].1 + 1 >= max {
                return false;
            }
            self.0[at].1 += 1;
            true
        }

        pub fn leave(&mut self, key: &'static str) {
            if let Some(e) = self.0.iter_mut().find(|(k, _)| *k == key) {
                e.1 -= 1;
            }
        }
    }

    /// Reads from a byte slice; every method answers a static reason on refusal and never panics.
    pub struct Reader<'a> {
        buf: &'a [u8],
        pos: usize,
    }

    impl<'a> Reader<'a> {
        pub fn new(buf: &'a [u8]) -> Self {
            Reader { buf, pos: 0 }
        }

        pub fn position(&self) -> usize {
            self.pos
        }

        pub fn remaining(&self) -> usize {
            self.buf.len() - self.pos
        }

        fn take(&mut self, n: usize) -> Result<&'a [u8], &'static str> {
            if n > self.remaining() {
                return Err("ends early");
            }
            let s = &self.buf[self.pos..self.pos + n];
            self.pos += n;
            Ok(s)
        }

        pub fn u64(&mut self) -> Result<u64, &'static str> {
            let mut v = 0u64;
            for i in 0..10 {
                let b = self.take(1)?[0];
                if i == 9 && b > 1 {
                    return Err("varint too long");
                }
                v |= u64::from(b & 0x7f) << (7 * i);
                if b & 0x80 == 0 {
                    if i > 0 && b == 0 {
                        return Err("overlong varint");
                    }
                    return Ok(v);
                }
            }
            Err("varint too long")
        }

        pub fn i64(&mut self) -> Result<i64, &'static str> {
            self.u64().map(unzigzag)
        }

        pub fn i32(&mut self) -> Result<i32, &'static str> {
            i32::try_from(self.i64()?).map_err(|_| "i32 out of range")
        }

        pub fn f64(&mut self) -> Result<f64, &'static str> {
            let s = self.take(8)?;
            let mut b = [0u8; 8];
            b.copy_from_slice(s);
            let bits = u64::from_le_bytes(b);
            let v = f64::from_bits(bits);
            if v.is_nan() && bits != NAN_BITS {
                return Err("non-canonical NaN");
            }
            Ok(v)
        }

        pub fn bool(&mut self) -> Result<bool, &'static str> {
            match self.take(1)?[0] {
                0 => Ok(false),
                1 => Ok(true),
                _ => Err("bool is not 0 or 1"),
            }
        }

        pub fn tag(&mut self) -> Result<bool, &'static str> {
            match self.take(1)?[0] {
                0 => Ok(false),
                1 => Ok(true),
                _ => Err("option tag is not 0 or 1"),
            }
        }

        /// A count or length, checked against the input left (each item takes at least `min_item` bytes) before
        /// anything is allocated for it.
        pub fn count(&mut self, min_item: usize) -> Result<usize, &'static str> {
            let n = self.u64()?;
            let room = (self.remaining() / min_item.max(1)) as u64;
            if n > room {
                return Err("count exceeds the remaining input");
            }
            usize::try_from(n).map_err(|_| "count exceeds usize")
        }

        pub fn string(&mut self) -> Result<String, &'static str> {
            let n = self.count(1)?;
            let b = self.take(n)?;
            std::str::from_utf8(b).map(str::to_owned).map_err(|_| "invalid UTF-8")
        }
    }

    /// The path of a field under the record at `p` (empty at the top): `author.name`.
    pub fn join(p: &str, name: &str) -> String {
        if p.is_empty() { name.to_string() } else { format!("{p}.{name}") }
    }

    /// `v` is inside the bounds that are set (a NaN is outside any bound).
    pub fn in_range<T: PartialOrd + Copy>(v: T, lo: Option<T>, hi: Option<T>) -> bool {
        lo.map_or(true, |l| v >= l) && hi.map_or(true, |h| v <= h)
    }

    /// The string has a character count inside the bounds that are set.
    pub fn chars_between(s: &str, lo: Option<usize>, hi: Option<usize>) -> bool {
        let n = s.chars().count();
        lo.map_or(true, |l| n >= l) && hi.map_or(true, |h| n <= h)
    }

    pub fn one_of(s: &str, allowed: &[&str]) -> bool {
        allowed.contains(&s)
    }

    /// An item count inside the bounds that are set.
    pub fn items(n: usize, lo: Option<usize>, hi: Option<usize>) -> bool {
        lo.map_or(true, |l| n >= l) && hi.map_or(true, |h| n <= h)
    }

    /// What `decode` of a payload refuses with; `path` names the field (`tags[2]`, `author.name`).
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub enum Fault {
        Malformed { path: String, why: &'static str },
        Trailing { extra: usize },
    }

    impl Fault {
        pub fn at(path: impl Into<String>, why: &'static str) -> Fault {
            Fault::Malformed { path: path.into(), why }
        }
    }

    /// What `from_frame` refuses with, checked in this order. `crc` is the CRC-32 of every byte received.
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub enum Refusal {
        Truncated { need: u64, have: u64, crc: u32 },
        Checksum { expected: u32, got: u32, crc: u32 },
        Fingerprint { expected: [u8; 8], got: [u8; 8], crc: u32 },
        Malformed { path: String, why: &'static str, crc: u32 },
        Trailing { extra: usize, crc: u32 },
    }

    impl Refusal {
        pub fn crc(&self) -> u32 {
            match self {
                Refusal::Truncated { crc, .. }
                | Refusal::Checksum { crc, .. }
                | Refusal::Fingerprint { crc, .. }
                | Refusal::Malformed { crc, .. }
                | Refusal::Trailing { crc, .. } => *crc,
            }
        }
    }

    impl fmt::Display for Refusal {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            match self {
                Refusal::Truncated { need, have, crc } => {
                    write!(f, "truncated frame: needs at least {need} bytes, has {have} (frame crc {crc:08x})")
                }
                Refusal::Checksum { expected, got, crc } => {
                    write!(f, "checksum mismatch: frame says {expected:08x}, bytes give {got:08x} (frame crc {crc:08x})")
                }
                Refusal::Fingerprint { expected, got, crc } => {
                    write!(f, "fingerprint mismatch: expected {}, got {} (frame crc {crc:08x})", hex(expected), hex(got))
                }
                Refusal::Malformed { path, why, crc } => {
                    write!(f, "malformed at `{path}`: {why} (frame crc {crc:08x})")
                }
                Refusal::Trailing { extra, crc } => {
                    write!(f, "{extra} trailing byte(s) after the frame (frame crc {crc:08x})")
                }
            }
        }
    }

    impl std::error::Error for Refusal {}

    pub fn frame(fingerprint: &[u8; 8], payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(payload.len() + 23);
        out.extend_from_slice(fingerprint);
        put_u64(&mut out, payload.len() as u64);
        out.extend_from_slice(payload);
        let c = crc32(&out);
        out.extend_from_slice(&c.to_le_bytes());
        out
    }

    /// Checks a frame and decodes its payload with `decode`; the refusals come in the documented order.
    pub fn open<T>(fingerprint: &[u8; 8], input: &[u8], decode: fn(&[u8]) -> Result<T, Fault>) -> Result<T, Refusal> {
        let crc = crc32(input);
        let have = input.len() as u64;
        if input.len() < 8 {
            return Err(Refusal::Truncated { need: 13, have, crc });
        }
        let mut r = Reader::new(&input[8..]);
        let len = match r.u64() {
            Ok(n) => n,
            Err("ends early") => return Err(Refusal::Truncated { need: have + 5, have, crc }),
            Err(why) => return Err(Refusal::Malformed { path: "length".to_string(), why, crc }),
        };
        let start = 8 + r.position();
        let end = (start as u64).saturating_add(len);
        let total = end.saturating_add(4);
        let (Ok(end), Ok(total_len)) = (usize::try_from(end), usize::try_from(total)) else {
            return Err(Refusal::Truncated { need: total, have, crc });
        };
        if input.len() < total_len {
            return Err(Refusal::Truncated { need: total, have, crc });
        }
        let expected = u32::from_le_bytes([input[end], input[end + 1], input[end + 2], input[end + 3]]);
        let got = crc32(&input[..end]);
        if expected != got {
            return Err(Refusal::Checksum { expected, got, crc });
        }
        let mut seen = [0u8; 8];
        seen.copy_from_slice(&input[..8]);
        if seen != *fingerprint {
            return Err(Refusal::Fingerprint { expected: *fingerprint, got: seen, crc });
        }
        let value = decode(&input[start..end]).map_err(|fault| match fault {
            Fault::Malformed { path, why } => Refusal::Malformed { path, why, crc },
            Fault::Trailing { extra } => Refusal::Trailing { extra, crc },
        })?;
        if input.len() > total_len {
            return Err(Refusal::Trailing { extra: input.len() - total_len, crc });
        }
        Ok(value)
    }
}
