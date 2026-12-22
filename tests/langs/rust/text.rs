//! Sample functions, the same in every language under tests/langs.

use std::fmt;

#[derive(Debug, PartialEq)]
pub enum StatsError {
    Empty,
}

impl fmt::Display for StatsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "no values")
    }
}

/// ASCII letters and digits in lower case; everything else becomes one dash.
pub fn slugify(text: &str) -> String {
    let mut out = String::new();
    for c in text.chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c.to_ascii_lowercase());
        } else if !out.is_empty() && !out.ends_with('-') {
            out.push('-');
        }
    }
    out.trim_end_matches('-').to_string()
}

pub fn mean(xs: &[f64]) -> Result<f64, StatsError> {
    if xs.is_empty() {
        return Err(StatsError::Empty);
    }
    let mut sum = 0.0;
    for x in xs {
        sum += x;
    }
    Ok(sum / xs.len() as f64)
}

pub fn scale(xs: &mut [f64], by: f64) {
    for x in xs.iter_mut() {
        *x *= by;
    }
}

pub fn longest(words: Vec<String>) -> Option<String> {
    let mut best: Option<String> = None;
    for w in words {
        if best.as_ref().map_or(true, |b| w.len() > b.len()) {
            best = Some(w);
        }
    }
    best
}

pub fn count_char(text: &str, wanted: char, ignore_case: bool) -> usize {
    text.chars().filter(|c| *c == wanted || (ignore_case && c.eq_ignore_ascii_case(&wanted))).count()
}

/// Panics when the sum does not fit a byte.
pub fn checksum(bytes: &[u8], start: Option<u8>) -> u8 {
    bytes.iter().fold(start.unwrap_or(0), |a, b| a.checked_add(*b).expect("checksum overflow"))
}

pub fn largest<T: PartialOrd + Copy>(xs: &[T]) -> T {
    xs[0]
}

fn helper(x: i32) -> i32 {
    x
}

pub fn twice(x: i32) -> i64 {
    i64::from(helper(x)) * 2
}
