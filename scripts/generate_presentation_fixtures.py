#!/usr/bin/env python3
"""Generate deterministic XLSX presentation fixtures for ADR-008 (stdlib only).

Writes, under tests/fixtures/xlsx/:

- presentation.xlsx   one sheet per presentation feature (styles, borders, widths, wrap,
                      overflow, frozen panes, hidden rows and columns, merges, number formats...)
- malformed.xlsx      hostile or broken presentation metadata that must degrade safely
- entities.xlsx       an entity-expansion ("billion laughs") DOCTYPE in the worksheet part
- budget_report.xlsx  styled multi-sheet budget forecast (frozen panes, navy header, custom
                      currency and dates, subtotals, footnotes) with synthetic values

Output is byte-for-byte reproducible: zip entries carry a fixed timestamp. Run from the
repository root:

    python3 -I scripts/generate_presentation_fixtures.py
"""
import os
import zipfile
from xml.sax.saxutils import escape, quoteattr

OUT_DIR = "tests/fixtures/xlsx"
NS_MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
NS_REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
REL_BASE = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
FIXED_TIME = (2026, 1, 1, 0, 0, 0)

THEME = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Office Theme">
  <a:themeElements>
    <a:clrScheme name="Office">
      <a:dk1><a:sysClr val="windowText" lastClr="000000"/></a:dk1>
      <a:lt1><a:sysClr val="window" lastClr="FFFFFF"/></a:lt1>
      <a:dk2><a:srgbClr val="44546A"/></a:dk2>
      <a:lt2><a:srgbClr val="E7E6E6"/></a:lt2>
      <a:accent1><a:srgbClr val="4472C4"/></a:accent1>
      <a:accent2><a:srgbClr val="ED7D31"/></a:accent2>
      <a:accent3><a:srgbClr val="A5A5A5"/></a:accent3>
      <a:accent4><a:srgbClr val="FFC000"/></a:accent4>
      <a:accent5><a:srgbClr val="5B9BD5"/></a:accent5>
      <a:accent6><a:srgbClr val="70AD47"/></a:accent6>
      <a:hlink><a:srgbClr val="0563C1"/></a:hlink>
      <a:folHlink><a:srgbClr val="954F72"/></a:folHlink>
    </a:clrScheme>
    <a:fontScheme name="Office"><a:majorFont><a:latin typeface="Calibri Light"/></a:majorFont>
      <a:minorFont><a:latin typeface="Calibri"/></a:minorFont></a:fontScheme>
    <a:fmtScheme name="Office"/>
  </a:themeElements>
</a:theme>
"""


def col_letters(col):
    """1-based column number to letters."""
    out = []
    while col > 0:
        col, rem = divmod(col - 1, 26)
        out.append(chr(65 + rem))
    return "".join(reversed(out))


def ref(row, col):
    return f"{col_letters(col)}{row}"


def color_xml(tag, color):
    """`color` is "RRGGBB", ("theme", n, tint), ("indexed", n) or ("auto",)."""
    if color is None:
        return ""
    if isinstance(color, str):
        return f'<{tag} rgb="FF{color}"/>'
    kind = color[0]
    if kind == "theme":
        tint = f' tint="{color[2]}"' if len(color) > 2 and color[2] else ""
        return f'<{tag} theme="{color[1]}"{tint}/>'
    if kind == "indexed":
        return f'<{tag} indexed="{color[1]}"/>'
    if kind == "auto":
        return f'<{tag} auto="1"/>'
    raise ValueError(color)


class Book:
    """A tiny OOXML writer: a shared style sheet, shared strings and any number of sheets."""

    def __init__(self, default_font=("Calibri", 11, "000000")):
        name, size, color = default_font
        self.fonts = [self._font_xml(name=name, size=size, color=color)]
        self.fills = ['<fill><patternFill patternType="none"/></fill>',
                      '<fill><patternFill patternType="gray125"/></fill>']
        self.borders = ["<border><left/><right/><top/><bottom/><diagonal/></border>"]
        self.numfmts = {}
        self.xfs = ['<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>']
        self.xf_index = {}
        self.strings = []
        self.string_index = {}
        self.sheets = []
        self.default_font_name = name
        self.default_font_size = size

    # -- styles ----------------------------------------------------------------------------
    def _font_xml(self, name=None, size=None, color=None, bold=False, italic=False,
                  underline=None, strike=False):
        parts = []
        if bold:
            parts.append("<b/>")
        if italic:
            parts.append("<i/>")
        if strike:
            parts.append("<strike/>")
        if underline:
            parts.append("<u/>" if underline == "single" else f'<u val="{underline}"/>')
        parts.append(f'<sz val="{size}"/>')
        parts.append(color_xml("color", color))
        parts.append(f'<name val="{escape(name)}"/>')
        return "<font>" + "".join(parts) + "</font>"

    def _intern(self, table, xml):
        if xml in table:
            return table.index(xml)
        table.append(xml)
        return len(table) - 1

    def style(self, font=None, fill=None, border=None, numfmt=None, align=None, pattern="solid"):
        """Return the cellXfs index for a combination; arguments mirror OOXML loosely.

        font:   dict(bold, italic, underline, strike, color, name, size)
        fill:   color spec (solid fill) or None
        border: dict(left=(style, color), right=..., top=..., bottom=..., diagonal=...)
        numfmt: built-in id (int) or a custom format code (str)
        align:  dict(horizontal, vertical, wrapText, indent, textRotation, shrinkToFit)
        """
        font_id = 0
        if font:
            kw = dict(name=self.default_font_name, size=self.default_font_size, color="000000")
            kw.update(font)
            font_id = self._intern(self.fonts, self._font_xml(**kw))
        fill_id = 0
        if fill is not None:
            fill_id = self._intern(
                self.fills,
                f'<fill><patternFill patternType="{pattern}">{color_xml("fgColor", fill)}'
                '<bgColor indexed="64"/></patternFill></fill>')
        border_id = 0
        if border:
            sides = []
            for side in ("left", "right", "top", "bottom", "diagonal"):
                spec = border.get(side)
                if spec:
                    style, color = spec
                    sides.append(f'<{side} style="{style}">{color_xml("color", color)}</{side}>')
                else:
                    sides.append(f"<{side}/>")
            attrs = ' diagonalDown="1"' if border.get("diagonal") else ""
            border_id = self._intern(self.borders, f"<border{attrs}>{''.join(sides)}</border>")
        fmt_id = 0
        if isinstance(numfmt, int):
            fmt_id = numfmt
        elif isinstance(numfmt, str):
            if numfmt not in self.numfmts:
                self.numfmts[numfmt] = 164 + len(self.numfmts)
            fmt_id = self.numfmts[numfmt]
        align_xml = ""
        if align:
            attrs = "".join(f' {k}="{v}"' for k, v in align.items())
            align_xml = f"<alignment{attrs}/>"
        xml = (f'<xf numFmtId="{fmt_id}" fontId="{font_id}" fillId="{fill_id}" '
               f'borderId="{border_id}" xfId="0" applyFont="1" applyFill="1" applyBorder="1"'
               f'{" applyNumberFormat=\"1\"" if fmt_id else ""}'
               f'{" applyAlignment=\"1\"" if align_xml else ""}>{align_xml}</xf>')
        if xml not in self.xf_index:
            self.xf_index[xml] = len(self.xfs)
            self.xfs.append(xml)
        return self.xf_index[xml]

    def styles_xml(self):
        numfmts = ""
        if self.numfmts:
            items = "".join(f'<numFmt numFmtId="{i}" formatCode={quoteattr(code)}/>'
                            for code, i in self.numfmts.items())
            numfmts = f'<numFmts count="{len(self.numfmts)}">{items}</numFmts>'
        return (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
            f'<styleSheet xmlns="{NS_MAIN}">{numfmts}'
            f'<fonts count="{len(self.fonts)}">{"".join(self.fonts)}</fonts>'
            f'<fills count="{len(self.fills)}">{"".join(self.fills)}</fills>'
            f'<borders count="{len(self.borders)}">{"".join(self.borders)}</borders>'
            '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
            f'<cellXfs count="{len(self.xfs)}">{"".join(self.xfs)}</cellXfs>'
            '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>'
            "</styleSheet>\n")

    # -- content ---------------------------------------------------------------------------
    def sst(self, text):
        if text not in self.string_index:
            self.string_index[text] = len(self.strings)
            self.strings.append(text)
        return self.string_index[text]

    def cell_xml(self, r, c, value, style=0):
        """value: str | int | float | bool | None | ("f", formula, cached) | ("e", "#DIV/0!")
        | ("inline", text). None with a style writes a styled blank cell."""
        s = f' s="{style}"' if style else ""
        at = f'r="{ref(r, c)}"{s}'
        if value is None:
            return f"<c {at}/>" if style else ""
        if isinstance(value, bool):
            return f'<c {at} t="b"><v>{1 if value else 0}</v></c>'
        if isinstance(value, (int, float)):
            return f"<c {at}><v>{value!r}</v></c>"
        if isinstance(value, str):
            return f'<c {at} t="s"><v>{self.sst(value)}</v></c>'
        kind = value[0]
        if kind == "inline":
            return f'<c {at} t="inlineStr"><is><t xml:space="preserve">{escape(value[1])}</t></is></c>'
        if kind == "e":
            return f'<c {at} t="e"><v>{escape(value[1])}</v></c>'
        if kind == "f":
            formula, cached = value[1], value[2]
            f = f"<f>{escape(formula)}</f>"
            if cached is None:
                return f"<c {at}>{f}</c>"
            if isinstance(cached, str):
                return f'<c {at} t="str">{f}<v>{escape(cached)}</v></c>'
            return f"<c {at}>{f}<v>{cached!r}</v></c>"
        raise ValueError(value)

    def add_sheet(self, name, cells, cols=None, rows=None, view=None, pane=None, merges=None,
                  fmt=None, state=None, prelude_extra="", tail_extra="", raw=None):
        """cells: {(row, col): value or (value, style)}; rows: {row: dict(ht, customHeight,
        hidden, s)}; cols: [dict(min, max, width, customWidth, hidden, style)];
        view: sheetView attributes; pane: pane attributes; fmt: sheetFormatPr attributes."""
        self.sheets.append(dict(name=name, cells=cells, cols=cols or [], rows=rows or {},
                                view=view or {}, pane=pane, merges=merges or [], fmt=fmt,
                                state=state, prelude_extra=prelude_extra, tail_extra=tail_extra,
                                raw=raw))

    def sheet_xml(self, sh):
        if sh["raw"] is not None:
            return sh["raw"]
        by_row = {}
        for (r, c), spec in sh["cells"].items():
            by_row.setdefault(r, {})[c] = spec
        for r in sh["rows"]:
            by_row.setdefault(r, {})
        row_xml = []
        for r in sorted(by_row):
            attrs = "".join(f' {k}="{v}"' for k, v in sh["rows"].get(r, {}).items())
            cells = []
            for c in sorted(by_row[r]):
                spec = by_row[r][c]
                value, style = spec if (isinstance(spec, tuple) and len(spec) == 2
                                        and isinstance(spec[1], int)
                                        and not isinstance(spec[1], bool)
                                        and spec[0] not in ("f", "e", "inline")) else (spec, 0)
                cells.append(self.cell_xml(r, c, value, style))
            row_xml.append(f'<row r="{r}"{attrs}>{"".join(cells)}</row>')
        view_attrs = "".join(f' {k}="{v}"' for k, v in sh["view"].items())
        pane = ""
        if sh["pane"]:
            pane = "<pane" + "".join(f' {k}="{v}"' for k, v in sh["pane"].items()) + "/>"
        views = f'<sheetViews><sheetView workbookViewId="0"{view_attrs}>{pane}</sheetView></sheetViews>'
        fmt = ""
        if sh["fmt"]:
            fmt = "<sheetFormatPr" + "".join(f' {k}="{v}"' for k, v in sh["fmt"].items()) + "/>"
        cols = ""
        if sh["cols"]:
            items = "".join("<col" + "".join(f' {k}="{v}"' for k, v in col.items()) + "/>"
                            for col in sh["cols"])
            cols = f"<cols>{items}</cols>"
        merges = ""
        if sh["merges"]:
            items = "".join(f'<mergeCell ref="{m}"/>' for m in sh["merges"])
            merges = f'<mergeCells count="{len(sh["merges"])}">{items}</mergeCells>'
        return ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
                f'<worksheet xmlns="{NS_MAIN}" xmlns:r="{NS_REL}">'
                f'{sh["prelude_extra"]}{views}{fmt}{cols}<sheetData>{"".join(row_xml)}</sheetData>'
                f'{merges}{sh["tail_extra"]}</worksheet>\n')

    def write(self, path, theme=True):
        n = len(self.sheets)
        sheet_xml = [self.sheet_xml(sh) for sh in self.sheets]  # interns shared strings first
        overrides = "".join(
            f'<Override PartName="/xl/worksheets/sheet{i}.xml" ContentType="application/'
            'vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
            for i in range(1, n + 1))
        theme_override = ('<Override PartName="/xl/theme/theme1.xml" '
                          'ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/>'
                          if theme else "")
        content_types = (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
            '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
            '<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>'
            f"{theme_override}{overrides}</Types>\n")
        root_rels = (
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            f'<Relationship Id="rId1" Type="{REL_BASE}/officeDocument" Target="xl/workbook.xml"/>'
            "</Relationships>\n")
        sheets = "".join(
            f'<sheet name={quoteattr(sh["name"])} sheetId="{i}" r:id="rId{i}"'
            f'{" state=" + quoteattr(sh["state"]) if sh["state"] else ""}/>'
            for i, sh in enumerate(self.sheets, start=1))
        workbook = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
                    f'<workbook xmlns="{NS_MAIN}" xmlns:r="{NS_REL}">'
                    f"<sheets>{sheets}</sheets></workbook>\n")
        rels = "".join(
            f'<Relationship Id="rId{i}" Type="{REL_BASE}/worksheet" Target="worksheets/sheet{i}.xml"/>'
            for i in range(1, n + 1))
        rels += f'<Relationship Id="rId{n + 1}" Type="{REL_BASE}/styles" Target="styles.xml"/>'
        rels += f'<Relationship Id="rId{n + 2}" Type="{REL_BASE}/sharedStrings" Target="sharedStrings.xml"/>'
        if theme:
            rels += f'<Relationship Id="rId{n + 3}" Type="{REL_BASE}/theme" Target="theme/theme1.xml"/>'
        wb_rels = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
                   '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                   f"{rels}</Relationships>\n")
        sst_items = "".join(f'<si><t xml:space="preserve">{escape(s)}</t></si>' for s in self.strings)
        sst = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
               f'<sst xmlns="{NS_MAIN}" count="{len(self.strings)}" uniqueCount="{len(self.strings)}">'
               f"{sst_items}</sst>\n")

        os.makedirs(os.path.dirname(path), exist_ok=True)
        entries = [("[Content_Types].xml", content_types), ("_rels/.rels", root_rels),
                   ("xl/workbook.xml", workbook), ("xl/_rels/workbook.xml.rels", wb_rels),
                   ("xl/styles.xml", self.styles_xml()), ("xl/sharedStrings.xml", sst)]
        if theme:
            entries.append(("xl/theme/theme1.xml", THEME))
        entries += [(f"xl/worksheets/sheet{i}.xml", xml) for i, xml in enumerate(sheet_xml, 1)]
        with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            for name, data in entries:
                info = zipfile.ZipInfo(name, date_time=FIXED_TIME)
                info.compress_type = zipfile.ZIP_DEFLATED
                zf.writestr(info, data)


def presentation_book():
    b = Book()
    bold = b.style(font=dict(bold=True))

    # 1. Plain: no styles, default sheet view (gridlines on).
    b.add_sheet("Plain", {(1, 1): "Name", (1, 2): "Qty", (2, 1): "Apples", (2, 2): 3,
                          (3, 1): "Pears", (3, 2): 12})

    # 2. NoGrid: gridlines switched off by the author.
    b.add_sheet("NoGrid", {(1, 1): "Gridlines", (1, 2): "off", (2, 1): 1, (2, 2): 2},
                view={"showGridLines": "0"})

    # 3. Borders: one style per row on all four sides, and a conflicting shared edge.
    border_cells = {}
    styles = ["thin", "medium", "thick", "double", "hair", "dashed", "dotted", "mediumDashed",
              "dashDot", "mediumDashDot", "dashDotDot", "mediumDashDotDot", "slantDashDot"]
    for i, st in enumerate(styles, start=1):
        s = b.style(border={side: (st, "C00000" if i % 2 else None)
                            for side in ("left", "right", "top", "bottom")})
        border_cells[(i * 2, 2)] = (st, s)
    a_right = b.style(border={"right": ("thin", "000000")})
    b_left = b.style(border={"left": ("double", "0000FF")})
    border_cells[(30, 1)] = ("A right thin", a_right)
    border_cells[(30, 2)] = ("B left double", b_left)
    border_cells[(32, 3)] = ("diagonal", b.style(border={"diagonal": ("thin", "000000")}))
    b.add_sheet("Borders", border_cells, cols=[dict(min=2, max=2, width=16, customWidth=1)])

    # 4. Fills and fonts: RGB, theme with tint, indexed, automatic, attributes.
    fills = {
        (1, 1): ("Header", b.style(font=dict(bold=True, color="FFFFFF"), fill="243447",
                                   align=dict(horizontal="center"))),
        (2, 1): ("Bold", bold),
        (3, 1): ("Italic", b.style(font=dict(italic=True))),
        (4, 1): ("Underline", b.style(font=dict(underline="single"))),
        (5, 1): ("Double underline", b.style(font=dict(underline="double"))),
        (6, 1): ("Strike", b.style(font=dict(strike=True))),
        (7, 1): ("Red RGB", b.style(font=dict(color="FF0000"))),
        (8, 1): ("Theme accent1", b.style(font=dict(color=("theme", 4)))),
        (9, 1): ("Theme accent1 lighter", b.style(font=dict(color=("theme", 4, "0.39997558519241921")))),
        (10, 1): ("Indexed red", b.style(font=dict(color=("indexed", 10)))),
        (11, 1): ("Auto on navy", b.style(font=dict(color=("auto",)), fill="1F3864")),
        (12, 1): ("Light fill", b.style(fill="D9E1F2")),
        (13, 1): ("Theme fill", b.style(fill=("theme", 9, "0.79998168889431442"))),
        (14, 1): (None, b.style(fill="FFFF00")),  # styled blank with a fill
        (14, 2): (None, b.style(fill="FFFF00")),
        (15, 1): ("Pattern fill", b.style(fill="00B050", pattern="darkGrid")),
        (16, 1): ("Blue input", b.style(font=dict(color="0000FF"))),
        (17, 1): ("Big font", b.style(font=dict(size=18, name="Arial"))),
    }
    b.add_sheet("Fills", fills, cols=[dict(min=1, max=1, width=24, customWidth=1)])

    # 5. Dims: explicit widths and heights, a default width, a hidden-by-zero column.
    dims = {(1, c): col_letters(c) for c in range(1, 7)}
    dims[(2, 1)] = "tall row"
    dims[(3, 1)] = "zero height"
    b.add_sheet("Dims", dims,
                cols=[dict(min=1, max=1, width=2.7109375, customWidth=1),
                      dict(min=2, max=2, width=20.7109375, customWidth=1),
                      dict(min=3, max=4, width=50, customWidth=1),
                      dict(min=5, max=5, width=0, customWidth=1)],
                rows={2: dict(ht=45, customHeight=1), 3: dict(ht=0, customHeight=1)},
                fmt={"defaultColWidth": "12.7109375", "defaultRowHeight": "15"})

    # 6. Wrap: word wrap, explicit newlines, CJK, and a long unbroken string.
    wrap = b.style(align=dict(wrapText=1, vertical="top"))
    b.add_sheet("Wrap", {
        (1, 1): ("A long sentence that has to wrap inside a narrow column of text.", wrap),
        (1, 2): ("line one\nline two\nline three", wrap),
        (1, 3): ("数据分析报告和季度财务预测", wrap),
        (1, 4): ("Supercalifragilisticexpialidocious_unbroken_token", wrap),
        (2, 1): "not wrapped and long enough to overflow into the next cells",
    }, cols=[dict(min=1, max=4, width=14, customWidth=1)])

    # 7. Overflow blockers.
    right = b.style(align=dict(horizontal="right"))
    center = b.style(align=dict(horizontal="center"))
    b.add_sheet("Overflow", {
        (1, 1): "Quarterly financial projection for 2027 (overflows into B:D)",
        (2, 1): "Blocked by the occupied cell in B2",
        (2, 2): "occupied",
        (3, 1): "Blocked by a formula returning an empty string",
        (3, 2): ("f", '""', ""),
        (4, 1): "Blocked by an explicit empty string",
        (4, 2): ("inline", ""),
        (5, 4): ("Right-aligned text overflows to the left", right),
        (6, 3): ("Centered text overflows both ways", center),
        (7, 1): 1234567890.125,
        (8, 1): "Stops at the merged region",
        (9, 1): "Blank styled neighbour still allows overflow",
        (9, 2): (None, b.style(fill="FFFF00")),
    }, merges=["B8:C8"], cols=[dict(min=1, max=4, width=10, customWidth=1)])

    # 8-12. Frozen panes and a split pane.
    def grid(rows, cols, label=""):
        return {(r, c): f"{label}{ref(r, c)}" for r in range(1, rows + 1) for c in range(1, cols + 1)}

    b.add_sheet("FreezeRows", grid(60, 4),
                pane=dict(ySplit=2, topLeftCell="A3", activePane="bottomLeft", state="frozen"))
    b.add_sheet("FreezeCols", grid(5, 40),
                pane=dict(xSplit=2, topLeftCell="C1", activePane="topRight", state="frozen"))
    b.add_sheet("FreezeBoth", grid(80, 30),
                view={"tabSelected": "1"},
                pane=dict(xSplit=1, ySplit=1, topLeftCell="B2", activePane="bottomRight",
                          state="frozen"))
    b.add_sheet("FreezeOrigin", grid(40, 20),
                view={"topLeftCell": "C5"},
                pane=dict(xSplit=1, ySplit=2, topLeftCell="D9", activePane="bottomRight",
                          state="frozen"))
    b.add_sheet("Split", grid(20, 10),
                pane=dict(xSplit=2000, ySplit=1500, topLeftCell="C4", activePane="bottomRight"))

    # 13. Hidden rows and columns, including inside the frozen band.
    b.add_sheet("Hidden", grid(20, 6),
                cols=[dict(min=2, max=2, width=9, hidden=1), dict(min=4, max=4, width=9, hidden=1)],
                rows={2: dict(hidden=1), 6: dict(hidden=1), 7: dict(hidden=1)},
                pane=dict(ySplit=3, topLeftCell="A4", activePane="bottomLeft", state="frozen"))

    # 14. Merges: horizontal title, vertical, rectangular, and one crossing the pane edge.
    title = b.style(font=dict(bold=True, size=14), align=dict(horizontal="center"),
                    border={"bottom": ("medium", "000000")})
    merged = {(1, 1): ("Merged title across A1:D1", title),
              (3, 1): "Vertical A3:A6", (3, 3): ("Block C3:E5", b.style(fill="FCE4D6")),
              (8, 1): "Crosses the frozen edge"}
    for c in range(2, 5):
        merged[(1, c)] = (None, title)
    b.add_sheet("Merges", merged, merges=["A1:D1", "A3:A6", "C3:E5", "A8:B10"],
                pane=dict(xSplit=1, ySplit=8, topLeftCell="B9", activePane="bottomRight",
                          state="frozen"))

    # 15. Sparse and offset used range.
    b.add_sheet("Sparse", {(20, 6): "starts at F20", (21, 7): 42, (200, 26): "lone Z200"})

    # 16. Unicode widths.
    b.add_sheet("Unicode", {(1, 1): "数据分析", (1, 2): "Café", (1, 3): "ｆｕｌｌ",
                            (2, 1): "naïve", (2, 2): "日本語テキスト"})

    # 17. Number formats, including the shapes of a real Brazilian workbook.
    fmts = [
        ("General", 0, 1234.5), ("0", 1, 1234.5), ("0.00", 2, 1234.5), ("#,##0", 3, 1234567.891),
        ("#,##0.00", 4, -1234567.891), ("0%", 9, 0.256), ("0.00%", 10, 0.256),
        ("0.00E+00", 11, 12345.678), ("m/d/yyyy (14)", 14, 46249), ("d-mmm-yy (15)", 15, 46249),
        ("h:mm AM/PM (18)", 18, 0.75), ("m/d/yyyy h:mm (22)", 22, 46249.5), ("@", 49, "text"),
        ('"R$" #,##0.00', '"R$" #,##0.00;-"R$" #,##0.00;"-"', 1234.5),
        ('"R$" zero', '"R$" #,##0.00;-"R$" #,##0.00;"-"', 0),
        ("[Red] negative", '"R$" #,##0.00;[Red]-"R$" #,##0.00;"-"', -42.1),
        ("dd/mm/yyyy", "dd/mm/yyyy", 46249), ("mmm/yy", "mmm/yy", 46249),
        ("yyyy-mm-dd", "yyyy-mm-dd", 46249), ("dddd, d mmmm", "dddd, d mmmm", 46249),
        ("hh:mm:ss", "hh:mm:ss", 0.5208333333),
    ]
    nf = {(1, 1): "Format", (1, 2): "Value"}
    for i, (label, code, value) in enumerate(fmts, start=2):
        nf[(i, 1)] = label
        nf[(i, 2)] = (value, b.style(numfmt=code))
    b.add_sheet("NumFmt", nf, cols=[dict(min=1, max=1, width=22, customWidth=1),
                                     dict(min=2, max=2, width=24, customWidth=1)])

    # 18. A hidden worksheet.
    b.add_sheet("Secret", {(1, 1): "hidden sheet"}, state="hidden")

    # 19. Shared and array formulas, an error and a formula with no cached value (reader parity).
    formulas = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        f'<worksheet xmlns="{NS_MAIN}"><sheetData>'
        '<row r="1"><c r="A1"><v>1</v></c><c r="B1"><f t="shared" ref="B1:B4" si="0">A1*2</f><v>2</v></c>'
        '<c r="C1"><f t="array" ref="C1:C2">A1:A2*10</f><v>10</v></c></row>'
        '<row r="2"><c r="A2"><v>2</v></c><c r="B2"><f t="shared" si="0"/><v>4</v></c><c r="C2"><v>20</v></c></row>'
        '<row r="3"><c r="A3"><v>3</v></c><c r="B3"><f t="shared" si="0"/><v>6</v></c>'
        '<c r="D3" t="e"><f>1/0</f><v>#DIV/0!</v></c></row>'
        '<row r="4"><c r="A4"><v>4</v></c><c r="B4"><f t="shared" si="0"/><v>8</v></c>'
        '<c r="E4"><f>SUM(A1:A4)</f></c><c r="F4" t="str"><f>""</f><v></v></c></row>'
        '</sheetData></worksheet>\n')
    b.add_sheet("Formulas", {}, raw=formulas)
    return b


def malformed_book():
    b = Book()
    ok = b.style(font=dict(bold=True))
    sheet = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        f'<worksheet xmlns="{NS_MAIN}">'
        '<sheetViews><sheetView workbookViewId="0" showGridLines="maybe" topLeftCell="ZZZZZ0">'
        '<pane xSplit="-3" ySplit="99999999" topLeftCell="!!" state="frozen"/></sheetView></sheetViews>'
        '<sheetFormatPr defaultColWidth="NaN" defaultRowHeight="-5"/>'
        '<cols><col min="0" max="99999" width="100000" customWidth="1"/>'
        '<col min="5" max="3" width="10"/><col min="7" max="7" width="-4"/></cols>'
        '<sheetData>'
        f'<row r="1" ht="99999" customHeight="1"><c r="A1" s="999"><v>1</v></c><c r="B1" s="{ok}"><v>2</v></c></row>'
        '<row r="2" ht="abc" hidden="1"><c r="A2" s="-4"><v>4</v></c><c><v>5</v></c></row>'
        '</sheetData>'
        '<mergeCells count="4"><mergeCell ref="D4:B2"/><mergeCell ref="A5:C6"/>'
        '<mergeCell ref="B6:D7"/><mergeCell ref="nonsense"/></mergeCells>'
        '</worksheet>\n')
    b.add_sheet("Broken", {}, raw=sheet)
    return b


def entities_book():
    b = Book()
    lol = "".join(f'<!ENTITY lol{i} "{"&lol%d;" % (i - 1) * 10}">' for i in range(1, 10))
    sheet = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
        f'<!DOCTYPE worksheet [<!ENTITY lol0 "lol">{lol}]>\n'
        f'<worksheet xmlns="{NS_MAIN}">'
        '<sheetViews><sheetView workbookViewId="0" topLeftCell="&lol9;"/></sheetViews>'
        '<sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>&lol9;</t></is></c></row></sheetData>'
        '<mergeCells count="1"><mergeCell ref="&lol9;"/></mergeCells>'
        '</worksheet>\n')
    b.add_sheet("Entities", {}, raw=sheet)
    return b


def budget_report_book():
    """Styled multi-sheet budget forecast (frozen A:C and rows 1-4, gridlines off, navy header,
    blue inputs, currency and date formats, subtotal rows, footnotes) with synthetic values."""
    b = Book(default_font=("Arial", 10, "000000"))
    title = b.style(font=dict(bold=True, size=14, color="000000"))
    note = b.style(font=dict(italic=True, size=9, color="595959"))
    header = b.style(font=dict(bold=True, color="FFFFFF"), fill="1F3864",
                     align=dict(horizontal="center", vertical="center", wrapText=1))
    month = b.style(font=dict(bold=True, color="FFFFFF"), fill="1F3864", numfmt="mmm/yy",
                    align=dict(horizontal="center", vertical="center"))
    blue = b.style(font=dict(color="0000FF"))
    blue_date = b.style(font=dict(color="0000FF"), numfmt="dd/mm/yyyy",
                        align=dict(horizontal="center"))
    blue_int = b.style(font=dict(color="0000FF"), numfmt=1, align=dict(horizontal="center"))
    money = b.style(numfmt='"R$" #,##0.00;-"R$" #,##0.00;"-"')
    sub_label = b.style(font=dict(bold=True), fill="D9E1F2",
                        border={"top": ("thin", "808080")})
    sub_money = b.style(font=dict(bold=True), fill="D9E1F2", numfmt='"R$" #,##0.00;-"R$" #,##0.00;"-"',
                        border={"top": ("thin", "808080")})
    neg_money = b.style(font=dict(bold=True), fill="D9E1F2",
                        numfmt='"R$" #,##0.00;[Red]-"R$" #,##0.00;"-"',
                        border={"top": ("thin", "808080")})

    cells = {(1, 1): ("Quarterly Budget Forecast (Sample)", title),
             (2, 1): ("Summary: synthetic operating forecast across regions and cost centers for layout testing.", note)}
    heads = ["Region", "Cost Center", "Line Item", "Start Date", "Months", "Amount"]
    for c, h in enumerate(heads, start=1):
        cells[(4, c)] = (h, header)
    months = [46266 + 30 * i for i in range(6)]  # serial dates, one per month
    for i, serial in enumerate(months):
        cells[(4, 7 + i)] = (serial, month)
    regions = ["North Region", "South Region"]
    items = ["CLOUD INFRASTRUCTURE HOSTING", "ENTERPRISE SUPPORT LICENSE",
             "OFFICE EQUIPMENT REFRESH", "SECURITY AUDIT RETAINER",
             "DATA PIPELINE STORAGE", "REGIONAL TRAINING PROGRAM"]
    row = 5
    for i in range(18):
        cells[(row, 1)] = (regions[i % 2], blue)
        cells[(row, 2)] = ("Ops-A" if i % 3 else "Shared Services", blue)
        cells[(row, 3)] = (items[i % len(items)], blue)
        cells[(row, 4)] = (46000 + 17 * i, blue_date)
        cells[(row, 5)] = (3 + i % 7, blue_int)
        cells[(row, 6)] = (round(49.9 + 37.35 * i, 2), money)
        for m in range(6):
            cells[(row, 7 + m)] = (round((49.9 + 37.35 * i) / (3 + i % 7), 2) if m < 3 + i % 7 else 0,
                                   money)
        row += 1
    for label, style_val in (("Subtotal North", sub_money), ("Subtotal South", sub_money),
                             ("Total Forecast", sub_money), ("Net Variance", neg_money)):
        cells[(row, 1)] = (label, sub_label)
        for c in range(2, 7):
            cells[(row, c)] = (None, sub_label)
        for m in range(6):
            cells[(row, 7 + m)] = (("f", f"SUM({col_letters(7 + m)}5:{col_letters(7 + m)}22)",
                                    -120.5 if label == "Net Variance" else 812.25 + m), style_val)
        row += 1
    row += 1
    for text in ("Note: each row lists a synthetic project item; every value in this workbook is generated.",
                 "Forecast: planned commitments only; unapproved proposals are excluded from monthly totals.",
                 "Negative variances use a [Red] section in the source number format."):
        cells[(row, 1)] = (text, note)
        row += 1
    widths = [13, 15, 38, 12, 12, 9, 10, 9, 13, 10, 10, 11]
    b.add_sheet("Forecast", cells,
                cols=[dict(min=i, max=i, width=w, customWidth=1) for i, w in enumerate(widths, 1)],
                rows={4: dict(ht=30, customHeight=1)},
                view={"showGridLines": "0"},
                pane=dict(xSplit=3, ySplit=4, topLeftCell="D5", activePane="bottomRight",
                          state="frozen"))
    rec = {(1, 1): ("Recurring Services (Sample)", title), (4, 1): ("Service", header),
           (4, 2): ("Description", header), (4, 3): ("Monthly Cost", header)}
    for i, (item, desc, val) in enumerate([("Hosting", "Managed cluster tier", 99.9),
                                            ("Monitoring", "Metrics and alerting", 210.35),
                                            ("Backups", "Offsite archive plan", 89.0)], start=5):
        rec[(i, 1)] = (item, blue)
        rec[(i, 2)] = (desc, blue)
        rec[(i, 3)] = (val, money)
    b.add_sheet("Recurring", rec,
                cols=[dict(min=1, max=1, width=18, customWidth=1),
                      dict(min=2, max=2, width=26, customWidth=1),
                      dict(min=3, max=3, width=13, customWidth=1)],
                view={"showGridLines": "0"},
                pane=dict(ySplit=4, topLeftCell="A5", activePane="bottomLeft", state="frozen"))
    b.add_sheet("Summary", {(1, 1): ("Funding Summary (Sample)", title), (4, 1): ("Month", header),
                            (4, 2): ("Source", header), (4, 3): ("Allocation", header),
                            (5, 1): (46266, blue_date), (5, 2): ("Operating Grant", blue),
                            (5, 3): (5000.0, money)},
                cols=[dict(min=1, max=1, width=12, customWidth=1),
                      dict(min=2, max=2, width=40, customWidth=1),
                      dict(min=3, max=3, width=14, customWidth=1)],
                view={"showGridLines": "0"},
                pane=dict(ySplit=4, topLeftCell="A5", activePane="bottomLeft", state="frozen"))
    return b


def main():
    presentation_book().write(os.path.join(OUT_DIR, "presentation.xlsx"))
    malformed_book().write(os.path.join(OUT_DIR, "malformed.xlsx"))
    entities_book().write(os.path.join(OUT_DIR, "entities.xlsx"))
    budget_report_book().write(os.path.join(OUT_DIR, "budget_report.xlsx"))
    for name in sorted(os.listdir(OUT_DIR)):
        print(f"wrote {os.path.join(OUT_DIR, name)} ({os.path.getsize(os.path.join(OUT_DIR, name))} bytes)")


if __name__ == "__main__":
    main()
