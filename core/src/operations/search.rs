use std::collections::HashMap;

use regex::RegexBuilder;
use serde::{Deserialize, Serialize};

use crate::errors::{Result, SpecioError};
use crate::models::tabular::TabularData;
use crate::sessions::cancel::CancelToken;

const REGEX_SIZE_LIMIT: usize = 1 << 20;
const REGEX_DFA_LIMIT: usize = 2 << 20;
const DEFAULT_MAX_MATCHES: usize = 10_000;

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum SearchMode {
    #[default]
    Plain,
    Regex,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SearchQuery {
    pub query: String,
    #[serde(default)]
    pub mode: SearchMode,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default)]
    pub column: Option<usize>,
    #[serde(default)]
    pub max_matches: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SearchMatch {
    pub view_row: usize,
    pub col_index: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SearchOutcome {
    pub matches: Vec<SearchMatch>,
    pub total_matches: usize,
    pub truncated: bool,
}

/// Search over the currently active view rows (respecting active filters and sorting).
pub fn search_table(
    table: &TabularData,
    view_rows: &[usize],
    query: &SearchQuery,
    cancel: &CancelToken,
) -> Result<SearchOutcome> {
    if query.query.is_empty() {
        return Ok(SearchOutcome {
            matches: Vec::new(),
            total_matches: 0,
            truncated: false,
        });
    }

    if let Some(col) = query.column {
        if col >= table.col_count() {
            return Err(SpecioError::OutOfRange(format!(
                "search column index {col} out of range (table has {} columns)",
                table.col_count()
            )));
        }
    }

    let max_matches = query
        .max_matches
        .unwrap_or(DEFAULT_MAX_MATCHES)
        .clamp(1, 50_000);

    let regex = if query.mode == SearchMode::Regex {
        let re = RegexBuilder::new(&query.query)
            .case_insensitive(!query.case_sensitive)
            .size_limit(REGEX_SIZE_LIMIT)
            .dfa_size_limit(REGEX_DFA_LIMIT)
            .build()
            .map_err(|err| SpecioError::InvalidRegex(err.to_string()))?;
        Some(re)
    } else {
        None
    };

    let needle_lower = query.query.to_lowercase();

    // Map record_index -> view_row position so results can be returned in current view order.
    let mut rec_to_view: HashMap<usize, usize> = HashMap::with_capacity(view_rows.len());
    for (view_idx, &rec_idx) in view_rows.iter().enumerate() {
        rec_to_view.insert(rec_idx, view_idx);
    }

    let mut matches: Vec<SearchMatch> = Vec::new();
    let mut total_matches = 0usize;
    let mut truncated = false;

    let col_start = query.column.unwrap_or(0);
    let col_end = query
        .column
        .map(|c| c + 1)
        .unwrap_or_else(|| table.col_count());

    table.scan_rows(cancel, |rec_idx, get_cell| {
        let Some(&view_row) = rec_to_view.get(&rec_idx) else {
            return Ok(true);
        };
        for col_idx in col_start..col_end {
            let cell = get_cell(col_idx);
            if cell.is_null_like() {
                continue;
            }
            let hit = match &regex {
                Some(re) => re.is_match(&cell.raw),
                None => {
                    if query.case_sensitive {
                        cell.raw.contains(&query.query)
                    } else {
                        cell.raw.to_lowercase().contains(&needle_lower)
                    }
                }
            };
            if hit {
                total_matches += 1;
                if matches.len() < max_matches {
                    matches.push(SearchMatch {
                        view_row,
                        col_index: col_idx,
                    });
                } else {
                    truncated = true;
                }
            }
        }
        Ok(true)
    })?;

    // Order matches in visual (view_row, col_index) order for intuitive `n`/`N` navigation.
    matches.sort_by_key(|m| (m.view_row, m.col_index));

    Ok(SearchOutcome {
        matches,
        total_matches,
        truncated,
    })
}
