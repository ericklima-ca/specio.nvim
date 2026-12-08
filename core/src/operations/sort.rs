use std::cmp::Ordering;
use std::collections::HashSet;

use serde::{Deserialize, Serialize};

use crate::errors::{Result, SpecioError};
use crate::models::tabular::TabularData;
use crate::models::{CellKind, CellValue};
use crate::sessions::cancel::CancelToken;

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum SortDirection {
    #[default]
    Asc,
    Desc,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum NullOrder {
    #[default]
    Last,
    First,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SortKey {
    pub column: usize,
    #[serde(default)]
    pub direction: SortDirection,
    #[serde(default)]
    pub nulls: NullOrder,
}

/// Compact sort value extracted per active sort column to minimize memory while sorting.
#[derive(Debug, Clone)]
enum SortScalar {
    NullLike,
    Bool(bool),
    Number(f64),
    Text(String),
}

impl SortScalar {
    fn from_cell(cell: &CellValue) -> Self {
        match cell.kind {
            CellKind::Null | CellKind::Missing | CellKind::Blank => Self::NullLike,
            CellKind::Boolean => Self::Bool(cell.bool_val.unwrap_or(false)),
            CellKind::Integer | CellKind::Float => Self::Number(cell.as_f64().unwrap_or(0.0)),
            CellKind::Empty => Self::Text(String::new()),
            CellKind::Date | CellKind::DateTime => Self::Text(cell.raw.trim().to_string()),
            _ => Self::Text(cell.raw.to_lowercase()),
        }
    }

    fn is_null_like(&self) -> bool {
        matches!(self, Self::NullLike)
    }

    fn type_rank(&self) -> u8 {
        match self {
            Self::NullLike => 0,
            Self::Bool(_) => 1,
            Self::Number(_) => 2,
            Self::Text(_) => 3,
        }
    }

    fn cmp_non_null(&self, other: &Self) -> Ordering {
        match (self, other) {
            (Self::Bool(a), Self::Bool(b)) => a.cmp(b),
            (Self::Number(a), Self::Number(b)) => a.total_cmp(b),
            (Self::Text(a), Self::Text(b)) => a.cmp(b),
            _ => self.type_rank().cmp(&other.type_rank()),
        }
    }
}

/// Stable, type-aware multi-column sort with deterministic null placement.
/// Never mutates original source data; returns a newly ordered `Vec<usize>` of `record_index`es.
pub fn apply_sort(
    table: &TabularData,
    row_indices: &[usize],
    keys: &[SortKey],
    cancel: &CancelToken,
) -> Result<Vec<usize>> {
    if keys.is_empty() || row_indices.len() <= 1 {
        return Ok(row_indices.to_vec());
    }

    for k in keys {
        if k.column >= table.col_count() {
            return Err(SpecioError::OutOfRange(format!(
                "sort column index {} out of range (table has {} columns)",
                k.column,
                table.col_count()
            )));
        }
    }

    let wanted: HashSet<usize> = row_indices.iter().copied().collect();
    let mut keyed_rows: Vec<(usize, Vec<SortScalar>)> = Vec::with_capacity(row_indices.len());

    table.scan_rows(cancel, |rec_idx, get_cell| {
        if wanted.contains(&rec_idx) {
            let scalars = keys
                .iter()
                .map(|k| {
                    let cell = get_cell(k.column);
                    SortScalar::from_cell(&cell)
                })
                .collect();
            keyed_rows.push((rec_idx, scalars));
        }
        Ok(true)
    })?;

    if cancel.is_cancelled() {
        return Err(SpecioError::Cancelled);
    }

    // Rust's `slice::sort_by` is guaranteed stable; ties preserve original source order.
    keyed_rows.sort_by(|(_, a_keys), (_, b_keys)| {
        for (idx, spec) in keys.iter().enumerate() {
            let a = &a_keys[idx];
            let b = &b_keys[idx];
            let ord = match (a.is_null_like(), b.is_null_like()) {
                (true, true) => Ordering::Equal,
                (true, false) => match spec.nulls {
                    NullOrder::Last => Ordering::Greater,
                    NullOrder::First => Ordering::Less,
                },
                (false, true) => match spec.nulls {
                    NullOrder::Last => Ordering::Less,
                    NullOrder::First => Ordering::Greater,
                },
                (false, false) => {
                    let base = a.cmp_non_null(b);
                    match spec.direction {
                        SortDirection::Asc => base,
                        SortDirection::Desc => base.reverse(),
                    }
                }
            };
            if ord != Ordering::Equal {
                return ord;
            }
        }
        Ordering::Equal
    });

    Ok(keyed_rows.into_iter().map(|(rec_idx, _)| rec_idx).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::adapters::delimited::{DelimitedOptions, DelimitedTable};
    use crate::sources::{DataSource, SourceSpec};

    #[test]
    fn stable_numeric_and_multi_column_sort_with_deterministic_nulls() {
        let data =
            "group,val,tag\nB,100,first\nA,20,second\nA,null,third\nA,20,fourth\nB,3,fifth\n";
        let src = DataSource::from_spec(SourceSpec::Buffer {
            name: "sort.csv".into(),
            content: data.into(),
            path: None,
        })
        .unwrap();
        let table = TabularData::Delimited(
            DelimitedTable::open(
                src,
                Some("csv"),
                &DelimitedOptions::default(),
                &CancelToken::new(),
                |_, _, _| {},
            )
            .unwrap(),
        );
        let base: Vec<usize> = (0..table.row_count()).collect();

        // Sort by group ASC, val DESC, nulls LAST ->
        // group A: (20, second), (20, fourth) [stable!], (null, third) [null last!]
        // group B: (100, first), (3, fifth)
        let sorted = apply_sort(
            &table,
            &base,
            &[
                SortKey {
                    column: 0,
                    direction: SortDirection::Asc,
                    nulls: NullOrder::Last,
                },
                SortKey {
                    column: 1,
                    direction: SortDirection::Desc,
                    nulls: NullOrder::Last,
                },
            ],
            &CancelToken::new(),
        )
        .unwrap();
        assert_eq!(sorted, vec![1, 3, 2, 0, 4]);

        // Nulls FIRST puts row 2 ahead of A's non-null values even on DESC
        let nulls_first = apply_sort(
            &table,
            &base,
            &[
                SortKey {
                    column: 0,
                    direction: SortDirection::Asc,
                    nulls: NullOrder::First,
                },
                SortKey {
                    column: 1,
                    direction: SortDirection::Desc,
                    nulls: NullOrder::First,
                },
            ],
            &CancelToken::new(),
        )
        .unwrap();
        assert_eq!(nulls_first, vec![2, 1, 3, 0, 4]);
    }
}
