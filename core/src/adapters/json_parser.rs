use std::collections::HashSet;

use crate::errors::{Result, SpecioError};
use crate::models::tree::{JsonNode, JsonNodeKind, TreeDocument};
use crate::models::Diagnostic;
use crate::sessions::cancel::CancelToken;
use crate::sources::DataSource;

pub const MAX_JSON_DEPTH: usize = 128;
pub const MAX_JSON_NODES: usize = 2_000_000;
pub const MAX_JSON_DOC_BYTES: u64 = 128 * 1024 * 1024; // 128 MiB safety cap for full-tree JSON
const MAX_JS_SAFE_INT: i64 = 9_007_199_254_740_991; // 2^53 - 1
const UTF8_BOM: &[u8] = b"\xef\xbb\xbf";

/// Parse a complete JSON document into an arena-allocated `TreeDocument`,
/// preserving key order, exact source lines/offsets, duplicate keys, and arbitrary-precision numbers.
pub fn parse_json_document(
    source: DataSource,
    root_label: String,
    cancel: &CancelToken,
) -> Result<TreeDocument> {
    if source.size_bytes() > MAX_JSON_DOC_BYTES {
        return Err(SpecioError::ResourceLimit(format!(
            "JSON document ({} bytes) exceeds in-memory tree limit ({} bytes); open in Raw view or convert to JSONL",
            source.size_bytes(),
            MAX_JSON_DOC_BYTES
        )));
    }

    let mut reader = source.open_reader()?;
    let mut bytes = Vec::with_capacity(source.size_bytes().min(1024 * 1024) as usize);
    std::io::Read::read_to_end(&mut reader, &mut bytes)
        .map_err(|e| SpecioError::from_io(e, source.name()))?;

    let start_offset = if bytes.starts_with(UTF8_BOM) { 3 } else { 0 };
    let slice = &bytes[start_offset..];

    let parsed = parse_json_slice(slice, start_offset as u64, 1, cancel)?;

    Ok(TreeDocument {
        source,
        root_label,
        nodes: parsed.nodes,
        max_depth: parsed.max_depth,
        duplicate_key_count: parsed.duplicate_key_count,
        precision_warning_count: parsed.precision_warning_count,
        diagnostics: parsed.diagnostics,
    })
}

pub struct ParsedTreeArena {
    pub nodes: Vec<JsonNode>,
    pub max_depth: usize,
    pub duplicate_key_count: usize,
    pub precision_warning_count: usize,
    pub diagnostics: Vec<Diagnostic>,
}

/// Parse a single RFC 8259 JSON value from `slice` with exact source offsets (`base_byte`, `base_line`).
/// Used by both full `.json` documents and individual `.jsonl` records.
pub fn parse_json_slice(
    slice: &[u8],
    base_byte: u64,
    base_line: u64,
    cancel: &CancelToken,
) -> Result<ParsedTreeArena> {
    let mut parser = Parser {
        src: slice,
        pos: 0,
        line: base_line,
        base_byte,
        nodes: Vec::with_capacity(64),
        max_depth: 0,
        duplicate_key_count: 0,
        precision_warning_count: 0,
        diagnostics: Vec::new(),
        cancel,
    };

    parser.skip_ws();
    if parser.pos >= parser.src.len() {
        return Err(SpecioError::ParseError(format!(
            "empty JSON input at line {}",
            parser.line
        )));
    }

    parser.parse_value(None, None, 0, false, 0)?;
    parser.skip_ws();
    if parser.pos < parser.src.len() {
        return Err(SpecioError::ParseError(format!(
            "unexpected trailing token at line {}, byte {}",
            parser.line,
            parser.base_byte + parser.pos as u64
        )));
    }

    if parser.duplicate_key_count > 0 {
        parser.diagnostics.push(Diagnostic {
            level: "warn".to_string(),
            message: format!(
                "Detected {} duplicate object key(s); all entries are preserved in source order",
                parser.duplicate_key_count
            ),
            line: None,
        });
    }
    if parser.precision_warning_count > 0 {
        parser.diagnostics.push(Diagnostic {
            level: "info".to_string(),
            message: format!(
                "Preserved {} large integer(s) (> 2^53 or > i64) as exact raw text to avoid precision loss",
                parser.precision_warning_count
            ),
            line: None,
        });
    }

    Ok(ParsedTreeArena {
        nodes: parser.nodes,
        max_depth: parser.max_depth,
        duplicate_key_count: parser.duplicate_key_count,
        precision_warning_count: parser.precision_warning_count,
        diagnostics: parser.diagnostics,
    })
}

struct Parser<'a> {
    src: &'a [u8],
    pos: usize,
    line: u64,
    base_byte: u64,
    nodes: Vec<JsonNode>,
    max_depth: usize,
    duplicate_key_count: usize,
    precision_warning_count: usize,
    diagnostics: Vec<Diagnostic>,
    cancel: &'a CancelToken,
}

impl<'a> Parser<'a> {
    #[inline]
    fn peek(&self) -> Option<u8> {
        self.src.get(self.pos).copied()
    }

    #[inline]
    fn bump(&mut self) -> Option<u8> {
        let b = self.src.get(self.pos).copied()?;
        self.pos += 1;
        if b == b'\n' {
            self.line += 1;
        }
        Some(b)
    }

    fn skip_ws(&mut self) {
        while let Some(b) = self.peek() {
            match b {
                b' ' | b'\t' | b'\r' | b'\n' => {
                    self.bump();
                }
                _ => break,
            }
        }
    }

    fn alloc_node(&mut self, mut node: JsonNode) -> Result<usize> {
        if self.nodes.len() >= MAX_JSON_NODES {
            return Err(SpecioError::ResourceLimit(format!(
                "JSON document exceeds maximum node limit ({MAX_JSON_NODES})"
            )));
        }
        if self.nodes.len().is_multiple_of(4096) && self.cancel.is_cancelled() {
            return Err(SpecioError::Cancelled);
        }
        let id = self.nodes.len();
        node.id = id;
        self.nodes.push(node);
        Ok(id)
    }

    fn parse_value(
        &mut self,
        parent: Option<usize>,
        key: Option<String>,
        index_in_parent: usize,
        duplicate_key: bool,
        depth: usize,
    ) -> Result<usize> {
        if depth > MAX_JSON_DEPTH {
            return Err(SpecioError::ResourceLimit(format!(
                "JSON nesting depth exceeds maximum allowed ({MAX_JSON_DEPTH})"
            )));
        }
        self.max_depth = self.max_depth.max(depth);
        self.skip_ws();

        let start_line = self.line;
        let start_byte = self.base_byte + self.pos as u64;

        let Some(b) = self.peek() else {
            return Err(SpecioError::ParseError(format!(
                "unexpected end of JSON input at line {start_line}"
            )));
        };

        match b {
            b'{' => self.parse_object(
                parent,
                key,
                index_in_parent,
                duplicate_key,
                depth,
                start_line,
                start_byte,
            ),
            b'[' => self.parse_array(
                parent,
                key,
                index_in_parent,
                duplicate_key,
                depth,
                start_line,
                start_byte,
            ),
            b'"' => {
                let s = self.parse_string()?;
                self.alloc_node(JsonNode {
                    id: 0,
                    parent,
                    key,
                    index_in_parent,
                    kind: JsonNodeKind::String,
                    raw: s,
                    int_val: None,
                    float_val: None,
                    bool_val: None,
                    children: Vec::new(),
                    source_line: start_line,
                    byte_offset: start_byte,
                    duplicate_key,
                    precision_warning: false,
                    diagnostic: None,
                })
            }
            b't' => {
                self.expect_bytes(b"true")?;
                self.alloc_node(JsonNode {
                    id: 0,
                    parent,
                    key,
                    index_in_parent,
                    kind: JsonNodeKind::Boolean,
                    raw: "true".to_string(),
                    int_val: None,
                    float_val: None,
                    bool_val: Some(true),
                    children: Vec::new(),
                    source_line: start_line,
                    byte_offset: start_byte,
                    duplicate_key,
                    precision_warning: false,
                    diagnostic: None,
                })
            }
            b'f' => {
                self.expect_bytes(b"false")?;
                self.alloc_node(JsonNode {
                    id: 0,
                    parent,
                    key,
                    index_in_parent,
                    kind: JsonNodeKind::Boolean,
                    raw: "false".to_string(),
                    int_val: None,
                    float_val: None,
                    bool_val: Some(false),
                    children: Vec::new(),
                    source_line: start_line,
                    byte_offset: start_byte,
                    duplicate_key,
                    precision_warning: false,
                    diagnostic: None,
                })
            }
            b'n' => {
                self.expect_bytes(b"null")?;
                self.alloc_node(JsonNode {
                    id: 0,
                    parent,
                    key,
                    index_in_parent,
                    kind: JsonNodeKind::Null,
                    raw: "null".to_string(),
                    int_val: None,
                    float_val: None,
                    bool_val: None,
                    children: Vec::new(),
                    source_line: start_line,
                    byte_offset: start_byte,
                    duplicate_key,
                    precision_warning: false,
                    diagnostic: None,
                })
            }
            b'-' | b'0'..=b'9' => self.parse_number(
                parent,
                key,
                index_in_parent,
                duplicate_key,
                start_line,
                start_byte,
            ),
            other => Err(SpecioError::ParseError(format!(
                "unexpected character '{}' (0x{:02x}) at line {}, byte {}",
                other as char, other, start_line, start_byte
            ))),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn parse_object(
        &mut self,
        parent: Option<usize>,
        key: Option<String>,
        index_in_parent: usize,
        duplicate_key: bool,
        depth: usize,
        start_line: u64,
        start_byte: u64,
    ) -> Result<usize> {
        self.bump(); // '{'
        let obj_id = self.alloc_node(JsonNode {
            id: 0,
            parent,
            key,
            index_in_parent,
            kind: JsonNodeKind::Object,
            raw: String::new(),
            int_val: None,
            float_val: None,
            bool_val: None,
            children: Vec::new(),
            source_line: start_line,
            byte_offset: start_byte,
            duplicate_key,
            precision_warning: false,
            diagnostic: None,
        })?;

        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.bump();
            return Ok(obj_id);
        }

        let mut seen_keys: HashSet<String> = HashSet::new();
        let mut children = Vec::new();
        let mut idx = 0usize;

        loop {
            self.skip_ws();
            if self.peek() != Some(b'"') {
                return Err(SpecioError::ParseError(format!(
                    "expected object key string at line {}",
                    self.line
                )));
            }
            let member_key = self.parse_string()?;
            let is_dup = !seen_keys.insert(member_key.clone());
            if is_dup {
                self.duplicate_key_count += 1;
            }

            self.skip_ws();
            if self.bump() != Some(b':') {
                return Err(SpecioError::ParseError(format!(
                    "expected ':' after object key at line {}",
                    self.line
                )));
            }

            let child_id =
                self.parse_value(Some(obj_id), Some(member_key), idx, is_dup, depth + 1)?;
            children.push(child_id);
            idx += 1;

            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.bump();
                }
                Some(b'}') => {
                    self.bump();
                    break;
                }
                _ => {
                    return Err(SpecioError::ParseError(format!(
                        "expected ',' or '}}' in object at line {}",
                        self.line
                    )));
                }
            }
        }

        self.nodes[obj_id].children = children;
        Ok(obj_id)
    }

    #[allow(clippy::too_many_arguments)]
    fn parse_array(
        &mut self,
        parent: Option<usize>,
        key: Option<String>,
        index_in_parent: usize,
        duplicate_key: bool,
        depth: usize,
        start_line: u64,
        start_byte: u64,
    ) -> Result<usize> {
        self.bump(); // '['
        let arr_id = self.alloc_node(JsonNode {
            id: 0,
            parent,
            key,
            index_in_parent,
            kind: JsonNodeKind::Array,
            raw: String::new(),
            int_val: None,
            float_val: None,
            bool_val: None,
            children: Vec::new(),
            source_line: start_line,
            byte_offset: start_byte,
            duplicate_key,
            precision_warning: false,
            diagnostic: None,
        })?;

        self.skip_ws();
        if self.peek() == Some(b']') {
            self.bump();
            return Ok(arr_id);
        }

        let mut children = Vec::new();
        let mut idx = 0usize;

        loop {
            let child_id = self.parse_value(Some(arr_id), None, idx, false, depth + 1)?;
            children.push(child_id);
            idx += 1;

            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.bump();
                }
                Some(b']') => {
                    self.bump();
                    break;
                }
                _ => {
                    return Err(SpecioError::ParseError(format!(
                        "expected ',' or ']' in array at line {}",
                        self.line
                    )));
                }
            }
        }

        self.nodes[arr_id].children = children;
        Ok(arr_id)
    }

    fn parse_number(
        &mut self,
        parent: Option<usize>,
        key: Option<String>,
        index_in_parent: usize,
        duplicate_key: bool,
        start_line: u64,
        start_byte: u64,
    ) -> Result<usize> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.bump();
        }
        match self.peek() {
            Some(b'0') => {
                self.bump();
            }
            Some(b'1'..=b'9') => {
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.bump();
                }
            }
            _ => {
                return Err(SpecioError::ParseError(format!(
                    "invalid number at line {start_line}"
                )));
            }
        }

        let mut is_float = false;
        if self.peek() == Some(b'.') {
            is_float = true;
            self.bump();
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(SpecioError::ParseError(format!(
                    "expected digit after decimal point at line {start_line}"
                )));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.bump();
            }
        }

        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.bump();
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.bump();
            }
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(SpecioError::ParseError(format!(
                    "expected digit in exponent at line {start_line}"
                )));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.bump();
            }
        }

        let raw = std::str::from_utf8(&self.src[start..self.pos])
            .map_err(|e| SpecioError::ParseError(format!("invalid UTF-8 in number: {e}")))?
            .to_string();

        let (kind, int_val, float_val, precision_warning) = if is_float {
            let fv = raw.parse::<f64>().ok().filter(|v| v.is_finite());
            (JsonNodeKind::Float, None, fv, fv.is_none())
        } else {
            match raw.parse::<i64>() {
                Ok(iv) => {
                    let warn = !(-MAX_JS_SAFE_INT..=MAX_JS_SAFE_INT).contains(&iv);
                    if warn {
                        self.precision_warning_count += 1;
                    }
                    (JsonNodeKind::Integer, Some(iv), Some(iv as f64), warn)
                }
                Err(_) => {
                    // Integer exceeds i64 range — preserve exact raw text and flag precision warning!
                    self.precision_warning_count += 1;
                    let fv = raw.parse::<f64>().ok().filter(|v| v.is_finite());
                    (JsonNodeKind::Integer, None, fv, true)
                }
            }
        };

        self.alloc_node(JsonNode {
            id: 0,
            parent,
            key,
            index_in_parent,
            kind,
            raw,
            int_val,
            float_val,
            bool_val: None,
            children: Vec::new(),
            source_line: start_line,
            byte_offset: start_byte,
            duplicate_key,
            precision_warning,
            diagnostic: None,
        })
    }

    fn parse_string(&mut self) -> Result<String> {
        let start_line = self.line;
        self.bump(); // opening '"'
        let mut out = String::new();
        let mut chunk_start = self.pos;

        while let Some(b) = self.peek() {
            match b {
                b'"' => {
                    if self.pos > chunk_start {
                        let s =
                            std::str::from_utf8(&self.src[chunk_start..self.pos]).map_err(|e| {
                                SpecioError::ParseError(format!(
                                    "invalid UTF-8 in JSON string at line {start_line}: {e}"
                                ))
                            })?;
                        out.push_str(s);
                    }
                    self.bump();
                    return Ok(out);
                }
                b'\\' => {
                    if self.pos > chunk_start {
                        let s =
                            std::str::from_utf8(&self.src[chunk_start..self.pos]).map_err(|e| {
                                SpecioError::ParseError(format!(
                                    "invalid UTF-8 in JSON string at line {start_line}: {e}"
                                ))
                            })?;
                        out.push_str(s);
                    }
                    self.bump(); // '\'
                    let Some(esc) = self.bump() else {
                        return Err(SpecioError::ParseError(format!(
                            "unterminated escape in string at line {start_line}"
                        )));
                    };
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
                            let code1 = self.parse_hex4(start_line)?;
                            if (0xD800..=0xDBFF).contains(&code1) {
                                // High surrogate: require low surrogate `\uXXXX`
                                if self.peek() == Some(b'\\')
                                    && self.src.get(self.pos + 1) == Some(&b'u')
                                {
                                    self.pos += 2;
                                    let code2 = self.parse_hex4(start_line)?;
                                    if (0xDC00..=0xDFFF).contains(&code2) {
                                        let combined = 0x10000
                                            + (((code1 as u32 - 0xD800) << 10)
                                                | (code2 as u32 - 0xDC00));
                                        if let Some(ch) = char::from_u32(combined) {
                                            out.push(ch);
                                        } else {
                                            out.push('\u{FFFD}');
                                        }
                                    } else {
                                        return Err(SpecioError::ParseError(format!(
                                            "invalid UTF-16 low surrogate at line {start_line}"
                                        )));
                                    }
                                } else {
                                    return Err(SpecioError::ParseError(format!(
                                        "unpaired UTF-16 high surrogate at line {start_line}"
                                    )));
                                }
                            } else if let Some(ch) = char::from_u32(code1 as u32) {
                                out.push(ch);
                            } else {
                                return Err(SpecioError::ParseError(format!(
                                    "invalid unicode escape \\u{code1:04x} at line {start_line}"
                                )));
                            }
                        }
                        other => {
                            return Err(SpecioError::ParseError(format!(
                                "invalid string escape '\\{}' at line {start_line}",
                                other as char
                            )));
                        }
                    }
                    chunk_start = self.pos;
                }
                0x00..=0x1F => {
                    return Err(SpecioError::ParseError(format!(
                        "unescaped control character (0x{b:02x}) in JSON string at line {start_line}"
                    )));
                }
                _ => {
                    self.bump();
                }
            }
        }

        Err(SpecioError::ParseError(format!(
            "unterminated JSON string starting at line {start_line}"
        )))
    }

    fn parse_hex4(&mut self, line: u64) -> Result<u16> {
        if self.pos + 4 > self.src.len() {
            return Err(SpecioError::ParseError(format!(
                "incomplete \\u escape at line {line}"
            )));
        }
        let hex_slice = &self.src[self.pos..self.pos + 4];
        self.pos += 4;
        let hex_str = std::str::from_utf8(hex_slice)
            .map_err(|_| SpecioError::ParseError(format!("invalid \\u escape at line {line}")))?;
        u16::from_str_radix(hex_str, 16).map_err(|_| {
            SpecioError::ParseError(format!("invalid hex in \\u escape at line {line}"))
        })
    }

    fn expect_bytes(&mut self, expected: &[u8]) -> Result<()> {
        if self.src.get(self.pos..self.pos + expected.len()) == Some(expected) {
            self.pos += expected.len();
            Ok(())
        } else {
            Err(SpecioError::ParseError(format!(
                "expected '{}' at line {}",
                String::from_utf8_lossy(expected),
                self.line
            )))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sources::SourceSpec;

    #[test]
    fn preserves_key_order_duplicate_keys_large_ints_and_source_lines() {
        let json = "{\n  \"z\": 1,\n  \"a\": \"hello \\uD83C\\uDF0D\",\n  \"z\": 2,\n  \"huge\": 123456789012345678901234567890\n}\n";
        let src = DataSource::from_spec(SourceSpec::Buffer {
            name: "sample.json".into(),
            content: json.into(),
            path: None,
        })
        .unwrap();

        let doc = parse_json_document(src, "root".into(), &CancelToken::new()).unwrap();
        assert_eq!(doc.duplicate_key_count, 1);
        assert_eq!(doc.precision_warning_count, 1);
        assert_eq!(doc.nodes[0].children.len(), 4);

        let c0 = &doc.nodes[doc.nodes[0].children[0]];
        let c1 = &doc.nodes[doc.nodes[0].children[1]];
        let c2 = &doc.nodes[doc.nodes[0].children[2]];
        let c3 = &doc.nodes[doc.nodes[0].children[3]];

        assert_eq!(c0.key.as_deref(), Some("z"));
        assert_eq!(c0.source_line, 2);
        assert!(!c0.duplicate_key);

        assert_eq!(c1.key.as_deref(), Some("a"));
        assert_eq!(c1.raw, "hello 🌍");
        assert_eq!(c1.source_line, 3);

        assert_eq!(c2.key.as_deref(), Some("z"));
        assert!(c2.duplicate_key);
        assert_eq!(c2.source_line, 4);

        assert_eq!(c3.key.as_deref(), Some("huge"));
        assert_eq!(c3.raw, "123456789012345678901234567890");
        assert!(c3.precision_warning);
        assert_eq!(doc.pointer(c3.id), "/huge");
        assert_eq!(doc.jsonpath(c3.id), "$.huge");
    }

    #[test]
    fn enforces_max_nesting_depth_safely() {
        let deep = format!(
            "{}{}",
            "[".repeat(MAX_JSON_DEPTH + 5),
            "]".repeat(MAX_JSON_DEPTH + 5)
        );
        let err = parse_json_slice(deep.as_bytes(), 0, 1, &CancelToken::new())
            .err()
            .expect("must reject excessive nesting");
        assert_eq!(err.code(), "RESOURCE_LIMIT");
    }
}
