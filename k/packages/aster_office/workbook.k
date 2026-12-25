namespace office;
import std;
import math;
import json;
import encoding.xml;
import archive.zip;
import .container;
import .markup;
import .formula;

const XL = "http://schemas.openxmlformats.org/spreadsheetml/2006/main";

fn styles(grid: const formula::Grid&) -> u8[>..] {
    var body = str(opc::XML, "<styleSheet xmlns=\"", XL, "\"><numFmts count=\"", grid.styles.len, "\">");
    for style, i in grid.styles {
        format(body, "<numFmt numFmtId=\"", 164 + i, "\" formatCode=\"", escaped(formula::get(grid, style), true)[..], "\"/>");
    }
    body.append("""</numFmts><fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>""");
    format(body, "<cellXfs count=\"", grid.styles.len + 1, "\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/>");
    for i in grid.styles.len { format(body, "<xf numFmtId=\"", 164 + i, "\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\" applyNumberFormat=\"1\"/>"); }
    body.append("""</cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>""");
    return body;
}

fn render_cell(row: u8[>..]&, grid: const formula::Grid&, item: const formula::Cell&) {
    format(row, "<c r=\"", formula::address(item.location)[..], "\"");
    if item.style > 0 { format(row, " s=\"", item.style, "\""); }
    if item.kind == formula::MISSING { row.append("/>"); return; }
    if item.kind == formula::TEXT {
        row.append(" t=\"inlineStr\"><is><t xml:space=\"preserve\">");
        xml::escape_text(formula::get(grid, item.span), row);
        row.append("</t></is></c>");
        return;
    }
    format(row, " t=\"", if item.kind == formula::BOOLEAN { "b" } else { "n" }, "\">");
    if item.kind == formula::EXPRESSION {
        row.append("<f>");
        xml::escape_text(formula::get(grid, item.span), row);
        row.append("</f>");
    }
    row.append("<v>");
    if item.number == floor(item.number) && item.number >= -9e15 && item.number <= 9e15 { format(row, item.number as i64); }
    else { json::format_number(row, item.number); }
    row.append("</v></c>");
}

fn sheet_file(grid: const formula::Grid&, n: i64) -> u8[>..] {
    var body = str(opc::XML, "<worksheet xmlns=\"", XL, "\"><sheetData>");
    var order: i64[>..] = [];
    for item, i in grid.cells { if item.location / formula::STRIDE == n { order.push(i); } }
    sort(order[..]) { a, b => grid.cells[a].location < grid.cells[b].location }
    var last = -1;
    for id in order {
        let cell = grid.cells[id];
        let row = (cell.location % formula::STRIDE) / formula::COLUMNS + 1;
        if last != row {
            if last > 0 { body.append("</row>"); }
            format(body, "<row r=\"", row, "\">");
            last = row;
        }
        render_cell(body, grid, cell);
    }
    if last > 0 { body.append("</row>"); }
    body.append("</sheetData></worksheet>");
    return body;
}

fn xlsx(sheets: json::Node?, output: u8[>..]&) -> bool {
    var grid = formula::Grid { .. };
    if !formula::load(grid, sheets) || !formula::calculate(grid) { return false; }
    var book = zip::Writer { .. };
    var data = str(opc::XML, "<workbook xmlns=\"", XL, "\" xmlns:r=\"", opc::R, "\"><sheets>");
    var rels: u8[>..] = [];
    var types = opc::override("xl/workbook.xml", "spreadsheetml.sheet.main");
    for item, i in grid.sheets {
        let path = str("worksheets/sheet", i + 1, ".xml");
        let key = str("xl/", path[..]);
        if !opc::add(book, key, sheet_file(grid, i)) { return false; }
        let title = escaped(formula::get(grid, item), true);
        format(data, "<sheet name=\"", title[..], "\" sheetId=\"", i + 1, "\" r:id=\"rId", i + 1, "\"/>");
        rels.append(opc::relation(i + 1, "worksheet", path));
        types.append(opc::override(key, "spreadsheetml.worksheet"));
    }
    data.append("</sheets><calcPr calcId=\"191029\" fullCalcOnLoad=\"1\"/></workbook>");
    rels.append(opc::relation(grid.sheets.len + 1, "styles", "styles.xml"));
    types.append(opc::override("xl/styles.xml", "spreadsheetml.styles"));
    return opc::add(book, "xl/workbook.xml", data) && opc::add(book, "xl/styles.xml", styles(grid)) &&
        opc::add(book, "xl/_rels/workbook.xml.rels", opc::relations(rels)) && opc::finalize(book, "xl/workbook.xml", types, output);
}
