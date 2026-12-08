use std::collections::HashSet;

use serde::{Deserialize, Serialize};

use crate::errors::{Result, SpecioError};
use crate::models::{sanitize_multiline, sanitize_single_line, Diagnostic, SourceLocation};
use crate::sessions::cancel::CancelToken;
use crate::sources::DataSource;

const MAX_INSPECT_TREE_BYTES: usize = 512 * 1024;
const REGEX_SIZE_LIMIT: usize = 1 << 20;
const REGEX_DFA_LIMIT: usize = 2 << 20;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum JsonNodeKind {
    Object,
    Array,
    String,
    Integer,
    Float,
    Boolean,
    Null,
    Invalid,
}

impl JsonNodeKind {
    pub fn is_container(self) -> bool {
        matches!(self, Self::Object | Self::Array)
    }
}

#[derive(Debug, Clone)]
pub struct JsonNode {
    pub id: usize,
    pub parent: Option<usize>,
    pub key: Option<String>,
    pub index_in_parent: usize,
    pub kind: JsonNodeKind,
    /// Exact scalar/raw value text (unquoted decoded string for `String`, exact JSON number text for `Integer`/`Float`, etc.).
    pub raw: String,
    pub int_val: Option<i64>,
    pub float_val: Option<f64>,
    pub bool_val: Option<bool>,
    pub children: Vec<usize>,
    /// 1-based line in original source.
    pub source_line: u64,
    /// 0-based byte offset in original source.
    pub byte_offset: u64,
    pub duplicate_key: bool,
    pub precision_warning: bool,
    pub diagnostic: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeMetadata {
    pub root_id: usize,
    pub root_kind: JsonNodeKind,
    pub root_label: String,
    pub total_nodes: usize,
    pub root_child_count: usize,
    pub max_depth: usize,
    pub duplicate_key_count: usize,
    pub precision_warning_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeNodeDto {
    pub node_id: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_id: Option<usize>,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    pub index_in_parent: usize,
    pub kind: JsonNodeKind,
    pub is_container: bool,
    pub child_count: usize,
    pub preview: String,
    pub truncated: bool,
    pub pointer: String,
    pub jsonpath: String,
    pub source_line: u64,
    pub byte_offset: u64,
    pub duplicate_key: bool,
    pub precision_warning: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeChildrenPage {
    pub parent_id: usize,
    pub offset: usize,
    pub total_children: usize,
    pub has_more: bool,
    pub children: Vec<TreeNodeDto>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeExpandBatch {
    pub root_id: usize,
    pub truncated: bool,
    /// Map-like list of `(parent_id, children)` for all expanded containers up to `max_depth`/`max_nodes`.
    pub groups: Vec<TreeChildrenPage>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeNodeInspection {
    pub node: TreeNodeDto,
    pub value_display: String,
    pub raw_value: String,
    pub subtree_json: String,
    pub truncated: bool,
    pub byte_len: usize,
    pub source: SourceLocation,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TreeSearchMode {
    #[default]
    Plain,
    Regex,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TreeSearchTarget {
    #[default]
    Both,
    Keys,
    Values,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TreeSearchQuery {
    pub query: String,
    #[serde(default)]
    pub mode: TreeSearchMode,
    #[serde(default)]
    pub target: TreeSearchTarget,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default)]
    pub max_matches: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeSearchMatch {
    pub node_id: usize,
    pub matched_on: String, // "key" | "value" | "both"
    pub pointer: String,
    pub jsonpath: String,
    pub ancestor_ids: Vec<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeSearchOutcome {
    pub matches: Vec<TreeSearchMatch>,
    pub total_matches: usize,
    pub truncated: bool,
}

/// Arena-backed hierarchical JSON tree preserving source positions, key order,
/// duplicate keys, and arbitrary-precision numbers without recursive Drop overhead.
#[derive(Debug, Clone)]
pub struct TreeDocument {
    pub source: DataSource,
    pub root_label: String,
    pub nodes: Vec<JsonNode>,
    pub max_depth: usize,
    pub duplicate_key_count: usize,
    pub precision_warning_count: usize,
    pub diagnostics: Vec<Diagnostic>,
}

impl TreeDocument {
    pub fn metadata(&self) -> TreeMetadata {
        let root = &self.nodes[0];
        TreeMetadata {
            root_id: 0,
            root_kind: root.kind,
            root_label: self.root_label.clone(),
            total_nodes: self.nodes.len(),
            root_child_count: root.children.len(),
            max_depth: self.max_depth,
            duplicate_key_count: self.duplicate_key_count,
            precision_warning_count: self.precision_warning_count,
        }
    }

    pub fn node(&self, node_id: usize) -> Result<&JsonNode> {
        self.nodes
            .get(node_id)
            .ok_or_else(|| SpecioError::OutOfRange(format!("tree node id {node_id} out of range")))
    }

    /// Canonical RFC 6901 JSON Pointer (`""`, `"/user/name"`, `"/items/0"`).
    pub fn pointer(&self, node_id: usize) -> String {
        if node_id == 0 || node_id >= self.nodes.len() {
            return String::new();
        }
        let mut segments = Vec::new();
        let mut cur = node_id;
        while cur != 0 {
            let node = &self.nodes[cur];
            if let Some(ref k) = node.key {
                segments.push(escape_json_pointer(k));
            } else {
                segments.push(node.index_in_parent.to_string());
            }
            match node.parent {
                Some(p) => cur = p,
                None => break,
            }
        }
        segments.reverse();
        let mut out = String::new();
        for seg in segments {
            out.push('/');
            out.push_str(&seg);
        }
        out
    }

    /// Human-readable JSONPath (`$`, `$.user.name`, `$.items[0]`, `$["weird.key"]`).
    pub fn jsonpath(&self, node_id: usize) -> String {
        if node_id == 0 || node_id >= self.nodes.len() {
            return "$".to_string();
        }
        let mut parts = Vec::new();
        let mut cur = node_id;
        while cur != 0 {
            let node = &self.nodes[cur];
            if let Some(ref k) = node.key {
                if is_simple_identifier(k) {
                    parts.push(format!(".{k}"));
                } else {
                    let escaped = serde_json::to_string(k).unwrap_or_else(|_| format!("\"{k}\""));
                    parts.push(format!("[{escaped}]"));
                }
            } else {
                parts.push(format!("[{}]", node.index_in_parent));
            }
            match node.parent {
                Some(p) => cur = p,
                None => break,
            }
        }
        parts.reverse();
        let mut out = String::from("$");
        for part in parts {
            out.push_str(&part);
        }
        out
    }

    /// Return ancestor node IDs from root (0) down to `node.parent` (excluding `node_id` itself).
    pub fn ancestors(&self, node_id: usize) -> Vec<usize> {
        let mut chain = Vec::new();
        let mut cur = node_id;
        while let Some(parent) = self.nodes.get(cur).and_then(|n| n.parent) {
            chain.push(parent);
            cur = parent;
        }
        chain.reverse();
        chain
    }

    pub fn node_dto(&self, node_id: usize, max_preview_chars: usize) -> Result<TreeNodeDto> {
        let node = self.node(node_id)?;
        let label = if node_id == 0 {
            self.root_label.clone()
        } else if let Some(ref k) = node.key {
            let (clean_k, _) = sanitize_single_line(k, 128);
            clean_k
        } else {
            format!("[{}]", node.index_in_parent)
        };

        let (preview, truncated) = match node.kind {
            JsonNodeKind::Object => (format!("Object ({})", node.children.len()), false),
            JsonNodeKind::Array => (format!("Array ({})", node.children.len()), false),
            JsonNodeKind::String => {
                let (clean, trunc) = sanitize_single_line(&node.raw, max_preview_chars);
                (format!("\"{clean}\""), trunc)
            }
            JsonNodeKind::Null => ("null".to_string(), false),
            JsonNodeKind::Invalid => {
                let msg = node.diagnostic.as_deref().unwrap_or("Invalid JSON");
                let (clean, trunc) = sanitize_single_line(msg, max_preview_chars);
                (format!("! {clean}"), trunc)
            }
            _ => sanitize_single_line(&node.raw, max_preview_chars),
        };

        Ok(TreeNodeDto {
            node_id: node.id,
            parent_id: node.parent,
            label,
            key: node.key.clone(),
            index_in_parent: node.index_in_parent,
            kind: node.kind,
            is_container: node.kind.is_container(),
            child_count: node.children.len(),
            preview,
            truncated,
            pointer: self.pointer(node.id),
            jsonpath: self.jsonpath(node.id),
            source_line: node.source_line,
            byte_offset: node.byte_offset,
            duplicate_key: node.duplicate_key,
            precision_warning: node.precision_warning,
            diagnostic: node.diagnostic.clone(),
        })
    }

    pub fn children_page(
        &self,
        parent_id: usize,
        offset: usize,
        limit: usize,
        max_preview_chars: usize,
    ) -> Result<TreeChildrenPage> {
        let node = self.node(parent_id)?;
        let total = node.children.len();
        let clamped_offset = offset.min(total);
        let end = clamped_offset.saturating_add(limit).min(total);

        let mut children = Vec::with_capacity(end - clamped_offset);
        for &child_id in &node.children[clamped_offset..end] {
            children.push(self.node_dto(child_id, max_preview_chars)?);
        }

        Ok(TreeChildrenPage {
            parent_id,
            offset: clamped_offset,
            total_children: total,
            has_more: end < total,
            children,
        })
    }

    /// Safety-bounded recursive expansion from `root_id` up to `max_depth` levels and `max_nodes` total nodes.
    pub fn expand_recursive(
        &self,
        root_id: usize,
        max_depth: usize,
        max_nodes: usize,
        max_preview_chars: usize,
    ) -> Result<TreeExpandBatch> {
        let _ = self.node(root_id)?;
        let max_depth = max_depth.clamp(1, 32);
        let max_nodes = max_nodes.clamp(1, 5_000);

        let mut groups = Vec::new();
        let mut queue = std::collections::VecDeque::new();
        let mut emitted = 0usize;
        let mut truncated = false;
        let mut visited = HashSet::new();

        queue.push_back((root_id, 0usize));

        while let Some((nid, depth)) = queue.pop_front() {
            if depth >= max_depth || !visited.insert(nid) {
                continue;
            }
            let node = &self.nodes[nid];
            if !node.kind.is_container() || node.children.is_empty() {
                continue;
            }
            let budget = max_nodes.saturating_sub(emitted);
            if budget == 0 {
                truncated = true;
                break;
            }
            let take = node.children.len().min(budget);
            let page = self.children_page(nid, 0, take, max_preview_chars)?;
            if page.has_more {
                truncated = true;
            }
            emitted += page.children.len();
            if depth + 1 < max_depth {
                for child in &page.children {
                    if child.is_container {
                        queue.push_back((child.node_id, depth + 1));
                    }
                }
            }
            groups.push(page);
        }

        Ok(TreeExpandBatch {
            root_id,
            truncated,
            groups,
        })
    }

    pub fn inspect_node(&self, node_id: usize) -> Result<TreeNodeInspection> {
        let node = self.node(node_id)?;
        let dto = self.node_dto(node_id, 256)?;
        let (subtree_raw, subtree_trunc) =
            self.render_subtree_json(node_id, true, MAX_INSPECT_TREE_BYTES);

        let (value_display, raw_value, byte_len, truncated) = if node.kind.is_container() {
            let (clean, c_trunc) = sanitize_multiline(&subtree_raw, MAX_INSPECT_TREE_BYTES);
            let blen = subtree_raw.len();
            (clean, subtree_raw.clone(), blen, subtree_trunc || c_trunc)
        } else {
            let (clean, c_trunc) = sanitize_multiline(&node.raw, MAX_INSPECT_TREE_BYTES);
            let blen = node.raw.len();
            let raw_bounded = if blen <= MAX_INSPECT_TREE_BYTES {
                node.raw.clone()
            } else {
                let mut cut = MAX_INSPECT_TREE_BYTES;
                while cut > 0 && !node.raw.is_char_boundary(cut) {
                    cut -= 1;
                }
                node.raw[..cut].to_string()
            };
            (clean, raw_bounded, blen, c_trunc)
        };

        Ok(TreeNodeInspection {
            node: dto,
            value_display,
            raw_value,
            subtree_json: subtree_raw,
            truncated,
            byte_len,
            source: SourceLocation {
                path: self.source.path().map(|p| p.to_string_lossy().to_string()),
                line: node.source_line,
                byte_offset: node.byte_offset,
            },
        })
    }

    /// Reconstruct exact valid JSON for any node subtree (preserving key order & exact numbers),
    /// bounded safely by `max_bytes`.
    pub fn render_subtree_json(
        &self,
        node_id: usize,
        pretty: bool,
        max_bytes: usize,
    ) -> (String, bool) {
        let mut out = String::new();
        let mut truncated = false;
        self.write_json_node(node_id, pretty, 0, max_bytes, &mut out, &mut truncated);
        (out, truncated)
    }

    fn write_json_node(
        &self,
        node_id: usize,
        pretty: bool,
        indent: usize,
        max_bytes: usize,
        out: &mut String,
        truncated: &mut bool,
    ) {
        if *truncated || out.len() >= max_bytes {
            *truncated = true;
            return;
        }
        let Some(node) = self.nodes.get(node_id) else {
            return;
        };

        match node.kind {
            JsonNodeKind::Null => out.push_str("null"),
            JsonNodeKind::Boolean | JsonNodeKind::Integer | JsonNodeKind::Float => {
                out.push_str(&node.raw);
            }
            JsonNodeKind::String => {
                let encoded = serde_json::to_string(&node.raw).unwrap_or_else(|_| "\"\"".into());
                out.push_str(&encoded);
            }
            JsonNodeKind::Invalid => {
                let encoded = serde_json::to_string(&node.raw).unwrap_or_else(|_| "\"\"".into());
                out.push_str(&encoded);
            }
            JsonNodeKind::Array => {
                if node.children.is_empty() {
                    out.push_str("[]");
                    return;
                }
                out.push('[');
                for (i, &cid) in node.children.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    if pretty {
                        out.push('\n');
                        push_indent(out, indent + 2);
                    }
                    self.write_json_node(cid, pretty, indent + 2, max_bytes, out, truncated);
                    if *truncated {
                        return;
                    }
                }
                if pretty {
                    out.push('\n');
                    push_indent(out, indent);
                }
                out.push(']');
            }
            JsonNodeKind::Object => {
                if node.children.is_empty() {
                    out.push_str("{}");
                    return;
                }
                out.push('{');
                for (i, &cid) in node.children.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    if pretty {
                        out.push('\n');
                        push_indent(out, indent + 2);
                    }
                    if let Some(child) = self.nodes.get(cid) {
                        let key_str = child.key.as_deref().unwrap_or("");
                        let encoded_k =
                            serde_json::to_string(key_str).unwrap_or_else(|_| "\"\"".into());
                        out.push_str(&encoded_k);
                        out.push_str(if pretty { ": " } else { ":" });
                    }
                    self.write_json_node(cid, pretty, indent + 2, max_bytes, out, truncated);
                    if *truncated {
                        return;
                    }
                }
                if pretty {
                    out.push('\n');
                    push_indent(out, indent);
                }
                out.push('}');
            }
        }
    }

    pub fn search(
        &self,
        query: &TreeSearchQuery,
        cancel: &CancelToken,
    ) -> Result<TreeSearchOutcome> {
        if query.query.is_empty() {
            return Ok(TreeSearchOutcome {
                matches: Vec::new(),
                total_matches: 0,
                truncated: false,
            });
        }

        let max_matches = query.max_matches.unwrap_or(5_000).clamp(1, 20_000);
        let regex = if query.mode == TreeSearchMode::Regex {
            let re = regex::RegexBuilder::new(&query.query)
                .case_insensitive(!query.case_sensitive)
                .size_limit(REGEX_SIZE_LIMIT)
                .dfa_size_limit(REGEX_DFA_LIMIT)
                .build()
                .map_err(|e| SpecioError::InvalidRegex(e.to_string()))?;
            Some(re)
        } else {
            None
        };
        let needle_lower = query.query.to_lowercase();

        let is_hit = |haystack: &str| -> bool {
            match &regex {
                Some(re) => re.is_match(haystack),
                None => {
                    if query.case_sensitive {
                        haystack.contains(&query.query)
                    } else {
                        haystack.to_lowercase().contains(&needle_lower)
                    }
                }
            }
        };

        let mut matches = Vec::new();
        let mut total_matches = 0usize;
        let mut truncated = false;

        // Pre-order traversal so match navigation follows visual top-to-bottom tree order!
        let mut stack = vec![0usize];
        let mut visited = 0usize;

        while let Some(nid) = stack.pop() {
            if visited.is_multiple_of(4096) && cancel.is_cancelled() {
                return Err(SpecioError::Cancelled);
            }
            visited += 1;

            let node = &self.nodes[nid];
            let check_key = matches!(
                query.target,
                TreeSearchTarget::Both | TreeSearchTarget::Keys
            );
            let check_val = matches!(
                query.target,
                TreeSearchTarget::Both | TreeSearchTarget::Values
            );

            let key_hit = check_key && node.key.as_deref().map(&is_hit).unwrap_or(false);
            let val_hit = check_val && !node.kind.is_container() && is_hit(&node.raw);

            if key_hit || val_hit {
                total_matches += 1;
                if matches.len() < max_matches {
                    let matched_on = match (key_hit, val_hit) {
                        (true, true) => "both",
                        (true, false) => "key",
                        _ => "value",
                    };
                    matches.push(TreeSearchMatch {
                        node_id: nid,
                        matched_on: matched_on.to_string(),
                        pointer: self.pointer(nid),
                        jsonpath: self.jsonpath(nid),
                        ancestor_ids: self.ancestors(nid),
                    });
                } else {
                    truncated = true;
                }
            }

            // Push children in reverse so first child is popped next (visual pre-order).
            for &cid in node.children.iter().rev() {
                stack.push(cid);
            }
        }

        Ok(TreeSearchOutcome {
            matches,
            total_matches,
            truncated,
        })
    }
}

fn push_indent(out: &mut String, spaces: usize) {
    for _ in 0..spaces {
        out.push(' ');
    }
}

fn escape_json_pointer(segment: &str) -> String {
    segment.replace('~', "~0").replace('/', "~1")
}

fn is_simple_identifier(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == '_' || first == '$') {
        return false;
    }
    chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '$')
}
