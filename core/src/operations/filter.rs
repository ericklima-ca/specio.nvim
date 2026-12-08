use std::cmp::Ordering;

use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};

use crate::errors::{Result, SpecioError};
use crate::models::tabular::TabularData;
use crate::models::{CellKind, CellValue};
use crate::sessions::cancel::CancelToken;

const REGEX_SIZE_LIMIT: usize = 1 << 20; // 1 MiB compiled regex limit
const REGEX_DFA_LIMIT: usize = 2 << 20; // 2 MiB DFA limit

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LogicalCombinator {
    #[default]
    And,
    Or,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum FilterOp {
    Eq,
    Neq,
    Contains,
    NotContains,
    StartsWith,
    EndsWith,
    Gt,
    Gte,
    Lt,
    Lte,
    IsNull,
    IsNotNull,
    Regex,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct FilterCondition {
    pub column: usize,
    pub op: FilterOp,
    #[serde(default)]
    pub value: Option<String>,
    #[serde(default)]
    pub case_sensitive: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct FilterSpec {
    #[serde(default)]
    pub combinator: LogicalCombinator,
    #[serde(default)]
    pub filters: Vec<FilterCondition>,
}

struct CompiledCondition {
    column: usize,
    op: FilterOp,
    raw_value: String,
    lower_value: String,
    num_value: Option<f64>,
    bool_value: Option<bool>,
    case_sensitive: bool,
    regex: Option<Regex>,
}

impl CompiledCondition {
    fn compile(cond: &FilterCondition, col_count: usize) -> Result<Self> {
        if cond.column >= col_count {
            return Err(SpecioError::InvalidFilter(format!(
                "filter column index {} out of range (table has {} columns)",
                cond.column, col_count
            )));
        }

        let requires_value = !matches!(cond.op, FilterOp::IsNull | FilterOp::IsNotNull);
        let raw_value = match (&cond.value, requires_value) {
            (Some(v), _) => v.clone(),
            (None, false) => String::new(),
            (None, true) => {
                return Err(SpecioError::InvalidFilter(format!(
                    "operator '{:?}' requires a comparison value",
                    cond.op
                )));
            }
        };

        let regex = if cond.op == FilterOp::Regex {
            let re = RegexBuilder::new(&raw_value)
                .case_insensitive(!cond.case_sensitive)
                .size_limit(REGEX_SIZE_LIMIT)
                .dfa_size_limit(REGEX_DFA_LIMIT)
                .build()
                .map_err(|err| SpecioError::InvalidRegex(err.to_string()))?;
            Some(re)
        } else {
            None
        };

        let trimmed = raw_value.trim();
        let num_value = trimmed.parse::<f64>().ok().filter(|v| v.is_finite());
        let bool_value = match trimmed.to_ascii_lowercase().as_str() {
            "true" => Some(true),
            "false" => Some(false),
            _ => None,
        };

        Ok(Self {
            column: cond.column,
            op: cond.op,
            lower_value: raw_value.to_lowercase(),
            raw_value,
            num_value,
            bool_value,
            case_sensitive: cond.case_sensitive,
            regex,
        })
    }

    fn matches(&self, cell: &CellValue) -> bool {
        match self.op {
            FilterOp::IsNull => cell.is_null_like(),
            FilterOp::IsNotNull => !cell.is_null_like(),
            FilterOp::Eq => self.eval_eq(cell),
            FilterOp::Neq => !cell.is_null_like() && !self.eval_eq(cell),
            FilterOp::Contains => {
                if cell.is_null_like() {
                    return false;
                }
                if self.case_sensitive {
                    cell.raw.contains(&self.raw_value)
                } else {
                    cell.raw.to_lowercase().contains(&self.lower_value)
                }
            }
            FilterOp::NotContains => {
                if cell.is_null_like() {
                    return false;
                }
                if self.case_sensitive {
                    !cell.raw.contains(&self.raw_value)
                } else {
                    !cell.raw.to_lowercase().contains(&self.lower_value)
                }
            }
            FilterOp::StartsWith => {
                if cell.is_null_like() {
                    return false;
                }
                if self.case_sensitive {
                    cell.raw.starts_with(&self.raw_value)
                } else {
                    cell.raw.to_lowercase().starts_with(&self.lower_value)
                }
            }
            FilterOp::EndsWith => {
                if cell.is_null_like() {
                    return false;
                }
                if self.case_sensitive {
                    cell.raw.ends_with(&self.raw_value)
                } else {
                    cell.raw.to_lowercase().ends_with(&self.lower_value)
                }
            }
            FilterOp::Gt => self.eval_ord(cell) == Some(Ordering::Greater),
            FilterOp::Gte => matches!(
                self.eval_ord(cell),
                Some(Ordering::Greater | Ordering::Equal)
            ),
            FilterOp::Lt => self.eval_ord(cell) == Some(Ordering::Less),
            FilterOp::Lte => matches!(self.eval_ord(cell), Some(Ordering::Less | Ordering::Equal)),
            FilterOp::Regex => {
                if cell.is_null_like() {
                    return false;
                }
                self.regex
                    .as_ref()
                    .map(|re| re.is_match(&cell.raw))
                    .unwrap_or(false)
            }
        }
    }

    fn eval_eq(&self, cell: &CellValue) -> bool {
        if cell.is_null_like() {
            return false;
        }
        match cell.kind {
            CellKind::Empty => self.raw_value.is_empty(),
            CellKind::Integer | CellKind::Float => {
                if let (Some(a), Some(b)) = (cell.as_f64(), self.num_value) {
                    (a - b).abs() <= f64::EPSILON * a.abs().max(b.abs()).max(1.0)
                } else {
                    false
                }
            }
            CellKind::Boolean => match (cell.bool_val, self.bool_value) {
                (Some(a), Some(b)) => a == b,
                _ => false,
            },
            _ => {
                if self.case_sensitive {
                    cell.raw == self.raw_value
                } else {
                    cell.raw.to_lowercase() == self.lower_value
                }
            }
        }
    }

    fn eval_ord(&self, cell: &CellValue) -> Option<Ordering> {
        if cell.is_null_like() {
            return None;
        }
        match cell.kind {
            CellKind::Integer | CellKind::Float => {
                let a = cell.as_f64()?;
                let b = self.num_value?;
                a.partial_cmp(&b)
            }
            CellKind::Boolean => {
                let a = cell.bool_val?;
                let b = self.bool_value?;
                Some(a.cmp(&b))
            }
            CellKind::Date | CellKind::DateTime => Some(cell.raw.trim().cmp(self.raw_value.trim())),
            _ => {
                if self.case_sensitive {
                    Some(cell.raw.cmp(&self.raw_value))
                } else {
                    Some(cell.raw.to_lowercase().cmp(&self.lower_value))
                }
            }
        }
    }
}

/// Evaluate a structured `FilterSpec` over `table`, returning matching 0-based `record_index`es.
pub fn apply_filters(
    table: &TabularData,
    spec: &FilterSpec,
    cancel: &CancelToken,
) -> Result<Vec<usize>> {
    if spec.filters.is_empty() {
        return Ok((0..table.row_count()).collect());
    }

    let compiled: Vec<CompiledCondition> = spec
        .filters
        .iter()
        .map(|c| CompiledCondition::compile(c, table.col_count()))
        .collect::<Result<Vec<_>>>()?;

    let mut matching = Vec::new();
    table.scan_rows(cancel, |rec_idx, get_cell| {
        let matched = match spec.combinator {
            LogicalCombinator::And => compiled.iter().all(|c| {
                let cell = get_cell(c.column);
                c.matches(&cell)
            }),
            LogicalCombinator::Or => compiled.iter().any(|c| {
                let cell = get_cell(c.column);
                c.matches(&cell)
            }),
        };
        if matched {
            matching.push(rec_idx);
        }
        Ok(true)
    })?;

    Ok(matching)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::adapters::delimited::{DelimitedOptions, DelimitedTable};
    use crate::sources::{DataSource, SourceSpec};

    fn fixture_table() -> TabularData {
        let data = "sku,name,stock,active,note\n001,Laptop,120,true,\n002,Monitor,20,false,null\n003,Mouse,0,false,\"null\"\n004,Cable,100,true\n";
        let src = DataSource::from_spec(SourceSpec::Buffer {
            name: "items.csv".into(),
            content: data.into(),
            path: None,
        })
        .unwrap();
        TabularData::Delimited(
            DelimitedTable::open(
                src,
                Some("csv"),
                &DelimitedOptions::default(),
                &CancelToken::new(),
                |_, _, _| {},
            )
            .unwrap(),
        )
    }

    #[test]
    fn numeric_comparison_is_typed_not_lexicographical() {
        let table = fixture_table();
        let spec = FilterSpec {
            combinator: LogicalCombinator::And,
            filters: vec![FilterCondition {
                column: 2,
                op: FilterOp::Gt,
                value: Some("20".into()),
                case_sensitive: false,
            }],
        };
        // 120 and 100 are > 20; string comparison would mistakenly reject "100" and "120"!
        let rows = apply_filters(&table, &spec, &CancelToken::new()).unwrap();
        assert_eq!(rows, vec![0, 3]);
    }

    #[test]
    fn distinguishes_empty_null_missing_zero_and_false() {
        let table = fixture_table();

        // is_null on `note` matches null (row 1) and missing (row 3), NOT empty string (row 0) and NOT quoted "null" (row 2)!
        let is_null_spec = FilterSpec {
            combinator: LogicalCombinator::And,
            filters: vec![FilterCondition {
                column: 4,
                op: FilterOp::IsNull,
                value: None,
                case_sensitive: false,
            }],
        };
        let null_rows = apply_filters(&table, &is_null_spec, &CancelToken::new()).unwrap();
        assert_eq!(null_rows, vec![1, 3]);

        // eq "" on `note` matches ONLY empty string (row 0)
        let empty_spec = FilterSpec {
            combinator: LogicalCombinator::And,
            filters: vec![FilterCondition {
                column: 4,
                op: FilterOp::Eq,
                value: Some(String::new()),
                case_sensitive: false,
            }],
        };
        let empty_rows = apply_filters(&table, &empty_spec, &CancelToken::new()).unwrap();
        assert_eq!(empty_rows, vec![0]);

        // stock == 0 matches ONLY row 2 (not false, not null)
        let zero_spec = FilterSpec {
            combinator: LogicalCombinator::And,
            filters: vec![FilterCondition {
                column: 2,
                op: FilterOp::Eq,
                value: Some("0".into()),
                case_sensitive: false,
            }],
        };
        assert_eq!(
            apply_filters(&table, &zero_spec, &CancelToken::new()).unwrap(),
            vec![2]
        );

        // active == false matches rows 1 and 2
        let false_spec = FilterSpec {
            combinator: LogicalCombinator::And,
            filters: vec![FilterCondition {
                column: 3,
                op: FilterOp::Eq,
                value: Some("false".into()),
                case_sensitive: false,
            }],
        };
        assert_eq!(
            apply_filters(&table, &false_spec, &CancelToken::new()).unwrap(),
            vec![1, 2]
        );
    }

    #[test]
    fn supports_or_combinator_and_rejects_invalid_regex() {
        let table = fixture_table();
        let or_spec = FilterSpec {
            combinator: LogicalCombinator::Or,
            filters: vec![
                FilterCondition {
                    column: 1,
                    op: FilterOp::StartsWith,
                    value: Some("lap".into()),
                    case_sensitive: false,
                },
                FilterCondition {
                    column: 1,
                    op: FilterOp::EndsWith,
                    value: Some("se".into()),
                    case_sensitive: false,
                },
            ],
        };
        assert_eq!(
            apply_filters(&table, &or_spec, &CancelToken::new()).unwrap(),
            vec![0, 2]
        );

        let bad_re = FilterSpec {
            combinator: LogicalCombinator::And,
            filters: vec![FilterCondition {
                column: 1,
                op: FilterOp::Regex,
                value: Some("(unclosed".into()),
                case_sensitive: false,
            }],
        };
        let err = apply_filters(&table, &bad_re, &CancelToken::new()).unwrap_err();
        assert_eq!(err.code(), "INVALID_REGEX");
    }
}
