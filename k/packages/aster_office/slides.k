// PresentationML with a shared layout and master. Every text block occupies
// its own measured band. Charts are embedded as local PNG parts.
namespace office;
import std;
import json;
import archive.zip;
import .container;
import .markup;
import .raster;

const PRESENTATION_NS = """ xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" """;
const COLOR_MAP = """<p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>""";
const TREE = """<p:cSld><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>""";
const END_TREE = "</p:spTree></p:cSld>";
const INHERIT = "<p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>";

fn palette() -> u8[>..] {
    var theme = str(opc::XML, """<a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Aster"><a:themeElements><a:clrScheme name="Aster">""");
    let colors = ["142237","FFFFFF","39475E","F4F8FA","14646F","CF6536","3757A3","568642","785191","B5892D","154A93","6E4B92"];
    for role, i in ["dk1","lt1","dk2","lt2","accent1","accent2","accent3","accent4","accent5","accent6","hlink","folHlink"] {
        format(theme, "<a:", role, "><a:srgbClr val=\"", colors[i], "\"/></a:", role, ">");
    }
    theme.append("</a:clrScheme><a:fontScheme name=\"Aster\">");
    for family in ["majorFont", "minorFont"] {
        format(theme, "<a:", family, ">", """<a:latin typeface="Aptos"/><a:ea typeface=""/><a:cs typeface=""/>""", "</a:", family, ">");
    }
    let fill = """<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>""";
    theme.append("</a:fontScheme><a:fmtScheme name=\"Aster\"><a:fillStyleLst>");
    for _ in 3 { theme.append(fill); }
    theme.append("</a:fillStyleLst><a:lnStyleLst>");
    for weight in [6350,12700,19050] { format(theme, "<a:ln w=\"", weight, "\">", fill, "</a:ln>"); }
    theme.append("</a:lnStyleLst><a:effectStyleLst>");
    for _ in 3 { theme.append("<a:effectStyle><a:effectLst/></a:effectStyle>"); }
    theme.append("</a:effectStyleLst><a:bgFillStyleLst>");
    for _ in 3 { theme.append(fill); }
    theme.append("</a:bgFillStyleLst></a:fmtScheme></a:themeElements></a:theme>");
    return theme;
}

fn layout(file: zip::Writer&, types: u8[>..]&) -> bool {
    let master = str(opc::XML, "<p:sldMaster", PRESENTATION_NS, ">", TREE, END_TREE, COLOR_MAP,
        """<p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rId1"/></p:sldLayoutIdLst><p:txStyles><p:titleStyle/><p:bodyStyle/><p:otherStyle/></p:txStyles></p:sldMaster>""");
    let template = str(opc::XML, "<p:sldLayout", PRESENTATION_NS, "type=\"blank\" preserve=\"1\">", TREE, END_TREE, INHERIT, "</p:sldLayout>");
    let edges = str(opc::relation(1, "slideLayout", "../slideLayouts/slideLayout1.xml")[..], opc::relation(2, "theme", "../theme/theme1.xml")[..]);
    types.append(opc::override("ppt/slideMasters/slideMaster1.xml", "presentationml.slideMaster")[..]);
    types.append(opc::override("ppt/slideLayouts/slideLayout1.xml", "presentationml.slideLayout")[..]);
    types.append(opc::override("ppt/theme/theme1.xml", "theme")[..]);
    return opc::add(file, "ppt/theme/theme1.xml", palette()) &&
        opc::add(file, "ppt/slideMasters/slideMaster1.xml", master) &&
        opc::add(file, "ppt/slideMasters/_rels/slideMaster1.xml.rels", opc::relations(edges)) &&
        opc::add(file, "ppt/slideLayouts/slideLayout1.xml", template) &&
        opc::add(file, "ppt/slideLayouts/_rels/slideLayout1.xml.rels", opc::relations(opc::relation(1,"slideMaster","../slideMasters/slideMaster1.xml")));
}

fn geometry(out: u8[>..]&, x: i64, y: i64, w: i64, h: i64) {
    format(out, "<p:spPr><a:xfrm><a:off x=\"", x, "\" y=\"", y, "\"/><a:ext cx=\"", w, "\" cy=\"", h,
        "\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom><a:noFill/><a:ln><a:noFill/></a:ln></p:spPr>");
}

fn textbox(out: u8[>..]&, index: i64, value: const u8[:]) {
    let title = index == 0;
    let size = if title { if length(value) <= 20 { 3200 } else { 2000 } } else if length(value) <= 42 { 2200 } else { 1500 };
    format(out, "<p:sp><p:nvSpPr><p:cNvPr id=\"", 2 + index, "\" name=\"",
        if title { "Title" } else { "Body" }, " ", index, "\"/><p:cNvSpPr/><p:nvPr>",
        if title { "<p:ph type=\"title\"/>" } else { "" }, "</p:nvPr></p:nvSpPr>");
    geometry(out, 685800, if title { 228600 } else { 1600200 + (index - 1) * 1676400 }, 10820400, if title { 1143000 } else { 1524000 });
    out.append("""<p:txBody><a:bodyPr wrap="square" anchor="ctr"><a:normAutofit/></a:bodyPr><a:lstStyle/>""");
    each_split(value, '\n') { line =>
        format(out, "<a:p><a:r><a:rPr sz=\"", size, "\" b=\"", if title { "1" } else { "0" },
            "\"><a:solidFill><a:srgbClr val=\"", if title { "14646F" } else { "142237" },
            "\"/></a:solidFill></a:rPr><a:t>", escaped(line)[..], "</a:t></a:r></a:p>");
    }
    if value.len == 0 { out.append("<a:p/>"); }
    out.append("</p:txBody></p:sp>");
}

fn picture(file: zip::Writer&, index: i64, chart: json::Node?, out: u8[>..]&, rel: u8[>..]&) -> bool {
    let alt = text(chart, "alt_text");
    if !fields(chart, " svg alt_text ") || trim(alt).len == 0 || length(alt) < 1 || length(alt) > 1000 { return false; }
    var bytes: u8[>..] = [];
    var width = 0;
    var height = 0;
    if !raster::render(text(chart, "svg"), bytes, width, height) { return false; }
    let part = str("media/chart", index, ".png");
    if !opc::add(file, str("ppt/", part[..]), bytes) { return false; }
    rel.append(opc::relation(2,"image", str("../", part[..]))[..]);
    let w = min(10820400, (4800600 * width) / height);
    let h = min(4800600, (10820400 * height) / width);
    format(out, "<p:pic><p:nvPicPr><p:cNvPr id=\"3\" name=\"Chart\" descr=\"", escaped(alt, true)[..],
        "\"/>", """<p:cNvPicPr><a:picLocks noChangeAspect="1"/></p:cNvPicPr><p:nvPr/></p:nvPicPr><p:blipFill><a:blip r:embed="rId2"/><a:stretch><a:fillRect/></a:stretch></p:blipFill>""");
    geometry(out, (12192000 - w) / 2, 1600200 + (4800600 - h) / 2, w, h);
    out.append("</p:pic>");
    return true;
}

fn page(file: zip::Writer&, index: i64, slide: json::Node?) -> bool {
    let title = text(slide, "title");
    let body = json::member(slide, "body");
    guard body else { return false; }
    let chart = json::member(slide, "chart");
    if !fields(slide, " title body chart ") || trim(title).len == 0 || length(title) < 1 || length(title) > 40 ||
        count(body) < 0 || count(body) > 3 { return false; }
    var out = str(opc::XML, "<p:sld", PRESENTATION_NS, ">", TREE);
    var rel = opc::relation(1, "slideLayout", "../slideLayouts/slideLayout1.xml");
    textbox(out, 0, title);
    if chart {
        if count(body) != 0 || !picture(file, index, chart, out, rel) { return false; }
    } else {
        var order = 1;
        json::each(body) { section =>
            let content, ok = json::as_string(section);
            if !ok || length(content) < 0 || length(content) > 100 { return false; }
            textbox(out, order, content);
            order++;
        }
    }
    format(out, END_TREE, INHERIT, "</p:sld>");
    return opc::add(file, str("ppt/slides/slide", index, ".xml"), out) &&
        opc::add(file, str("ppt/slides/_rels/slide", index, ".xml.rels"), opc::relations(rel));
}

fn pptx(slides: json::Node?, output: u8[>..]&) -> bool {
    let size = count(slides);
    guard slides else { return false; }
    if size < 1 || size > 30 { return false; }
    var file = zip::Writer { .. };
    var types = opc::override("ppt/presentation.xml", "presentationml.presentation.main");
    if !layout(file, types) { return false; }
    var doc = str(opc::XML, "<p:presentation", PRESENTATION_NS, ">",
        """<p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst><p:sldIdLst>""");
    var rel = opc::relation(1, "slideMaster", "slideMasters/slideMaster1.xml");
    var i = 1;
    json::each(slides) { slide =>
        if !page(file, i, slide) { return false; }
        format(doc, "<p:sldId id=\"", i + 255, "\" r:id=\"rId", i + 1, "\"/>");
        let part = str("slides/slide", i, ".xml");
        rel.append(opc::relation(i + 1, "slide", part)[..]);
        types.append(opc::override(str("ppt/",part[..]), "presentationml.slide")[..]);
        i++;
    }
    doc.append("""</p:sldIdLst><p:sldSz cx="12192000" cy="6858000" type="screen16x9"/><p:notesSz cx="6858000" cy="9144000"/></p:presentation>""");
    return opc::add(file, "ppt/presentation.xml", doc) &&
        opc::add(file, "ppt/_rels/presentation.xml.rels", opc::relations(rel)) &&
        opc::finalize(file, "ppt/presentation.xml", types, output);
}
