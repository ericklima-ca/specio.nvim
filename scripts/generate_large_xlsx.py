#!/usr/bin/env python3
"""Generate a deterministic, large, *styled* .xlsx workbook for Workbook view benchmarks.

Python stdlib only. The workbook deliberately carries the presentation metadata that a real
Excel-authored file carries (shared strings, a cellXfs style table with every data cell
referencing it, explicit column widths, a frozen header pane, custom row heights, and merged
regions), so the same input can be measured before and after source-presentation support lands.

Sheets:
  1. "Data"    -- `--rows` x `--cols` mixed-type grid: header row, ints, shared strings, floats,
                  date serials, a long description every 10th row, and a formula column.
  2. "Merged"  -- `--merge-rows` rows x 12 columns where every other row holds 2x2 merged blocks.
  3. "Wide"    -- `--wide-rows` rows x `--wide-cols` columns of short values (horizontal paging).
  4+. "Data2".. -- `--data-sheets` - 1 more copies of "Data" (memory of many loaded sheets).

Usage:
  python3 scripts/generate_large_xlsx.py OUT.xlsx [--rows 50000] [--cols 20]
         [--merge-rows 4000] [--wide-rows 2000] [--wide-cols 200] [--data-sheets 1]
"""
import argparse
import zipfile
from xml.sax.saxutils import escape

NS_MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
NS_REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

STYLES = f"""<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="{NS_MAIN}">
  <numFmts count="1"><numFmt numFmtId="164" formatCode="#,##0.00"/></numFmts>
  <fonts count="2">
    <font><sz val="11"/><color theme="1"/><name val="Calibri"/><family val="2"/></font>
    <font><b/><sz val="11"/><color rgb="FFFFFFFF"/><name val="Calibri"/><family val="2"/></font>
  </fonts>
  <fills count="3">
    <fill><patternFill patternType="none"/></fill>
    <fill><patternFill patternType="gray125"/></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FF243447"/><bgColor indexed="64"/></patternFill></fill>
  </fills>
  <borders count="2">
    <border><left/><right/><top/><bottom/><diagonal/></border>
    <border><left/><right/><top/><bottom style="thin"><color indexed="64"/></bottom><diagonal/></border>
  </borders>
  <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
  <cellXfs count="6">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
    <xf numFmtId="0" fontId="1" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1"><alignment horizontal="center"/></xf>
    <xf numFmtId="14" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
    <xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0" applyAlignment="1"><alignment wrapText="1" vertical="top"/></xf>
    <xf numFmtId="0" fontId="0" fillId="0" borderId="1" xfId="0" applyBorder="1"><alignment horizontal="center" vertical="center"/></xf>
  </cellXfs>
  <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>
"""

S_DEFAULT, S_HEADER, S_DATE, S_MONEY, S_WRAP, S_MERGED = 0, 1, 2, 3, 4, 5

CATEGORIES = ["Electronics", "Accessories", "Audio", "Office", "Storage", "Networking"]
REGIONS = ["North", "South", "East", "West"]


def col_letters(col0: int) -> str:
    out = []
    n = col0 + 1
    while n > 0:
        n, rem = divmod(n - 1, 26)
        out.append(chr(65 + rem))
    return "".join(reversed(out))


class SharedStrings:
    def __init__(self):
        self.index = {}
        self.items = []
        self.refs = 0

    def idx(self, s: str) -> int:
        self.refs += 1
        i = self.index.get(s)
        if i is None:
            i = len(self.items)
            self.index[s] = i
            self.items.append(s)
        return i

    def xml(self) -> str:
        body = "".join(f"<si><t xml:space=\"preserve\">{escape(s)}</t></si>" for s in self.items)
        return (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            f'<sst xmlns="{NS_MAIN}" count="{self.refs}" uniqueCount="{len(self.items)}">{body}</sst>'
        )


def sheet_xml(dim_ref, rows_xml, cols_xml="", pane_xml="", merges=None, show_grid=True):
    grid_attr = "" if show_grid else ' showGridLines="0"'
    merge_xml = ""
    if merges:
        merge_xml = f'<mergeCells count="{len(merges)}">' + "".join(
            f'<mergeCell ref="{m}"/>' for m in merges
        ) + "</mergeCells>"
    return "".join(
        [
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>',
            f'<worksheet xmlns="{NS_MAIN}" xmlns:r="{NS_REL}">',
            f'<dimension ref="{dim_ref}"/>',
            f'<sheetViews><sheetView workbookViewId="0"{grid_attr}>{pane_xml}</sheetView></sheetViews>',
            '<sheetFormatPr defaultRowHeight="15"/>',
            cols_xml,
            "<sheetData>",
            *rows_xml,
            "</sheetData>",
            merge_xml,
            "</worksheet>",
        ]
    )


def build_data_sheet(sst: SharedStrings, rows: int, cols: int) -> str:
    rows_xml = []
    header = []
    for c in range(cols):
        ref = f"{col_letters(c)}1"
        header.append(f'<c r="{ref}" s="{S_HEADER}" t="s"><v>{sst.idx(f"Field {c + 1}")}</v></c>')
    rows_xml.append(f'<row r="1" ht="20" customHeight="1">{"".join(header)}</row>')

    for r in range(2, rows + 2):
        cells = []
        long_row = (r % 10) == 0
        for c in range(cols):
            ref = f"{col_letters(c)}{r}"
            kind = c % 6
            if c == 0:
                cells.append(f'<c r="{ref}"><v>{r - 1}</v></c>')
            elif kind == 1:
                cells.append(f'<c r="{ref}" t="s"><v>{sst.idx(CATEGORIES[(r + c) % len(CATEGORIES)])}</v></c>')
            elif kind == 2:
                cells.append(f'<c r="{ref}" s="{S_MONEY}"><v>{((r * 13 + c) % 99900) / 100.0}</v></c>')
            elif kind == 3:
                cells.append(f'<c r="{ref}" s="{S_DATE}"><v>{45000 + (r % 730)}</v></c>')
            elif kind == 4:
                if long_row:
                    text = (
                        f"Row {r} observation: shipment delayed at {REGIONS[r % 4]} hub; "
                        "customer notified and replacement scheduled"
                    )
                    cells.append(f'<c r="{ref}" s="{S_WRAP}" t="s"><v>{sst.idx(text)}</v></c>')
                else:
                    cells.append(f'<c r="{ref}" t="s"><v>{sst.idx(REGIONS[(r + c) % 4])}</v></c>')
            else:
                # Formula with a stored cached value, referencing the price column to its left.
                left = col_letters(c - 3) if c >= 3 else "A"
                cached = ((r * 13 + c - 3) % 99900) / 100.0 * 2
                cells.append(f'<c r="{ref}" s="{S_MONEY}"><f>{left}{r}*2</f><v>{cached}</v></c>')
        ht = ' ht="45" customHeight="1"' if long_row else ""
        rows_xml.append(f'<row r="{r}"{ht}>{"".join(cells)}</row>')

    widths = "".join(
        f'<col min="{c + 1}" max="{c + 1}" width="{36 if c % 6 == 4 else 12.7109375}" customWidth="1"/>'
        for c in range(cols)
    )
    pane = '<pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/>'
    return sheet_xml(
        f"A1:{col_letters(cols - 1)}{rows + 1}",
        rows_xml,
        cols_xml=f"<cols>{widths}</cols>",
        pane_xml=pane,
    )


def build_merged_sheet(sst: SharedStrings, rows: int) -> str:
    cols = 12
    rows_xml = []
    merges = []
    r = 1
    while r <= rows:
        if r % 2 == 1:
            cells = []
            for c in range(0, cols, 2):
                ref = f"{col_letters(c)}{r}"
                cells.append(f'<c r="{ref}" s="{S_MERGED}" t="s"><v>{sst.idx(f"Block {r}-{c}")}</v></c>')
                cells.append(f'<c r="{col_letters(c + 1)}{r}" s="{S_MERGED}"/>')
                if r + 1 <= rows:
                    merges.append(f"{ref}:{col_letters(c + 1)}{r + 1}")
            rows_xml.append(f'<row r="{r}">{"".join(cells)}</row>')
        else:
            cells = "".join(f'<c r="{col_letters(c)}{r}" s="{S_MERGED}"/>' for c in range(cols))
            rows_xml.append(f'<row r="{r}">{cells}</row>')
        r += 1
    return sheet_xml(f"A1:{col_letters(cols - 1)}{rows}", rows_xml, merges=merges, show_grid=False)


def build_wide_sheet(rows: int, cols: int) -> str:
    rows_xml = []
    for r in range(1, rows + 1):
        cells = "".join(f'<c r="{col_letters(c)}{r}"><v>{(r * 31 + c) % 1000}</v></c>' for c in range(cols))
        rows_xml.append(f'<row r="{r}">{cells}</row>')
    pane = '<pane xSplit="1" ySplit="1" topLeftCell="B2" activePane="bottomRight" state="frozen"/>'
    return sheet_xml(f"A1:{col_letters(cols - 1)}{rows}", rows_xml, pane_xml=pane)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out")
    ap.add_argument("--rows", type=int, default=50000)
    ap.add_argument("--cols", type=int, default=20)
    ap.add_argument("--merge-rows", type=int, default=4000)
    ap.add_argument("--wide-rows", type=int, default=2000)
    ap.add_argument("--wide-cols", type=int, default=200)
    ap.add_argument("--data-sheets", type=int, default=1)
    args = ap.parse_args()

    sst = SharedStrings()
    sheets = [
        ("Data", build_data_sheet(sst, args.rows, args.cols)),
        ("Merged", build_merged_sheet(sst, args.merge_rows)),
        ("Wide", build_wide_sheet(args.wide_rows, args.wide_cols)),
    ]
    if args.data_sheets > 1:
        data_xml = sheets[0][1]
        sheets += [(f"Data{i}", data_xml) for i in range(2, args.data_sheets + 1)]

    overrides = "".join(
        f'<Override PartName="/xl/worksheets/sheet{i}.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        for i in range(1, len(sheets) + 1)
    )
    content_types = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/styles.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
        '<Override PartName="/xl/sharedStrings.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>'
        f"{overrides}</Types>"
    )
    root_rels = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" '
        'Target="xl/workbook.xml"/></Relationships>'
    )
    sheet_entries = "".join(
        f'<sheet name="{escape(name)}" sheetId="{i}" r:id="rId{i}"/>' for i, (name, _) in enumerate(sheets, 1)
    )
    workbook = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        f'<workbook xmlns="{NS_MAIN}" xmlns:r="{NS_REL}"><sheets>{sheet_entries}</sheets></workbook>'
    )
    n = len(sheets)
    wb_rels = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        + "".join(
            f'<Relationship Id="rId{i}" '
            'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" '
            f'Target="worksheets/sheet{i}.xml"/>'
            for i in range(1, n + 1)
        )
        + f'<Relationship Id="rId{n + 1}" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
        + f'<Relationship Id="rId{n + 2}" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" '
        'Target="sharedStrings.xml"/></Relationships>'
    )

    with zipfile.ZipFile(args.out, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("[Content_Types].xml", content_types)
        zf.writestr("_rels/.rels", root_rels)
        zf.writestr("xl/workbook.xml", workbook)
        zf.writestr("xl/_rels/workbook.xml.rels", wb_rels)
        zf.writestr("xl/styles.xml", STYLES)
        for i, (_, xml) in enumerate(sheets, 1):
            zf.writestr(f"xl/worksheets/sheet{i}.xml", xml)
        zf.writestr("xl/sharedStrings.xml", sst.xml())


if __name__ == "__main__":
    main()
