namespace output;
import std;
import json;
import aster_schema;
import .policy;
import .value;

root struct Receipt {
    requested: bool = false,
    denied: u8[>..] = [],
    answer: u8[>..] = [],
}

fn metadata(document: const u8[:], receipt: const Receipt&, stop: const u8[:], out: u8[>..]&) {
    if !receipt.requested { return; }
    let completed = stop == "end_turn";
    let denied = receipt.denied.len > 0;
    var item: u8[>..] = [];
    let conforms = completed && !denied && schema::extract(document, receipt.answer, item);
    if policy::publish_structured(completed, denied, conforms) {
        format(out, ",\"structuredOutput\":", item[..]);
        return;
    }
    out.append(",\"structuredOutputError\":");
    if !completed { json::format_string(out, "structured output requires a completed model turn"); }
    else if denied { json::format_string(out, str("structured output requires a turn without denied tool calls; denied: ", receipt.denied[..])); }
    else { json::format_string(out, "no JSON value in the final answer satisfied the requested output schema"); }
}
