//! A subset of Excel number formats for display (ADR-009, design §13 B3).
//!
//! `format_cell` renders a stored value with its cell's number format, the way a spreadsheet
//! shows it. The result is display-only: copy, export, search and inspection keep using the
//! stored value. Anything outside the supported subset returns `None`, and the caller shows the
//! stored value instead, so an unsupported format never hides or alters data.
//!
//! Supported: General (left to the caller, which knows the column width), `0`, `0.00`,
//! `#,##0`, `#,##0.00` and other digit patterns with `0`, `#` and `?`, percent, scientific,
//! thousands scaling by trailing commas, up to four sections, `[Color]`, `[$sym-LCID]`, `@`,
//! quoted and escaped literals, `_x` spacing, `*x` fill (dropped), and dates and times built
//! from `y`, `m`, `d`, `h`, `s`, fractional seconds and `AM/PM`/`A/P`. Not supported (`None`):
//! conditions such as `[>100]`, elapsed time (`[h]`), fractions (`# ?/?`) and system
//! formats (`[$-F800]`).
//!
//! Month and day names, the short-date style of built-in ids 14 and 22, and the decimal and
//! grouping separators follow the locale: an explicit `[$-LCID]` in the code, else the viewer's
//! locale (design §15, Q8).

use crate::models::{CellKind, CellValue};

/// Longest format code accepted (codes from the workbook are already capped at 255 chars).
const MAX_CODE_CHARS: usize = 255;

/// Most bytes a formatted value may grow to while it is built. The viewport clamps cells to at
/// most 4,096 characters afterwards; this bound stops a text section with many `@` from
/// copying a long string hundreds of times first.
const MAX_OUTPUT_BYTES: usize = 16 * 1024;

/// Append `s` to `out` without letting `out` pass `MAX_OUTPUT_BYTES` (cut at a char boundary).
fn push_bounded(out: &mut String, s: &str) -> bool {
    let room = MAX_OUTPUT_BYTES.saturating_sub(out.len());
    if s.len() <= room {
        out.push_str(s);
        return true;
    }
    let mut cut = room;
    while cut > 0 && !s.is_char_boundary(cut) {
        cut -= 1;
    }
    out.push_str(&s[..cut]);
    false
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Lang {
    En,
    Pt,
    Es,
    Fr,
    De,
    It,
}

/// Display conventions for one locale.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Locale {
    pub lang: Lang,
    pub decimal: char,
    pub group: char,
    /// Excel's system short date, used for built-in ids 14 and 22.
    pub short_date: &'static str,
}

impl Default for Locale {
    fn default() -> Self {
        Self::EN_US
    }
}

impl Locale {
    pub const EN_US: Locale = Locale {
        lang: Lang::En,
        decimal: '.',
        group: ',',
        short_date: "m/d/yyyy",
    };

    fn european(lang: Lang, group: char, short_date: &'static str) -> Locale {
        Locale {
            lang,
            decimal: ',',
            group,
            short_date,
        }
    }

    /// Parse a POSIX or BCP 47 tag such as `pt_BR.UTF-8`, `de-DE` or `C`. Unknown languages
    /// fall back to US English.
    pub fn parse(tag: &str) -> Locale {
        let lower = tag.trim().to_ascii_lowercase();
        let base = lower.split(['.', '@']).next().unwrap_or("");
        let mut parts = base.split(['_', '-']);
        let lang = parts.next().unwrap_or("");
        let region = parts.next().unwrap_or("");
        match lang {
            "pt" => Self::european(Lang::Pt, '.', "dd/mm/yyyy"),
            "es" => Self::european(Lang::Es, '.', "dd/mm/yyyy"),
            "fr" => Self::european(Lang::Fr, '\u{202F}', "dd/mm/yyyy"),
            "de" => Self::european(Lang::De, '.', "dd.mm.yyyy"),
            "it" => Self::european(Lang::It, '.', "dd/mm/yyyy"),
            "en" if region == "gb" || region == "ie" || region == "au" || region == "nz" => {
                Locale {
                    short_date: "dd/mm/yyyy",
                    ..Self::EN_US
                }
            }
            _ => Self::EN_US,
        }
    }

    /// Locale of a Windows LCID from a `[$-LCID]` tag, by primary language.
    pub fn from_lcid(lcid: u32) -> Option<Locale> {
        let tag = match lcid & 0x3FF {
            0x09 if lcid & 0xFFFF == 0x0809 => "en_GB",
            0x09 => "en_US",
            0x16 => "pt",
            0x0A => "es",
            0x0C => "fr",
            0x07 => "de",
            0x10 => "it",
            _ => return None,
        };
        Some(Self::parse(tag))
    }

    pub fn name(&self) -> &'static str {
        match self.lang {
            Lang::En => "en",
            Lang::Pt => "pt",
            Lang::Es => "es",
            Lang::Fr => "fr",
            Lang::De => "de",
            Lang::It => "it",
        }
    }

    fn months(&self) -> (&'static [&'static str; 12], &'static [&'static str; 12]) {
        match self.lang {
            Lang::En => (&EN_MONTHS, &EN_MONTHS_SHORT),
            Lang::Pt => (&PT_MONTHS, &PT_MONTHS_SHORT),
            Lang::Es => (&ES_MONTHS, &ES_MONTHS_SHORT),
            Lang::Fr => (&FR_MONTHS, &FR_MONTHS_SHORT),
            Lang::De => (&DE_MONTHS, &DE_MONTHS_SHORT),
            Lang::It => (&IT_MONTHS, &IT_MONTHS_SHORT),
        }
    }

    fn weekdays(&self) -> (&'static [&'static str; 7], &'static [&'static str; 7]) {
        match self.lang {
            Lang::En => (&EN_DAYS, &EN_DAYS_SHORT),
            Lang::Pt => (&PT_DAYS, &PT_DAYS_SHORT),
            Lang::Es => (&ES_DAYS, &ES_DAYS_SHORT),
            Lang::Fr => (&FR_DAYS, &FR_DAYS_SHORT),
            Lang::De => (&DE_DAYS, &DE_DAYS_SHORT),
            Lang::It => (&IT_DAYS, &IT_DAYS_SHORT),
        }
    }
}

const EN_MONTHS: [&str; 12] = [
    "January",
    "February",
    "March",
    "April",
    "May",
    "June",
    "July",
    "August",
    "September",
    "October",
    "November",
    "December",
];
const EN_MONTHS_SHORT: [&str; 12] = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
];
const PT_MONTHS: [&str; 12] = [
    "janeiro",
    "fevereiro",
    "março",
    "abril",
    "maio",
    "junho",
    "julho",
    "agosto",
    "setembro",
    "outubro",
    "novembro",
    "dezembro",
];
const PT_MONTHS_SHORT: [&str; 12] = [
    "jan", "fev", "mar", "abr", "mai", "jun", "jul", "ago", "set", "out", "nov", "dez",
];
const ES_MONTHS: [&str; 12] = [
    "enero",
    "febrero",
    "marzo",
    "abril",
    "mayo",
    "junio",
    "julio",
    "agosto",
    "septiembre",
    "octubre",
    "noviembre",
    "diciembre",
];
const ES_MONTHS_SHORT: [&str; 12] = [
    "ene", "feb", "mar", "abr", "may", "jun", "jul", "ago", "sep", "oct", "nov", "dic",
];
const FR_MONTHS: [&str; 12] = [
    "janvier",
    "février",
    "mars",
    "avril",
    "mai",
    "juin",
    "juillet",
    "août",
    "septembre",
    "octobre",
    "novembre",
    "décembre",
];
const FR_MONTHS_SHORT: [&str; 12] = [
    "janv.", "févr.", "mars", "avr.", "mai", "juin", "juil.", "août", "sept.", "oct.", "nov.",
    "déc.",
];
const DE_MONTHS: [&str; 12] = [
    "Januar",
    "Februar",
    "März",
    "April",
    "Mai",
    "Juni",
    "Juli",
    "August",
    "September",
    "Oktober",
    "November",
    "Dezember",
];
const DE_MONTHS_SHORT: [&str; 12] = [
    "Jan", "Feb", "Mrz", "Apr", "Mai", "Jun", "Jul", "Aug", "Sep", "Okt", "Nov", "Dez",
];
const IT_MONTHS: [&str; 12] = [
    "gennaio",
    "febbraio",
    "marzo",
    "aprile",
    "maggio",
    "giugno",
    "luglio",
    "agosto",
    "settembre",
    "ottobre",
    "novembre",
    "dicembre",
];
const IT_MONTHS_SHORT: [&str; 12] = [
    "gen", "feb", "mar", "apr", "mag", "giu", "lug", "ago", "set", "ott", "nov", "dic",
];

const EN_DAYS: [&str; 7] = [
    "Sunday",
    "Monday",
    "Tuesday",
    "Wednesday",
    "Thursday",
    "Friday",
    "Saturday",
];
const EN_DAYS_SHORT: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const PT_DAYS: [&str; 7] = [
    "domingo",
    "segunda-feira",
    "terça-feira",
    "quarta-feira",
    "quinta-feira",
    "sexta-feira",
    "sábado",
];
const PT_DAYS_SHORT: [&str; 7] = ["dom", "seg", "ter", "qua", "qui", "sex", "sáb"];
const ES_DAYS: [&str; 7] = [
    "domingo",
    "lunes",
    "martes",
    "miércoles",
    "jueves",
    "viernes",
    "sábado",
];
const ES_DAYS_SHORT: [&str; 7] = ["dom", "lun", "mar", "mié", "jue", "vie", "sáb"];
const FR_DAYS: [&str; 7] = [
    "dimanche", "lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi",
];
const FR_DAYS_SHORT: [&str; 7] = ["dim.", "lun.", "mar.", "mer.", "jeu.", "ven.", "sam."];
const DE_DAYS: [&str; 7] = [
    "Sonntag",
    "Montag",
    "Dienstag",
    "Mittwoch",
    "Donnerstag",
    "Freitag",
    "Samstag",
];
const DE_DAYS_SHORT: [&str; 7] = ["So", "Mo", "Di", "Mi", "Do", "Fr", "Sa"];
const IT_DAYS: [&str; 7] = [
    "domenica",
    "lunedì",
    "martedì",
    "mercoledì",
    "giovedì",
    "venerdì",
    "sabato",
];
const IT_DAYS_SHORT: [&str; 7] = ["dom", "lun", "mar", "mer", "gio", "ven", "sab"];

/// Text of a value in its number format, with the `[Color]` the format asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Formatted {
    pub text: String,
    /// `#RRGGBB` from a `[Color]` section, if any.
    pub color: Option<&'static str>,
}

/// Built-in codes (ECMA-376 §18.8.30). Ids 14 and 22 follow the locale's short date, as Excel
/// shows them.
fn builtin_code(id: u32, locale: &Locale) -> Option<String> {
    let code = match id {
        1 => "0",
        2 => "0.00",
        3 => "#,##0",
        4 => "#,##0.00",
        9 => "0%",
        10 => "0.00%",
        11 => "0.00E+00",
        14 => return Some(locale.short_date.to_string()),
        15 => "d-mmm-yy",
        16 => "d-mmm",
        17 => "mmm-yy",
        18 => "h:mm AM/PM",
        19 => "h:mm:ss AM/PM",
        20 => "h:mm",
        21 => "h:mm:ss",
        22 => return Some(format!("{} h:mm", locale.short_date)),
        37 => "#,##0 ;(#,##0)",
        38 => "#,##0 ;[Red](#,##0)",
        39 => "#,##0.00;(#,##0.00)",
        40 => "#,##0.00;[Red](#,##0.00)",
        45 => "mm:ss",
        47 => "mmss.0",
        48 => "##0.0E+0",
        49 => "@",
        _ => return None,
    };
    Some(code.to_string())
}

/// Format a cell's stored value for display. `None` means "show the stored value": General,
/// an unsupported format, or a value the format does not apply to.
pub fn format_cell(
    value: &CellValue,
    num_fmt_id: Option<u32>,
    code: Option<&str>,
    locale: &Locale,
) -> Option<Formatted> {
    let owned;
    let code = match code {
        Some(c) if !c.is_empty() => c,
        _ => {
            owned = builtin_code(num_fmt_id?, locale)?;
            owned.as_str()
        }
    };
    // Ids 14 and 22 are stored with their en-US code; Excel shows the system short date.
    let owned_builtin;
    let code = match num_fmt_id {
        Some(14) | Some(22) => {
            owned_builtin = builtin_code(num_fmt_id.unwrap_or(0), locale)?;
            owned_builtin.as_str()
        }
        _ => code,
    };
    if code.chars().count() > MAX_CODE_CHARS || code.eq_ignore_ascii_case("general") {
        return None;
    }
    let sections = split_sections(code);
    match value.kind {
        CellKind::Integer | CellKind::Float => {
            let x = value.float_val?;
            if !x.is_finite() {
                return None;
            }
            format_number(x, &sections, locale)
        }
        CellKind::Date | CellKind::DateTime => {
            let dt = parse_iso(&value.raw)?;
            let section = sections.first()?;
            let tokens = tokenize(section)?;
            if !tokens.iter().any(Token::is_date) {
                return None;
            }
            let loc = tokens.iter().find_map(Token::locale).unwrap_or(*locale);
            Some(Formatted {
                text: render_date(&tokens, &dt, &loc),
                color: tokens.iter().find_map(Token::color),
            })
        }
        CellKind::String => {
            let section = if sections.len() >= 4 {
                sections.get(3)?
            } else if sections.len() == 1 && sections[0].contains('@') {
                &sections[0]
            } else {
                return None;
            };
            let tokens = tokenize(section)?;
            if tokens.iter().any(|t| {
                !matches!(
                    t,
                    Token::Text | Token::Literal(_) | Token::Color(_) | Token::Locale(_)
                )
            }) {
                return None;
            }
            let mut out = String::new();
            for t in &tokens {
                let fits = match t {
                    Token::Text => push_bounded(&mut out, &value.raw),
                    Token::Literal(s) => push_bounded(&mut out, s),
                    _ => true,
                };
                if !fits {
                    break;
                }
            }
            Some(Formatted {
                text: out,
                color: tokens.iter().find_map(Token::color),
            })
        }
        _ => None,
    }
}

/// Split a code into sections at `;` outside quotes, brackets and escapes.
fn split_sections(code: &str) -> Vec<String> {
    let mut out = vec![String::new()];
    let mut chars = code.chars();
    let mut in_quote = false;
    let mut in_bracket = false;
    while let Some(ch) = chars.next() {
        let cur = out.last_mut().expect("non-empty");
        match ch {
            '"' if !in_bracket => {
                in_quote = !in_quote;
                cur.push(ch);
            }
            '\\' if !in_quote && !in_bracket => {
                cur.push(ch);
                if let Some(next) = chars.next() {
                    cur.push(next);
                }
            }
            '[' if !in_quote => {
                in_bracket = true;
                cur.push(ch);
            }
            ']' if !in_quote => {
                in_bracket = false;
                cur.push(ch);
            }
            ';' if !in_quote && !in_bracket => out.push(String::new()),
            _ => cur.push(ch),
        }
    }
    out
}

#[derive(Debug, Clone, PartialEq)]
enum Token {
    Literal(String),
    Color(&'static str),
    Locale(Locale),
    /// `0`, `#` or `?`.
    Digit(char),
    Point,
    /// `,` between digit placeholders (grouping) or after them (scaling by 1,000).
    Comma,
    Percent,
    /// `E+` (`true`) or `E-` (`false`).
    Exp(bool),
    Text,
    General,
    Year(usize),
    Month(usize),
    Minute(usize),
    Day(usize),
    Hour(usize),
    Second(usize),
    /// Fractional seconds, digit count.
    SubSecond(usize),
    AmPm(String),
}

impl Token {
    fn is_date(&self) -> bool {
        matches!(
            self,
            Token::Year(_)
                | Token::Month(_)
                | Token::Minute(_)
                | Token::Day(_)
                | Token::Hour(_)
                | Token::Second(_)
                | Token::AmPm(_)
        )
    }

    fn color(&self) -> Option<&'static str> {
        match self {
            Token::Color(c) => Some(c),
            _ => None,
        }
    }

    fn locale(&self) -> Option<Locale> {
        match self {
            Token::Locale(l) => Some(*l),
            _ => None,
        }
    }
}

fn named_color(name: &str) -> Option<&'static str> {
    Some(match name.to_ascii_lowercase().as_str() {
        "black" => "#000000",
        "blue" => "#0000FF",
        "cyan" => "#00FFFF",
        "green" => "#00FF00",
        "magenta" => "#FF00FF",
        "red" => "#FF0000",
        "white" => "#FFFFFF",
        "yellow" => "#FFFF00",
        _ => return None,
    })
}

/// Tokenize one section. `None` for constructs outside the supported subset.
fn tokenize(section: &str) -> Option<Vec<Token>> {
    let chars: Vec<char> = section.chars().collect();
    let mut out: Vec<Token> = Vec::new();
    let mut i = 0;
    let lit = |out: &mut Vec<Token>, s: &str| {
        if let Some(Token::Literal(prev)) = out.last_mut() {
            prev.push_str(s);
        } else {
            out.push(Token::Literal(s.to_string()));
        }
    };
    while i < chars.len() {
        let ch = chars[i];
        let lower = ch.to_ascii_lowercase();
        match ch {
            '"' => {
                let end = chars[i + 1..].iter().position(|&c| c == '"')? + i + 1;
                let s: String = chars[i + 1..end].iter().collect();
                lit(&mut out, &s);
                i = end + 1;
            }
            '\\' => {
                let next = chars.get(i + 1)?;
                lit(&mut out, &next.to_string());
                i += 2;
            }
            '_' => {
                // Space as wide as the next character.
                chars.get(i + 1)?;
                lit(&mut out, " ");
                i += 2;
            }
            '*' => {
                // Repeat fill to the cell width: dropped (the grid pads cells itself).
                chars.get(i + 1)?;
                i += 2;
            }
            '[' => {
                let end = chars[i + 1..].iter().position(|&c| c == ']')? + i + 1;
                let inner: String = chars[i + 1..end].iter().collect();
                if let Some(c) = named_color(&inner) {
                    out.push(Token::Color(c));
                } else if inner
                    .get(..5)
                    .is_some_and(|p| p.eq_ignore_ascii_case("color"))
                {
                    // [ColorN]: palette colors; keep the text, skip the color.
                } else {
                    // Conditions ([>100]) and elapsed time ([h], [mm]) are not supported.
                    let rest = inner.strip_prefix('$')?;
                    // [$sym-locale]: a currency symbol and/or a locale, as a hex LCID ("416")
                    // or a language tag ("en-US"). Calendar flags above 16 bits are ignored.
                    let (sym, tag) = match rest.split_once('-') {
                        Some((s, l)) => (s, Some(l)),
                        None => (rest, None),
                    };
                    if !sym.is_empty() {
                        lit(&mut out, sym);
                    }
                    if let Some(tag) = tag.filter(|t| !t.is_empty()) {
                        if let Ok(n) = u32::from_str_radix(tag, 16) {
                            let lcid = n & 0xFFFF;
                            // System formats ([$-F800] long date, [$-F400] time).
                            if lcid >= 0xF000 {
                                return None;
                            }
                            if let Some(loc) = Locale::from_lcid(lcid) {
                                out.push(Token::Locale(loc));
                            }
                        } else if tag.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
                            let lang = tag.split('-').next().unwrap_or("");
                            if matches!(lang, "en" | "pt" | "es" | "fr" | "de" | "it") {
                                out.push(Token::Locale(Locale::parse(tag)));
                            }
                        } else {
                            return None;
                        }
                    }
                }
                i = end + 1;
            }
            '0' | '#' | '?' => {
                out.push(Token::Digit(ch));
                i += 1;
            }
            '.' => {
                // `.0` right after seconds is fractional seconds.
                let after_seconds = matches!(
                    out.iter().rev().find(|t| !matches!(t, Token::Literal(_))),
                    Some(Token::Second(_))
                ) && matches!(out.last(), Some(Token::Second(_)));
                if after_seconds && chars.get(i + 1) == Some(&'0') {
                    let n = chars[i + 1..].iter().take_while(|&&c| c == '0').count();
                    out.push(Token::SubSecond(n));
                    i += 1 + n;
                } else {
                    out.push(Token::Point);
                    i += 1;
                }
            }
            ',' => {
                out.push(Token::Comma);
                i += 1;
            }
            '%' => {
                out.push(Token::Percent);
                lit(&mut out, "");
                i += 1;
            }
            '@' => {
                out.push(Token::Text);
                i += 1;
            }
            'E' | 'e' if matches!(chars.get(i + 1), Some('+') | Some('-')) => {
                out.push(Token::Exp(chars[i + 1] == '+'));
                i += 2;
            }
            '/' => {
                // A slash between digit placeholders is a fraction; elsewhere a literal.
                let prev_digit = matches!(out.last(), Some(Token::Digit(_)));
                let next_digit = matches!(chars.get(i + 1), Some('0' | '#' | '?'));
                if prev_digit && next_digit {
                    return None;
                }
                lit(&mut out, "/");
                i += 1;
            }
            _ if lower == 'g' && starts_with_ci(&chars[i..], "general") => {
                out.push(Token::General);
                i += 7;
            }
            _ if lower == 'a' && starts_with_ci(&chars[i..], "am/pm") => {
                out.push(Token::AmPm(chars[i..i + 5].iter().collect()));
                i += 5;
            }
            _ if lower == 'a' && starts_with_ci(&chars[i..], "a/p") => {
                out.push(Token::AmPm(chars[i..i + 3].iter().collect()));
                i += 3;
            }
            _ if matches!(lower, 'y' | 'm' | 'd' | 'h' | 's') => {
                let n = chars[i..]
                    .iter()
                    .take_while(|c| c.to_ascii_lowercase() == lower)
                    .count();
                out.push(match lower {
                    'y' => Token::Year(n),
                    'm' => Token::Month(n),
                    'd' => Token::Day(n),
                    'h' => Token::Hour(n),
                    _ => Token::Second(n),
                });
                i += n;
            }
            'b' | 'B' | 'g' | 'G' | 'e' | 'E' | 'n' | 'N' => {
                // Buddhist years, eras and other calendar codes.
                return None;
            }
            _ => {
                lit(&mut out, &ch.to_string());
                i += 1;
            }
        }
    }
    // `m` is minutes right after an hour or right before a second.
    let date_idx: Vec<usize> = (0..out.len()).filter(|&k| out[k].is_date()).collect();
    for (pos, &k) in date_idx.iter().enumerate() {
        if let Token::Month(n) = out[k] {
            if n > 2 {
                continue;
            }
            let prev_hour = pos > 0 && matches!(out[date_idx[pos - 1]], Token::Hour(_));
            let next_second = date_idx
                .get(pos + 1)
                .is_some_and(|&j| matches!(out[j], Token::Second(_)));
            if prev_hour || next_second {
                out[k] = Token::Minute(n);
            }
        }
    }
    Some(out)
}

fn starts_with_ci(chars: &[char], word: &str) -> bool {
    let w: Vec<char> = word.chars().collect();
    chars.len() >= w.len()
        && chars
            .iter()
            .zip(w.iter())
            .all(|(a, b)| a.to_ascii_lowercase() == *b)
}

fn format_number(x: f64, sections: &[String], locale: &Locale) -> Option<Formatted> {
    // Numeric sections exclude a text section (one containing `@`).
    let numeric: Vec<&String> = sections.iter().filter(|s| !s.contains('@')).collect();
    let (section, value, auto_minus) = match numeric.len() {
        0 => return None,
        1 => (numeric[0], x, true),
        2 => {
            if x < 0.0 {
                (numeric[1], -x, false)
            } else {
                (numeric[0], x, false)
            }
        }
        _ => {
            if x > 0.0 {
                (numeric[0], x, false)
            } else if x < 0.0 {
                (numeric[1], -x, false)
            } else {
                (numeric[2], x, false)
            }
        }
    };
    let tokens = tokenize(section)?;
    let loc = tokens.iter().find_map(Token::locale).unwrap_or(*locale);
    let color = tokens.iter().find_map(Token::color);
    if tokens.iter().any(Token::is_date) {
        return None; // a date code on a plain number: calamine would have made it a date
    }
    let text = render_number(value, &tokens, &loc, auto_minus)?;
    Some(Formatted { text, color })
}

fn render_number(x: f64, tokens: &[Token], loc: &Locale, auto_minus: bool) -> Option<String> {
    if tokens.iter().any(|t| matches!(t, Token::General)) {
        // `General` inside a section ("General;-General"): the shortest round-trip text.
        let mut out = String::new();
        for t in tokens {
            match t {
                Token::General => {
                    let v = if auto_minus { x } else { x.abs() };
                    out.push_str(&localize(&general(v), loc));
                }
                Token::Literal(s) => out.push_str(s),
                Token::Color(_) | Token::Locale(_) => {}
                _ => return None,
            }
        }
        return Some(out);
    }

    let first_digit = tokens.iter().position(|t| matches!(t, Token::Digit(_)));
    let Some(first_digit) = first_digit else {
        // Only literals ("-" for zero, "n/a"): show them as they are.
        let mut out = String::new();
        if auto_minus && x < 0.0 {
            out.push('-');
        }
        for t in tokens {
            match t {
                Token::Literal(s) => out.push_str(s),
                Token::Percent => out.push('%'),
                Token::Color(_) | Token::Locale(_) => {}
                _ => return None,
            }
        }
        return Some(out);
    };
    let last_digit = tokens
        .iter()
        .rposition(|t| matches!(t, Token::Digit(_)))
        .unwrap_or(first_digit);
    let exp_at = tokens.iter().position(|t| matches!(t, Token::Exp(_)));
    if exp_at.is_some_and(|e| e < first_digit) {
        return None; // an exponent with no mantissa before it
    }
    let mantissa_end = exp_at.unwrap_or(last_digit + 1);
    let point_at = tokens[first_digit..mantissa_end]
        .iter()
        .position(|t| matches!(t, Token::Point))
        .map(|p| p + first_digit);

    // Integer and fraction placeholders of the mantissa.
    let int_range = first_digit..point_at.unwrap_or(mantissa_end);
    let frac_range = point_at.map(|p| p + 1..mantissa_end);
    let int_places: Vec<char> = tokens[int_range.clone()]
        .iter()
        .filter_map(|t| match t {
            Token::Digit(c) => Some(*c),
            _ => None,
        })
        .collect();
    let frac_places: Vec<char> = frac_range
        .clone()
        .map(|r| {
            tokens[r]
                .iter()
                .filter_map(|t| match t {
                    Token::Digit(c) => Some(*c),
                    _ => None,
                })
                .collect()
        })
        .unwrap_or_default();

    // Commas: between integer placeholders they group; right after the last integer
    // placeholder (or the last digit when there is no point) each one divides by 1,000.
    let mut grouping = false;
    let mut scale = 0i32;
    {
        let scan_end = point_at.unwrap_or(mantissa_end);
        let mut k = first_digit;
        while k < scan_end {
            if matches!(tokens[k], Token::Comma) {
                let digit_after = tokens[k + 1..scan_end]
                    .iter()
                    .any(|t| matches!(t, Token::Digit(_)));
                if digit_after {
                    grouping = true;
                } else {
                    scale += 1;
                }
            }
            k += 1;
        }
        // Commas just after the mantissa scale too ("0.0,," → millions).
        let mut k = mantissa_end;
        while k < tokens.len() && exp_at.is_none() && matches!(tokens[k], Token::Comma) {
            scale += 1;
            k += 1;
        }
    }
    let percents = tokens
        .iter()
        .filter(|t| matches!(t, Token::Percent))
        .count() as i32;
    let mut v = x * 10f64.powi(2 * percents) / 1000f64.powi(scale);
    let negative = v < 0.0;
    v = v.abs();

    // Scientific: mantissa and exponent.
    let mut exp_text = String::new();
    if let Some(e) = exp_at {
        let Token::Exp(plus) = tokens[e] else {
            unreachable!()
        };
        let exp_places = tokens[e + 1..]
            .iter()
            .take_while(|t| matches!(t, Token::Digit(_)))
            .count();
        let step = if int_places.len() > 1 && int_places.contains(&'#') {
            int_places.len() as i32
        } else {
            1
        };
        let mut exp = if v == 0.0 {
            0
        } else {
            v.log10().floor() as i32
        };
        exp -= exp.rem_euclid(step);
        let mut mant = v / 10f64.powi(exp);
        let rounded = round_half_away(mant, frac_places.len());
        if rounded >= 10f64.powi(step) {
            exp += step;
            mant = v / 10f64.powi(exp);
        }
        v = mant;
        let sign = if exp < 0 {
            "-"
        } else if plus {
            "+"
        } else {
            ""
        };
        exp_text = format!("E{sign}{:0width$}", exp.abs(), width = exp_places.max(1));
    }

    // Digits after rounding.
    let decimals = frac_places.len();
    let rounded = round_half_away(v, decimals);
    let fixed = format!("{rounded:.decimals$}");
    let (int_digits, frac_digits) = match fixed.split_once('.') {
        Some((a, b)) => (a.to_string(), b.to_string()),
        None => (fixed, String::new()),
    };
    let int_digits = if int_digits == "0" {
        String::new()
    } else {
        int_digits
    };

    // Fill integer placeholders right to left; extra digits go to the leftmost one.
    let int_tokens = &tokens[int_range.clone()];
    let mut int_out: Vec<String> = Vec::new();
    let mut digits: Vec<char> = int_digits.chars().collect();
    let placeholder_count = int_places.len();
    let mut seen = 0;
    for t in int_tokens.iter().rev() {
        match t {
            Token::Digit(p) => {
                seen += 1;
                let piece = if seen == placeholder_count {
                    let rest: String = digits.iter().collect();
                    digits.clear();
                    if rest.is_empty() {
                        placeholder_empty(*p)
                    } else {
                        rest
                    }
                } else if let Some(d) = digits.pop() {
                    d.to_string()
                } else {
                    placeholder_empty(*p)
                };
                int_out.push(piece);
            }
            Token::Literal(s) => int_out.push(s.clone()),
            Token::Comma => {}
            _ => {}
        }
    }
    int_out.reverse();
    let mut int_text: String = int_out.concat();
    if grouping {
        int_text = group_digits(&int_text, loc.group);
    }

    // Fraction placeholders: trailing zeros vanish for `#` and become spaces for `?`.
    let mut frac_text = String::new();
    if let Some(r) = frac_range.clone() {
        let fd: Vec<char> = frac_digits.chars().collect();
        let mut k = 0;
        let mut pieces: Vec<(char, Option<char>)> = Vec::new();
        for t in &tokens[r] {
            if let Token::Digit(p) = t {
                pieces.push((*p, fd.get(k).copied()));
                k += 1;
            }
        }
        // Trim trailing zeros where the placeholder allows it.
        let mut keep = pieces.len();
        while keep > 0 {
            let (p, d) = pieces[keep - 1];
            if p != '0' && d == Some('0') {
                keep -= 1;
            } else {
                break;
            }
        }
        for (idx, (p, d)) in pieces.iter().enumerate() {
            if idx < keep {
                frac_text.push(d.unwrap_or('0'));
            } else if *p == '?' {
                frac_text.push(' ');
            }
        }
    }

    // Assemble in token order: literals before the number, the number, literals after it.
    let mut out = String::new();
    let show_minus = auto_minus && negative && (rounded != 0.0 || !int_text.is_empty());
    let mut number_written = false;
    let mut k = 0;
    while k < tokens.len() {
        let in_number = k >= first_digit && k < mantissa_end;
        if in_number {
            if !number_written {
                if show_minus {
                    out.push('-');
                }
                out.push_str(&int_text);
                if point_at.is_some() {
                    out.push(loc.decimal);
                    out.push_str(&frac_text);
                }
                number_written = true;
            }
            k += 1;
            continue;
        }
        match &tokens[k] {
            Token::Literal(s) => out.push_str(s),
            Token::Percent => out.push('%'),
            Token::Exp(_) => {
                out.push_str(&exp_text);
                // Skip the exponent's own digit placeholders.
                k += 1;
                while k < tokens.len() && matches!(tokens[k], Token::Digit(_)) {
                    k += 1;
                }
                continue;
            }
            Token::Comma | Token::Color(_) | Token::Locale(_) => {}
            Token::Point => out.push(loc.decimal),
            Token::Digit(_) => {}
            _ => return None,
        }
        k += 1;
    }
    Some(out)
}

fn placeholder_empty(p: char) -> String {
    match p {
        '0' => "0".to_string(),
        '?' => " ".to_string(),
        _ => String::new(),
    }
}

/// Insert grouping separators into the digit run of `s` (literals inside are left alone).
fn group_digits(s: &str, sep: char) -> String {
    let digits: Vec<char> = s.chars().collect();
    let first = digits.iter().position(|c| c.is_ascii_digit());
    let last = digits.iter().rposition(|c| c.is_ascii_digit());
    let (Some(first), Some(last)) = (first, last) else {
        return s.to_string();
    };
    if !digits[first..=last].iter().all(|c| c.is_ascii_digit()) {
        return s.to_string();
    }
    let run: Vec<char> = digits[first..=last].to_vec();
    let mut grouped = String::new();
    for (i, d) in run.iter().enumerate() {
        if i > 0 && (run.len() - i).is_multiple_of(3) {
            grouped.push(sep);
        }
        grouped.push(*d);
    }
    let head: String = digits[..first].iter().collect();
    let tail: String = digits[last + 1..].iter().collect();
    format!("{head}{grouped}{tail}")
}

fn round_half_away(v: f64, decimals: usize) -> f64 {
    let decimals = decimals.min(15) as i32;
    let m = 10f64.powi(decimals);
    // Nudge by a relative epsilon so 1.005 rounds like Excel shows it.
    let scaled = v * m;
    let nudged = scaled + scaled.signum() * scaled.abs() * 1e-12;
    nudged.round() / m
}

/// Shortest decimal text for General inside a section (up to 11 significant characters).
fn general(v: f64) -> String {
    if v == v.trunc() && v.abs() < 1e11 {
        return format!("{v:.0}");
    }
    let mut s = format!("{:.10}", v);
    if s.contains('.') {
        while s.ends_with('0') {
            s.pop();
        }
        if s.ends_with('.') {
            s.pop();
        }
    }
    s
}

fn localize(s: &str, loc: &Locale) -> String {
    if loc.decimal == '.' {
        return s.to_string();
    }
    s.replace('.', &loc.decimal.to_string())
}

/// Date and time parts of an ISO value (`2026-06-21`, `2026-06-21 10:30:00[.5]`,
/// `2026-06-21T10:30:00`).
#[derive(Debug, Clone, Copy, PartialEq)]
struct DateParts {
    year: i32,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    second: f64,
}

fn parse_iso(raw: &str) -> Option<DateParts> {
    let raw = raw.trim();
    let (date, time) = match raw.find([' ', 'T']) {
        Some(i) => (&raw[..i], Some(&raw[i + 1..])),
        None => (raw, None),
    };
    let mut d = date.split('-');
    let year: i32 = d.next()?.parse().ok()?;
    let month: u32 = d.next()?.parse().ok()?;
    let day: u32 = d.next()?.parse().ok()?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    let (mut hour, mut minute, mut second) = (0, 0, 0.0);
    if let Some(t) = time {
        let t = t.trim_end_matches('Z');
        let mut parts = t.split(':');
        hour = parts.next()?.parse().ok()?;
        minute = parts.next().unwrap_or("0").parse().ok()?;
        second = parts.next().unwrap_or("0").parse().ok()?;
        if hour > 23 || minute > 59 || !(0.0..61.0).contains(&second) {
            return None;
        }
    }
    Some(DateParts {
        year,
        month,
        day,
        hour,
        minute,
        second,
    })
}

/// Day of the week, 0 = Sunday (Sakamoto's method).
fn weekday(year: i32, month: u32, day: u32) -> usize {
    const T: [i32; 12] = [0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4];
    let y = if month < 3 { year - 1 } else { year };
    let w = (y + y / 4 - y / 100 + y / 400 + T[(month - 1) as usize] + day as i32).rem_euclid(7);
    w as usize
}

fn render_date(tokens: &[Token], dt: &DateParts, loc: &Locale) -> String {
    let twelve = tokens.iter().any(|t| matches!(t, Token::AmPm(_)));
    // Round seconds to the precision shown.
    let sub = tokens
        .iter()
        .find_map(|t| match t {
            Token::SubSecond(n) => Some(*n),
            _ => None,
        })
        .unwrap_or(0);
    let shown_seconds = round_half_away(dt.second, sub);
    let (months, months_short) = loc.months();
    let (days, days_short) = loc.weekdays();
    let mut out = String::new();
    for t in tokens {
        match t {
            Token::Literal(s) => out.push_str(s),
            Token::Year(n) => {
                if *n <= 2 {
                    out.push_str(&format!("{:02}", dt.year.rem_euclid(100)));
                } else {
                    out.push_str(&format!("{:04}", dt.year));
                }
            }
            Token::Month(n) => {
                let m = dt.month as usize - 1;
                match n {
                    1 => out.push_str(&dt.month.to_string()),
                    2 => out.push_str(&format!("{:02}", dt.month)),
                    3 => out.push_str(months_short[m]),
                    5 => out.push_str(&months[m].chars().take(1).collect::<String>()),
                    _ => out.push_str(months[m]),
                }
            }
            Token::Day(n) => {
                let w = weekday(dt.year, dt.month, dt.day);
                match n {
                    1 => out.push_str(&dt.day.to_string()),
                    2 => out.push_str(&format!("{:02}", dt.day)),
                    3 => out.push_str(days_short[w]),
                    _ => out.push_str(days[w]),
                }
            }
            Token::Hour(n) => {
                let h = if twelve {
                    match dt.hour % 12 {
                        0 => 12,
                        h => h,
                    }
                } else {
                    dt.hour
                };
                if *n >= 2 {
                    out.push_str(&format!("{h:02}"));
                } else {
                    out.push_str(&h.to_string());
                }
            }
            Token::Minute(n) => {
                if *n >= 2 {
                    out.push_str(&format!("{:02}", dt.minute));
                } else {
                    out.push_str(&dt.minute.to_string());
                }
            }
            Token::Second(n) => {
                let s = shown_seconds.trunc() as u32;
                if *n >= 2 {
                    out.push_str(&format!("{s:02}"));
                } else {
                    out.push_str(&s.to_string());
                }
            }
            Token::SubSecond(n) => {
                let frac = shown_seconds.fract();
                let digits = format!("{frac:.n$}", n = *n);
                out.push(loc.decimal);
                out.push_str(digits.split_once('.').map(|(_, f)| f).unwrap_or(""));
            }
            Token::AmPm(tok) => {
                let pm = dt.hour >= 12;
                let s = if tok.len() == 3 {
                    // A/P keeps the case of the letter written.
                    let c = if pm {
                        tok.chars().nth(2).unwrap_or('P')
                    } else {
                        tok.chars().next().unwrap_or('A')
                    };
                    c.to_string()
                } else if tok.starts_with('a') {
                    if pm { "pm" } else { "am" }.to_string()
                } else {
                    if pm { "PM" } else { "AM" }.to_string()
                };
                out.push_str(&s);
            }
            // In a date code `.` and `,` are plain separators ("dd.mm.yyyy").
            Token::Point => out.push('.'),
            Token::Comma => out.push(','),
            Token::Percent => out.push('%'),
            Token::Digit(c) => out.push(*c),
            _ => {}
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn num(x: f64) -> CellValue {
        CellValue::float(x.to_string(), x)
    }

    fn f(x: f64, code: &str) -> Option<String> {
        format_cell(&num(x), Some(164), Some(code), &Locale::EN_US).map(|f| f.text)
    }

    fn fl(x: f64, code: &str, loc: &str) -> Option<String> {
        format_cell(&num(x), Some(164), Some(code), &Locale::parse(loc)).map(|f| f.text)
    }

    fn date(raw: &str, code: &str, loc: &str) -> Option<String> {
        let v = if raw.len() == 10 {
            CellValue::date(raw.to_string())
        } else {
            CellValue::datetime(raw.to_string())
        };
        format_cell(&v, Some(164), Some(code), &Locale::parse(loc)).map(|f| f.text)
    }

    #[test]
    fn digit_patterns_and_rounding() {
        assert_eq!(f(1234.5, "0").as_deref(), Some("1235"));
        assert_eq!(f(1234.5, "0.00").as_deref(), Some("1234.50"));
        assert_eq!(f(1234567.891, "#,##0").as_deref(), Some("1,234,568"));
        assert_eq!(
            f(-1234567.891, "#,##0.00").as_deref(),
            Some("-1,234,567.89")
        );
        assert_eq!(f(0.5, "#.00").as_deref(), Some(".50"));
        assert_eq!(f(0.0, "0.00").as_deref(), Some("0.00"));
        assert_eq!(f(1.005, "0.00").as_deref(), Some("1.01"));
        assert_eq!(f(2.5, "0").as_deref(), Some("3"), "half away from zero");
        assert_eq!(f(-2.5, "0").as_deref(), Some("-3"));
        assert_eq!(f(1.5, "0.0#").as_deref(), Some("1.5"));
        assert_eq!(f(1.5, "0.0?").as_deref(), Some("1.5 "));
        assert_eq!(f(5.0, "000").as_deref(), Some("005"));
        assert_eq!(
            f(1234567.0, "#,##0,").as_deref(),
            Some("1,235"),
            "scaled by 1,000"
        );
        assert_eq!(
            f(1234567.0, "0.0,,").as_deref(),
            Some("1.2"),
            "scaled by 1,000,000"
        );
        assert_eq!(f(5551234.0, "000-0000").as_deref(), Some("555-1234"));
    }

    #[test]
    fn percent_scientific_and_sections() {
        assert_eq!(f(0.256, "0%").as_deref(), Some("26%"));
        assert_eq!(f(0.256, "0.00%").as_deref(), Some("25.60%"));
        assert_eq!(f(12345.678, "0.00E+00").as_deref(), Some("1.23E+04"));
        assert_eq!(f(0.00012, "0.00E+00").as_deref(), Some("1.20E-04"));
        assert_eq!(f(9.999, "0.00E+00").as_deref(), Some("1.00E+01"));
        assert_eq!(f(12345.0, "##0.0E+0").as_deref(), Some("12.3E+3"));
        let rs = "\"R$\" #,##0.00;-\"R$\" #,##0.00;\"-\"";
        assert_eq!(f(1234.5, rs).as_deref(), Some("R$ 1,234.50"));
        assert_eq!(f(-1234.5, rs).as_deref(), Some("-R$ 1,234.50"));
        assert_eq!(f(0.0, rs).as_deref(), Some("-"));
        assert_eq!(f(-5.0, "0;(0)").as_deref(), Some("(5)"));
        assert_eq!(f(3.0, "General;-General").as_deref(), Some("3"));
        let red = format_cell(
            &num(-42.1),
            Some(164),
            Some("\"R$\" #,##0.00;[Red]-\"R$\" #,##0.00"),
            &Locale::EN_US,
        )
        .expect("supported");
        assert_eq!(red.text, "-R$ 42.10");
        assert_eq!(red.color, Some("#FF0000"));
        assert_eq!(f(1.0, "_(* #,##0_)").as_deref(), Some(" 1 "));
    }

    #[test]
    fn separators_follow_the_locale() {
        let rs = "\"R$\" #,##0.00;-\"R$\" #,##0.00;\"-\"";
        assert_eq!(
            fl(1234.5, rs, "pt_BR.UTF-8").as_deref(),
            Some("R$ 1.234,50")
        );
        assert_eq!(fl(1234.5, "#,##0.00", "de_DE").as_deref(), Some("1.234,50"));
        assert_eq!(fl(0.256, "0.0%", "es").as_deref(), Some("25,6%"));
        assert_eq!(
            fl(1234.5, "#,##0.00", "fr_FR").as_deref(),
            Some("1\u{202F}234,50")
        );
        // A locale tag in the code wins over the viewer's locale.
        assert_eq!(
            fl(1234.5, "[$R$-416] #,##0.00", "en_US").as_deref(),
            Some("R$ 1.234,50")
        );
    }

    #[test]
    fn dates_and_times() {
        let d = "2026-08-15";
        assert_eq!(
            date(d, "dd/mm/yyyy", "en_US").as_deref(),
            Some("15/08/2026")
        );
        assert_eq!(date(d, "mmm/yy", "en_US").as_deref(), Some("Aug/26"));
        assert_eq!(date(d, "mmm/yy", "pt_BR").as_deref(), Some("ago/26"));
        assert_eq!(date(d, "yyyy-mm-dd", "C").as_deref(), Some("2026-08-15"));
        assert_eq!(
            date(d, "dddd, d mmmm", "en_US").as_deref(),
            Some("Saturday, 15 August")
        );
        assert_eq!(
            date(d, "dddd, d \"de\" mmmm", "pt_BR").as_deref(),
            Some("sábado, 15 de agosto")
        );
        assert_eq!(date(d, "mmmmm", "en").as_deref(), Some("A"));
        assert_eq!(date(d, "[$-416]mmm/yy", "en_US").as_deref(), Some("ago/26"));
        assert_eq!(
            date(d, "[$-pt-BR]mmm/yy", "en_US").as_deref(),
            Some("ago/26")
        );
        assert_eq!(
            date(d, "[$-10416]mmm/yy", "en_US").as_deref(),
            Some("ago/26")
        );
        assert_eq!(
            date(d, "dd.mm.yyyy", "pt_BR").as_deref(),
            Some("15.08.2026")
        );
        let t = "1899-12-30 18:00:00";
        assert_eq!(date(t, "h:mm AM/PM", "en").as_deref(), Some("6:00 PM"));
        assert_eq!(date(t, "hh:mm", "en").as_deref(), Some("18:00"));
        assert_eq!(
            date("1899-12-30 12:30:00", "hh:mm:ss", "en").as_deref(),
            Some("12:30:00")
        );
        assert_eq!(
            date("2026-08-15 00:05:07.25", "mm:ss.0", "en").as_deref(),
            Some("05:07.3")
        );
        assert_eq!(
            date("2026-08-15 09:05:00", "h:m a/p", "en").as_deref(),
            Some("9:5 a")
        );
    }

    #[test]
    fn builtin_ids_and_locale_short_date() {
        let v = CellValue::date("2026-08-15".into());
        let en = format_cell(&v, Some(14), Some("mm-dd-yy"), &Locale::EN_US).unwrap();
        assert_eq!(en.text, "8/15/2026");
        let pt = format_cell(&v, Some(14), None, &Locale::parse("pt_BR")).unwrap();
        assert_eq!(pt.text, "15/08/2026");
        let de = format_cell(&v, Some(14), None, &Locale::parse("de_DE")).unwrap();
        assert_eq!(de.text, "15.08.2026");
        let dt = CellValue::datetime("2026-08-15 12:00:00".into());
        let g = format_cell(&dt, Some(22), None, &Locale::EN_US).unwrap();
        assert_eq!(g.text, "8/15/2026 12:00");
        assert_eq!(
            format_cell(&num(1234.5), Some(4), None, &Locale::EN_US)
                .unwrap()
                .text,
            "1,234.50"
        );
        assert_eq!(format_cell(&num(1.0), Some(0), None, &Locale::EN_US), None);
        assert_eq!(format_cell(&num(1.0), None, None, &Locale::EN_US), None);
    }

    #[test]
    fn text_sections() {
        let s = CellValue::string("abc".into());
        let one = format_cell(&s, Some(49), None, &Locale::EN_US).unwrap();
        assert_eq!(one.text, "abc");
        let four = format_cell(&s, Some(164), Some("0;-0;0;\"<\"@\">\""), &Locale::EN_US).unwrap();
        assert_eq!(four.text, "<abc>");
        assert_eq!(format_cell(&s, Some(2), None, &Locale::EN_US), None);
    }

    #[test]
    fn unsupported_codes_fall_back() {
        assert_eq!(f(150.0, "[>100]0;0"), None, "conditions");
        assert_eq!(f(1.5, "# ?/?"), None, "fractions");
        let t = CellValue::datetime("1900-01-01 12:00:00".into());
        assert_eq!(
            format_cell(&t, Some(46), Some("[h]:mm:ss"), &Locale::EN_US),
            None,
            "elapsed time"
        );
        assert_eq!(
            date("2026-08-15", "[$-F800]dddd, mmmm dd, yyyy", "en"),
            None,
            "system long date"
        );
        assert_eq!(f(1.0, "\"unterminated"), None);
        assert_eq!(
            format_cell(
                &CellValue::boolean("true".into(), true),
                Some(2),
                None,
                &Locale::EN_US
            ),
            None
        );
    }

    #[test]
    fn hostile_codes_stay_bounded() {
        let long = "0".repeat(300);
        assert_eq!(f(1.0, &long), None, "over-long codes are refused");
        let many = "0.".to_string() + &"0".repeat(200);
        let out = f(1.0, &many).unwrap_or_default();
        assert!(out.len() < 260);
        assert_eq!(f(1e308, "#,##0").map(|s| s.len() < 500), Some(true));
        assert_eq!(f(1.0, "[$-FFFFFFFF]0"), None);
        // Brackets with multi-byte text never split a character.
        assert_eq!(f(1.0, "[€€]0"), None);
        assert_eq!(f(1.0, "[Colo€]0"), None);
        assert_eq!(f(1.0, "[$€-2]0").as_deref(), Some("€1"));
        // A text section repeating a long string stops at the output bound.
        let long = CellValue::string("é".repeat(20_000));
        let code = "@".repeat(250);
        let out = format_cell(&long, Some(164), Some(&code), &Locale::EN_US).unwrap();
        assert!(out.text.len() <= MAX_OUTPUT_BYTES, "{}", out.text.len());
        assert!(
            out.text.chars().all(|c| c == 'é'),
            "cut at a character boundary"
        );
    }

    #[test]
    fn random_codes_never_panic() {
        const ALPHABET: &[&str] = &[
            "0", "#", "?", ".", ",", "%", "E+", "E-", "e", "\"", "\\", "_", "*", "[", "]", "$",
            "-", "@", ";", "/", "y", "m", "d", "h", "s", "AM/PM", "a/p", "General", "Red", "€",
            "数", " ", "[$-416]", "[h]", "[>1]", ":",
        ];
        let mut seed: u64 = 0x5eed;
        let mut next = || {
            seed = seed
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            (seed >> 33) as usize
        };
        let values = [
            CellValue::float("1234.5".into(), 1234.5),
            CellValue::float("-0.004".into(), -0.004),
            CellValue::float("0".into(), 0.0),
            CellValue::float("1e300".into(), 1e300),
            CellValue::date("2026-02-29".into()),
            CellValue::datetime("1899-12-31 23:59:59.999".into()),
            CellValue::string("txt".into()),
        ];
        for _ in 0..20_000 {
            let len = next() % 12;
            let code: String = (0..len)
                .map(|_| ALPHABET[next() % ALPHABET.len()])
                .collect();
            for v in &values {
                if let Some(out) = format_cell(v, Some(164), Some(&code), &Locale::parse("pt_BR")) {
                    assert!(out.text.len() < 4096, "bounded output for {code:?}");
                }
            }
        }
    }

    #[test]
    fn locale_parsing() {
        assert_eq!(Locale::parse("pt_BR.UTF-8").lang, Lang::Pt);
        assert_eq!(Locale::parse("de-DE").lang, Lang::De);
        assert_eq!(Locale::parse("C").lang, Lang::En);
        assert_eq!(Locale::parse("").lang, Lang::En);
        assert_eq!(Locale::parse("ja_JP").lang, Lang::En);
        assert_eq!(Locale::parse("en_GB").short_date, "dd/mm/yyyy");
        assert_eq!(Locale::from_lcid(0x416).map(|l| l.lang), Some(Lang::Pt));
        assert_eq!(Locale::from_lcid(0x411), None);
    }
}
