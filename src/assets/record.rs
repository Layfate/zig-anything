// ZigAnything recorder for Rust. zig-anything appends the typed call to the
// original (`Args`, `decode_args`, `run_case`, ...) and compiles the result
// against the original, which is built as the crate `za_target`.
// usage: recorder <run|bench> <source> <function> <cases.jsonl> <out> [iterations]
// The protocol and the ZA_* variables are described in docs/ARCHITECTURE.md.
#![allow(warnings)]

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::fmt::Debug;
use std::io::Write;

fn fail(msg: &str) -> ! {
    eprintln!("zig-anything recorder: {msg}");
    std::process::exit(86)
}

// ---------------------------------------------------------------- JSON input

#[derive(Clone, Debug)]
pub enum Json {
    Null,
    Bool(bool),
    Int(i128),
    Num(f64),
    Str(String),
    Arr(Vec<Json>),
    Obj(Vec<(String, Json)>),
}

struct Parser<'a> {
    s: &'a [u8],
    i: usize,
}

impl Parser<'_> {
    fn ws(&mut self) {
        while self.i < self.s.len() && self.s[self.i] <= b' ' {
            self.i += 1;
        }
    }

    fn value(&mut self) -> Json {
        self.ws();
        match self.s[self.i] {
            b'{' => {
                let mut o = Vec::new();
                self.i += 1;
                loop {
                    self.ws();
                    match self.s[self.i] {
                        b'}' => break,
                        b',' => self.i += 1,
                        _ => {
                            let k = self.string();
                            self.ws();
                            self.i += 1; // ':'
                            o.push((k, self.value()));
                        }
                    }
                }
                self.i += 1;
                if let [(k, Json::Str(v))] = &o[..] {
                    if k == "$num" {
                        return Json::Num(match v.as_str() {
                            "NaN" => f64::NAN,
                            "Infinity" => f64::INFINITY,
                            _ => f64::NEG_INFINITY,
                        });
                    }
                }
                Json::Obj(o)
            }
            b'[' => {
                let mut a = Vec::new();
                self.i += 1;
                loop {
                    self.ws();
                    match self.s[self.i] {
                        b']' => break,
                        b',' => self.i += 1,
                        _ => a.push(self.value()),
                    }
                }
                self.i += 1;
                Json::Arr(a)
            }
            b'"' => Json::Str(self.string()),
            b't' => {
                self.i += 4;
                Json::Bool(true)
            }
            b'f' => {
                self.i += 5;
                Json::Bool(false)
            }
            b'n' => {
                self.i += 4;
                Json::Null
            }
            _ => {
                let from = self.i;
                while self.i < self.s.len() && b"+-0123456789.eE".contains(&self.s[self.i]) {
                    self.i += 1;
                }
                let t = std::str::from_utf8(&self.s[from..self.i]).unwrap();
                match t.parse::<i128>() {
                    Ok(n) => Json::Int(n),
                    Err(_) => Json::Num(t.parse().unwrap_or_else(|_| fail("a case is not valid JSON"))),
                }
            }
        }
    }

    fn hex4(&mut self) -> u32 {
        let t = std::str::from_utf8(&self.s[self.i..self.i + 4]).unwrap();
        self.i += 4;
        u32::from_str_radix(t, 16).unwrap()
    }

    fn string(&mut self) -> String {
        let mut out: Vec<u8> = Vec::new();
        self.i += 1;
        loop {
            let c = self.s[self.i];
            self.i += 1;
            match c {
                b'"' => break,
                b'\\' => {
                    let e = self.s[self.i];
                    self.i += 1;
                    match e {
                        b'n' => out.push(b'\n'),
                        b't' => out.push(b'\t'),
                        b'r' => out.push(b'\r'),
                        b'b' => out.push(8),
                        b'f' => out.push(12),
                        b'u' => {
                            let mut n = self.hex4();
                            if (0xD800..0xDC00).contains(&n) && self.s[self.i..].starts_with(b"\\u") {
                                self.i += 2;
                                n = 0x10000 + ((n - 0xD800) << 10) + (self.hex4().wrapping_sub(0xDC00) & 0x3FF);
                            }
                            let ch = char::from_u32(n).unwrap_or('\u{FFFD}');
                            out.extend_from_slice(ch.encode_utf8(&mut [0; 4]).as_bytes());
                        }
                        _ => out.push(e),
                    }
                }
                _ => out.push(c),
            }
        }
        String::from_utf8(out).unwrap_or_else(|_| fail("a case is not valid UTF-8"))
    }
}

// ----------------------------------------------------------------- arguments

pub trait Dec: Sized {
    fn dec(v: &Json) -> Result<Self, String>;
}

fn arg<T: Dec>(v: &[Json], i: usize) -> Result<T, String> {
    let x = v.get(i).ok_or_else(|| format!("argument {} is missing", i + 1))?;
    T::dec(x).map_err(|e| format!("argument {}: {e}", i + 1))
}

macro_rules! dec_int { ($($t:ty)*) => { $(impl Dec for $t {
    fn dec(v: &Json) -> Result<Self, String> {
        let n = match v {
            Json::Int(n) => *n,
            Json::Num(f) if f.fract() == 0.0 && f.abs() < 1e30 => *f as i128,
            _ => return Err(format!("cannot pass {} as {}", v.json(), stringify!($t))),
        };
        <$t>::try_from(n).map_err(|_| format!("{n} does not fit {}", stringify!($t)))
    }
})* } }
dec_int!(i8 i16 i32 i64 i128 isize u8 u16 u32 u64 u128 usize);

macro_rules! dec_float { ($($t:ty)*) => { $(impl Dec for $t {
    fn dec(v: &Json) -> Result<Self, String> {
        match v {
            Json::Int(n) => Ok(*n as $t),
            Json::Num(f) => Ok(*f as $t),
            _ => Err(format!("cannot pass {} as {}", v.json(), stringify!($t))),
        }
    }
})* } }
dec_float!(f32 f64);

impl Dec for bool {
    fn dec(v: &Json) -> Result<Self, String> {
        if let Json::Bool(b) = v { Ok(*b) } else { Err(format!("cannot pass {} as bool", v.json())) }
    }
}
impl Dec for String {
    fn dec(v: &Json) -> Result<Self, String> {
        if let Json::Str(s) = v { Ok(s.clone()) } else { Err(format!("cannot pass {} as a string", v.json())) }
    }
}
// References are leaked: the recorder is one short run.
impl Dec for &'static str {
    fn dec(v: &Json) -> Result<Self, String> {
        Ok(Box::leak(String::dec(v)?.into_boxed_str()))
    }
}
impl<T: Dec + 'static> Dec for &'static [T] {
    fn dec(v: &Json) -> Result<Self, String> {
        Ok(Box::leak(Vec::<T>::dec(v)?.into_boxed_slice()))
    }
}
impl<T: Dec + 'static> Dec for &'static T {
    fn dec(v: &Json) -> Result<Self, String> {
        Ok(Box::leak(Box::new(T::dec(v)?)))
    }
}
impl<T: Dec> Dec for Box<T> {
    fn dec(v: &Json) -> Result<Self, String> {
        T::dec(v).map(Box::new)
    }
}
impl Dec for std::borrow::Cow<'static, str> {
    fn dec(v: &Json) -> Result<Self, String> {
        String::dec(v).map(Into::into)
    }
}
impl Dec for char {
    fn dec(v: &Json) -> Result<Self, String> {
        let s = String::dec(v)?;
        let mut it = s.chars();
        match (it.next(), it.next()) {
            (Some(c), None) => Ok(c),
            _ => Err(format!("cannot pass {} as one char", v.json())),
        }
    }
}
impl<T: Dec> Dec for Vec<T> {
    fn dec(v: &Json) -> Result<Self, String> {
        if let Json::Arr(a) = v { a.iter().map(T::dec).collect() } else { Err(format!("cannot pass {} as a list", v.json())) }
    }
}
impl<T: Dec, const N: usize> Dec for [T; N] {
    fn dec(v: &Json) -> Result<Self, String> {
        Vec::<T>::dec(v)?.try_into().map_err(|_| format!("expected {N} elements"))
    }
}
impl<T: Dec> Dec for Option<T> {
    fn dec(v: &Json) -> Result<Self, String> {
        if let Json::Null = v { Ok(None) } else { T::dec(v).map(Some) }
    }
}
macro_rules! dec_map { ($($m:ident $k:ty),*) => { $(impl<V: Dec> Dec for $m<$k, V> {
    fn dec(v: &Json) -> Result<Self, String> {
        let Json::Obj(o) = v else { return Err(format!("cannot pass {} as a map", v.json())) };
        o.iter().map(|(k, x)| Ok((<$k>::dec(&Json::Str(k.clone()))?, V::dec(x)?))).collect()
    }
})* } }
dec_map!(HashMap String, HashMap &'static str, BTreeMap String, BTreeMap &'static str);

// ------------------------------------------------------------------- results

/// Values a recorded function can return.
pub trait Enc {
    fn enc(&self, o: &mut String);
    fn json(&self) -> String {
        let mut o = String::new();
        self.enc(&mut o);
        o
    }
}

fn enc_str(s: &str, o: &mut String) {
    o.push('"');
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o.push('"');
}

fn enc_items<'a, T: Enc + 'a>(it: impl Iterator<Item = &'a T>, o: &mut String) {
    o.push('[');
    for (i, x) in it.enumerate() {
        if i > 0 {
            o.push(',');
        }
        x.enc(o);
    }
    o.push(']');
}

macro_rules! enc_int { ($($t:ty)*) => { $(impl Enc for $t { fn enc(&self, o: &mut String) { o.push_str(&self.to_string()) } })* } }
enc_int!(i8 i16 i32 i64 i128 isize u8 u16 u32 u64 u128 usize bool);

impl Enc for f64 {
    fn enc(&self, o: &mut String) {
        if self.is_nan() {
            o.push_str("{\"$num\":\"NaN\"}")
        } else if self.is_infinite() {
            o.push_str(if *self > 0.0 { "{\"$num\":\"Infinity\"}" } else { "{\"$num\":\"-Infinity\"}" })
        } else {
            o.push_str(&format!("{self:?}"))
        }
    }
}
impl Enc for f32 { fn enc(&self, o: &mut String) { (*self as f64).enc(o) } }
impl Enc for str { fn enc(&self, o: &mut String) { enc_str(self, o) } }
impl Enc for String { fn enc(&self, o: &mut String) { enc_str(self, o) } }
impl Enc for char { fn enc(&self, o: &mut String) { enc_str(self.encode_utf8(&mut [0; 4]), o) } }
impl Enc for () { fn enc(&self, o: &mut String) { o.push_str("null") } }
impl<T: Enc + ?Sized> Enc for &T { fn enc(&self, o: &mut String) { (**self).enc(o) } }
impl<T: Enc + ?Sized> Enc for &mut T { fn enc(&self, o: &mut String) { (**self).enc(o) } }
impl<T: Enc + ?Sized> Enc for Box<T> { fn enc(&self, o: &mut String) { (**self).enc(o) } }
impl<T: Enc + ?Sized + ToOwned> Enc for std::borrow::Cow<'_, T> { fn enc(&self, o: &mut String) { (**self).enc(o) } }
impl<T: Enc> Enc for [T] { fn enc(&self, o: &mut String) { enc_items(self.iter(), o) } }
impl<T: Enc, const N: usize> Enc for [T; N] { fn enc(&self, o: &mut String) { enc_items(self.iter(), o) } }
impl<T: Enc> Enc for Vec<T> { fn enc(&self, o: &mut String) { enc_items(self.iter(), o) } }
impl<T: Enc> Enc for VecDeque<T> { fn enc(&self, o: &mut String) { enc_items(self.iter(), o) } }
impl<T: Enc> Enc for BTreeSet<T> { fn enc(&self, o: &mut String) { enc_items(self.iter(), o) } }
impl<T: Enc> Enc for Option<T> {
    fn enc(&self, o: &mut String) {
        match self {
            Some(x) => x.enc(o),
            None => o.push_str("null"),
        }
    }
}
impl<T: Enc, S> Enc for HashSet<T, S> {
    fn enc(&self, o: &mut String) {
        // Hash order changes between runs: sort by the encoded text.
        let mut items: Vec<String> = self.iter().map(|x| x.json()).collect();
        items.sort();
        o.push('[');
        o.push_str(&items.join(","));
        o.push(']');
    }
}

fn enc_map<'a, K: Enc + 'a, V: Enc + 'a>(it: impl Iterator<Item = (&'a K, &'a V)>, o: &mut String) {
    o.push('{');
    for (i, (k, v)) in it.enumerate() {
        if i > 0 {
            o.push(',');
        }
        let key = k.json();
        if key.starts_with('"') { o.push_str(&key) } else { enc_str(&key, o) }
        o.push(':');
        v.enc(o);
    }
    o.push('}');
}
impl<K: Enc, V: Enc, S> Enc for HashMap<K, V, S> { fn enc(&self, o: &mut String) { enc_map(self.iter(), o) } }
impl<K: Enc, V: Enc> Enc for BTreeMap<K, V> { fn enc(&self, o: &mut String) { enc_map(self.iter(), o) } }

macro_rules! enc_tuple { ($($n:ident $i:tt),+) => {
    impl<$($n: Enc),+> Enc for ($($n,)+) {
        fn enc(&self, o: &mut String) {
            o.push('[');
            $(if $i > 0 { o.push(',') } self.$i.enc(o);)+
            o.push(']');
        }
    }
} }
enc_tuple!(A 0);
enc_tuple!(A 0, B 1);
enc_tuple!(A 0, B 1, C 2);
enc_tuple!(A 0, B 1, C 2, D 3);

impl Enc for Json {
    fn enc(&self, o: &mut String) {
        match self {
            Json::Null => o.push_str("null"),
            Json::Bool(b) => b.enc(o),
            Json::Int(n) => n.enc(o),
            Json::Num(f) => f.enc(o),
            Json::Str(s) => enc_str(s, o),
            Json::Arr(a) => enc_items(a.iter(), o),
            Json::Obj(m) => enc_map(m.iter().map(|(k, v)| (k, v)), o),
        }
    }
}

/// `(&W(result)).outcome()` picks `Fallible` for a `Result` and `Plain` for
/// everything else, by method lookup order, so no type has to be named.
pub struct W<T>(pub T);
pub trait Fallible { fn outcome(&self) -> String; }
pub trait Plain { fn outcome(&self) -> String; }

impl<T: Enc, E: Debug> Fallible for W<Result<T, E>> {
    fn outcome(&self) -> String {
        match &self.0 {
            Ok(v) => format!("{{\"ok\":{}", v.json()),
            Err(e) => {
                // `ParseError::Empty` prints as `Empty`: the variant, or the
                // struct name. Strings have no name.
                let text = format!("{e:?}");
                let name: String = text.chars().take_while(|c| c.is_alphanumeric() || *c == '_').collect();
                error_record(if name.is_empty() { "Error" } else { &name }, &text)
            }
        }
    }
}
impl<T: Enc> Plain for &W<T> {
    fn outcome(&self) -> String {
        format!("{{\"ok\":{}", self.0.json())
    }
}

fn error_record(name: &str, msg: &str) -> String {
    let msg: String = msg.chars().take(200).collect();
    format!("{{\"err\":{},\"msg\":{}", name.json(), msg.json())
}

// ---------------------------------------------------------------------- main

fn main() {
    let argv: Vec<String> = std::env::args().collect();
    if argv.len() < 6 {
        fail("usage: recorder <run|bench> <source> <function> <cases> <out> [iterations]");
    }
    let text = std::fs::read(&argv[4]).unwrap_or_else(|e| fail(&format!("cannot read {}: {e}", argv[4])));
    let mut raws: Vec<Vec<Json>> = Vec::new();
    for line in text.split(|b| *b == b'\n').filter(|l| l.iter().any(|b| *b > b' ')) {
        let Json::Obj(o) = (Parser { s: line, i: 0 }).value() else { fail("a case is not an object") };
        match o.into_iter().find(|(k, _)| k == "args") {
            Some((_, Json::Arr(a))) => raws.push(a),
            _ => fail("a case has no \"args\""),
        }
    }
    let decode = |i: usize| -> Args { decode_args(&raws[i]).unwrap_or_else(|e| fail(&format!("case {}, {e}", i + 1))) };

    std::panic::set_hook(Box::new(|_| {})); // panics are recorded, not printed

    if argv[1] == "run" {
        let effects = std::env::var("ZA_EFFECTS").as_deref() == Ok("1");
        let first: usize = std::env::var("ZA_START").ok().and_then(|s| s.parse().ok()).unwrap_or(0);
        let mut out = std::fs::OpenOptions::new()
            .create(true)
            .write(true)
            .append(first > 0)
            .truncate(first == 0)
            .open(&argv[5])
            .unwrap_or_else(|e| fail(&format!("cannot write {}: {e}", argv[5])));
        for i in first..raws.len() {
            let mut a = decode(i);
            let before = if effects { after_case(&a) } else { String::new() };
            let mut rec = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| run_case(&mut a))) {
                Ok(r) => r,
                Err(p) => {
                    let msg = p.downcast_ref::<String>().cloned().or_else(|| p.downcast_ref::<&str>().map(|s| s.to_string()));
                    error_record("Panic", &msg.unwrap_or_default())
                }
            };
            if effects {
                let after = after_case(&a);
                if after != before {
                    rec.push_str(",\"mut\":");
                    rec.push_str(&after);
                }
            }
            rec.push_str("}\n");
            out.write_all(rec.as_bytes()).unwrap_or_else(|e| fail(&format!("cannot write results: {e}")));
        }
    } else if argv[1] == "bench" {
        let iters: u64 = argv.get(6).and_then(|s| s.parse().ok()).unwrap_or(1);
        let fresh: Vec<Args> = (0..raws.len()).map(decode).collect();
        let mut cases = fresh.clone();
        let mut ns: u128 = 0;
        for pass in 0..=iters {
            // Arguments the original takes by value are cloned off the clock.
            for (a, f) in cases.iter_mut().zip(&fresh) {
                refresh(a, f);
            }
            let t0 = std::time::Instant::now();
            for a in cases.iter_mut() {
                bench_case(a);
            }
            if pass > 0 {
                ns += t0.elapsed().as_nanos(); // the first pass is a warm-up
            }
        }
        let line = format!("{{\"cases\":{},\"iterations\":{iters},\"ns\":{ns}}}\n", cases.len());
        std::fs::write(&argv[5], line).unwrap_or_else(|e| fail(&format!("cannot write {}: {e}", argv[5])));
    } else {
        fail(&format!("unknown mode '{}'", argv[1]));
    }
}

// ------------------------------------------------- generated for this function
