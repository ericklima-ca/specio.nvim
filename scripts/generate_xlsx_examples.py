#!/usr/bin/env python3
"""Generate deterministic multi-sheet OOXML .xlsx example workbooks using Python stdlib only."""
import os
import zipfile
from xml.sax.saxutils import escape

CONTENT_TYPES = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
  <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
  {sheet_overrides}
</Types>
"""

ROOT_RELS = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>
"""

STYLES = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <fonts count="1"><font><name val="Calibri"/></font></fonts>
  <fills count="1"><fill><patternFill patternType="none"/></fill></fills>
  <borders count="1"><border/></borders>
  <cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellXfs>
</styleSheet>
"""


def col_letters(col_1based: int) -> str:
    s = []
    n = col_1based
    while n > 0:
        n, rem = divmod(n - 1, 26)
        s.append(chr(65 + rem))
    return "".join(reversed(s))


def cell_xml(ref: str, value=None, formula=None, kind=None) -> str:
    if kind == "err":
        f_tag = f"<f>{escape(formula)}</f>" if formula else ""
        return f'<c r="{ref}" t="e">{f_tag}<v>{escape(str(value))}</v></c>'
    if kind == "bool":
        f_tag = f"<f>{escape(formula)}</f>" if formula else ""
        v_tag = f"<v>{1 if value else 0}</v>" if value is not None else ""
        return f'<c r="{ref}" t="b">{f_tag}{v_tag}</c>'
    if kind == "str" or isinstance(value, str):
        if formula:
            v_tag = f"<v>{escape(value)}</v>" if value is not None else ""
            return f'<c r="{ref}" t="str"><f>{escape(formula)}</f>{v_tag}</c>'
        return f'<c r="{ref}" t="inlineStr"><is><t>{escape(value)}</t></is></c>'
    if formula:
        v_tag = f"<v>{value}</v>" if value is not None else ""
        return f'<c r="{ref}"><f>{escape(formula)}</f>{v_tag}</c>'
    if value is None:
        return ""
    return f'<c r="{ref}"><v>{value}</v></c>'


def sheet_xml(rows: dict, merges: list | None = None) -> str:
    row_blocks = []
    for r in sorted(rows.keys()):
        cells = []
        for c in sorted(rows[r].keys()):
            spec = rows[r][c]
            ref = f"{col_letters(c)}{r}"
            if isinstance(spec, tuple):
                val, form, knd = spec
                xml = cell_xml(ref, value=val, formula=form, kind=knd)
            else:
                xml = cell_xml(ref, value=spec)
            if xml:
                cells.append(xml)
        if cells:
            row_blocks.append(f'    <row r="{r}">{"".join(cells)}</row>')
    body = "\n".join(row_blocks)
    merge_block = ""
    if merges:
        tags = "\n".join(f'    <mergeCell ref="{escape(m)}"/>' for m in merges)
        merge_block = f'  <mergeCells count="{len(merges)}">\n{tags}\n  </mergeCells>\n'
    return (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">\n'
        f"  <sheetData>\n{body}\n  </sheetData>\n"
        f"{merge_block}"
        "</worksheet>\n"
    )


def build_workbook(out_path: str, sheets: list):
    overrides = "\n  ".join(
        f'<Override PartName="/xl/worksheets/sheet{i}.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        for i in range(1, len(sheets) + 1)
    )
    sheet_tags = "\n    ".join(
        f'<sheet name="{escape(name)}" sheetId="{i}" r:id="rId{i}"/>'
        for i, (name, *_) in enumerate(sheets, start=1)
    )
    rel_tags = "\n  ".join(
        f'<Relationship Id="rId{i}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet{i}.xml"/>'
        for i in range(1, len(sheets) + 1)
    )
    style_rid = len(sheets) + 1

    wb_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\n'
        f"  <sheets>\n    {sheet_tags}\n  </sheets>\n"
        "</workbook>\n"
    )
    wb_rels = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\n'
        f"  {rel_tags}\n"
        f'  <Relationship Id="rId{style_rid}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>\n'
        "</Relationships>\n"
    )

    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("[Content_Types].xml", CONTENT_TYPES.format(sheet_overrides=overrides))
        zf.writestr("_rels/.rels", ROOT_RELS)
        zf.writestr("xl/workbook.xml", wb_xml)
        zf.writestr("xl/_rels/workbook.xml.rels", wb_rels)
        zf.writestr("xl/styles.xml", STYLES)
        for i, sheet_spec in enumerate(sheets, start=1):
            rows = sheet_spec[1]
            merges = sheet_spec[2] if len(sheet_spec) > 2 else None
            zf.writestr(f"xl/worksheets/sheet{i}.xml", sheet_xml(rows, merges))


def main():
    # Sheet 1: Sales (A1:G10) with formulas, cached results, booleans, and one #DIV/0! error
    sales_items = [
        ("Laptop Pro 14", "Electronics", 120, 999.00, True, "2026-11-15"),
        ("4K Monitor", "Electronics", 84, 249.50, True, "2026-11-20"),
        ("Mechanical Keyboard", "Accessories", 210, 89.00, True, "2026-11-22"),
        ("Studio Headset", "Audio", 150, 59.00, True, "2026-11-25"),
        ("Wireless Mouse", "Accessories", 300, 39.00, True, "2026-11-28"),
        ("Thunderbolt Dock", "Accessories", 45, 199.00, True, "2026-12-01"),
        ("Discontinued Cable", "Accessories", 0, 14.50, False, "2026-10-10"),
    ]
    sales_rows = {
        1: {
            1: "Product",
            2: "Category",
            3: "Units",
            4: "Price",
            5: "Revenue",
            6: "Active",
            7: "Updated",
        }
    }
    total_units = 0
    total_rev = 0.0
    for idx, (prod, cat, units, price, active, dt) in enumerate(sales_items, start=2):
        rev = round(units * price, 2)
        total_units += units
        total_rev += rev
        sales_rows[idx] = {
            1: prod,
            2: cat,
            3: units,
            4: price,
            5: (rev, f"C{idx}*D{idx}", None),
            6: (active, None, "bool"),
            7: dt,
        }
    sales_rows[9] = {
        1: "Total",
        3: (total_units, "SUM(C2:C8)", None),
        4: (round(sum(x[3] for x in sales_items) / len(sales_items), 2), "AVERAGE(D2:D8)", None),
        5: (round(total_rev, 2), "SUM(E2:E8)", None),
    }
    sales_rows[10] = {
        1: "Unit Margin Check",
        3: 0,
        5: ("#DIV/0!", "E8/C8", "err"),
    }

    # Sheet 2: Expenses (A1:F7)
    exp_items = [
        ("Cloud Infrastructure", "Engineering", 42000, 44850, True),
        ("Design Tooling", "Product", 8500, 7900, True),
        ("Travel & Conferences", "Sales", 19000, 22400, True),
        ("Hardware Refresh", "Operations", 31000, 28150, False),
        ("Security Audits", "Security", 15000, 15000, True),
    ]
    exp_rows = {
        1: {1: "Department Item", 2: "Team", 3: "Budget", 4: "Actual", 5: "Variance", 6: "Approved"}
    }
    for idx, (item, team, bud, act, appr) in enumerate(exp_items, start=2):
        exp_rows[idx] = {
            1: item,
            2: team,
            3: bud,
            4: act,
            5: (act - bud, f"D{idx}-C{idx}", None),
            6: (appr, None, "bool"),
        }
    exp_rows[7] = {
        1: "Total",
        3: (sum(x[2] for x in exp_items), "SUM(C2:C6)", None),
        4: (sum(x[3] for x in exp_items), "SUM(D2:D6)", None),
        5: (sum(x[3] - x[2] for x in exp_items), "SUM(E2:E6)", None),
    }

    # Sheet 3: OffsetSummary — starts at C3 with merged banner (C3:F3), vertical merge (D5:D6), sparse gaps & uncached formula
    offset_rows = {
        3: {3: "Q4 Executive Summary"},
        4: {3: "KPI", 4: "Region", 6: "Value"},
        5: {3: "Gross Revenue", 4: "Global", 6: (round(total_rev, 2), "Sales!E9", None)},
        6: {3: "Total Expenses", 6: (sum(x[3] for x in exp_items), "Expenses!D7", None)},
        8: {
            3: "Net Operating Surplus",
            4: "Global",
            6: (round(total_rev - sum(x[3] for x in exp_items), 2), "F5-F6", None),
        },
        9: {
            3: "Uncached Forecast Formula",
            4: "Q1-Next",
            6: (None, "F8*1.15", None),  # Formula with NO cached value stored!
        },
    }
    offset_merges = ["C3:F3", "D5:D6"]

    # Sheet 4: EmptyNotes
    empty_rows = {}

    out_file = "examples/financial_report.xlsx"
    build_workbook(
        out_file,
        [
            ("Sales", sales_rows),
            ("Expenses", exp_rows),
            ("OffsetSummary", offset_rows, offset_merges),
            ("EmptyNotes", empty_rows),
        ],
    )
    print(f"Generated {out_file} (4 sheets)")


if __name__ == "__main__":
    main()
