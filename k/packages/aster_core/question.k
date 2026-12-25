namespace tools;
import std;
import json;
import sync;
import .turn;
import .policy;
import aster_form;

fn elicitation(name: const u8[:]) -> bool {
    return name == "ask_user" || name == "ask_user_form";
}

fn timeout_notice(run: const agent::Run&, call: const model::Call&, message: const u8[:], answer: const u8[:], meta: u8[>..]&) {
    if run.confirmation_sec == 0 || answer.len != 0 || sync::cancel_token_is_canceled(run.cancel) { return; }
    let reason = if call.name[..] == "ask_user_form" { "form_timeout" } else { "question_timeout" };
    format(meta, "{\"toolCallId\":", value::quoted(call.id)[..], ",\"toolName\":", value::quoted(call.name)[..],
        ",\"timeoutSecs\":", run.confirmation_sec, ",\"reason\":\"", reason, "\",\"message\":", value::quoted(message)[..], "}");
}

fn request_form(run: const agent::Run&, call: const model::Call&, args: json::Node?, totals: agent::Usage&, out: u8[>..]&, meta: u8[>..]&) -> bool {
    let title, text = json::as_string(json::member(args, "prompt"));
    var spec: u8[>..] = [];
    if !value::fields(args, " form prompt ") || (json::member(args, "prompt") && !text) || title.len > 8192 ||
        !forms::prepare(value::text(args, "form"), spec) {
        out.append("""invalid JSON Render document: expected root/elements/state. Use a JSON string for form, e.g. {"root":"Title","state":{"form":{"name":""}}}. Use 1–12 ASCII identifiers and scalar string, number or boolean values. If you need a shareable form, create the requested file instead of asking the user to fill it out.""");
        return false;
    }
    let label = if trim(title).len == 0 { "请填写以下表单" } else { title };
    let timeout = if run.confirmation_sec == 0 { str("null") } else { str(run.confirmation_sec) };
    var form_fields: u8[>..] = [];
    let has_fields = forms::describe_fields(spec, form_fields);
    var params = str("{\"sessionId\":", value::quoted(run.session)[..], ",\"formId\":", value::quoted(call.id)[..],
        ",\"prompt\":", value::quoted(label)[..], ",\"spec\":", value::quoted(spec)[..], ",\"format\":\"json-render\",",
        "\"_meta\":{\"aster/confirmationTimeout\":{\"timeoutSecs\":", timeout[..], ",\"neverExpires\":", run.confirmation_sec == 0, "}");
    if has_fields { format(params, ",\"aster/formFields\":", form_fields[..]); }
    params.append("}}");
    totals.questions++;
    var answer: u8[>..] = [];
    if !agent::request(run, "_aster/form/request", params, run.confirmation_sec, answer) {
        out.append("form request timed out, failed or was cancelled");
        timeout_notice(run, call, out, answer, meta);
        return false;
    }
    if answer.len > forms::LIMIT { out.append("form response exceeds its limit"); return false; }
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let result, err = json::parse(answer, table, buf);
    let values = json::member(result, "values");
    if json::member(result, "outcome") {
        let code = value::text(result, "outcome");
        out.append(if code == "cancel" || code == "decline" { "form was cancelled by the user" } else { "invalid form outcome" });
        return false;
    }
    if err.len != 0 || !value::is_object(values) || !forms::check(spec, values) {
        out.append("the client returned invalid form values");
        return false;
    }
    format(out, "{\"schema\":\"aster.code.user-form.v1\",\"question_id\":", value::quoted(call.id)[..],
        ",\"status\":\"answered\",\"values\":", value::encode(values)[..], ",\"permission_grant\":false}");
    return true;
}

fn question(run: const agent::Run&, call: const model::Call&, args: json::Node?, totals: agent::Usage&, out: u8[>..]&, meta: u8[>..]&) -> bool {
    if run.unattended { out.append("Nobody is available to answer this question. Proceed with a safe default if possible."); return false; }
    if !policy::question_allowed(totals.questions, run.unattended, sync::cancel_token_is_canceled(run.cancel)) {
        out.append("ask_user question cap exceeded or user unavailable. Proceed with a safe default if possible.");
        return false;
    }
    if call.name[..] == "ask_user_form" { return request_form(run, call, args, totals, out, meta); }
    let title = value::text(args, "question");
    let options = json::member(args, "options");
    let free, typed = json::as_bool(json::member(args, "allow_free_text"));
    if !value::fields(args, " question options allow_free_text ") || (!typed && json::member(args, "allow_free_text")) {
        out.append("Invalid ask_user arguments");
        return false;
    }
    if trim(title).len == 0 || title.len > 8192 { out.append("Invalid question"); return false; }
    var choices: u8[>..] = [];
    var count = 0;
    if options {
        if !value::is_array(options) { out.append("Invalid /options, expected an array"); return false; }
        json::each(options) { opt =>
            let s, ok = json::as_string(opt);
            if !ok || count >= 8 || s.len > 4096 {
                format(out, "Invalid /options/", count, ", expected a string up to 4096 bytes in a list of at most 8 choices");
                return false;
            }
            if trim(s).len > 0 {
                if choices.len > 0 { choices.push(','); }
                format(choices, "{\"optionId\":\"question-", count, "\",\"name\":", value::quoted(trim(s))[..], ",\"kind\":\"reject_once\"}");
            }
            count++;
        }
    }
    let has_choices = choices.len > 0;
    if !has_choices {
        if !free { out.append("No answer choices"); return false; }
        choices.append("""{"optionId":"question-0","name":"Answer in text","kind":"reject_once"}""");
        let prompt = str("\nquestion ", call.id[..], ": ", title, "\n");
        agent::post(agent::Event { kind: agent::TEXT, owner: run.owner, data: prompt[..], .. });
    }
    let timeout = if run.confirmation_sec == 0 { str("null") } else { str(run.confirmation_sec) };
    let params = str("{\"sessionId\":\"", run.session[..], "\",\"toolCall\":{\"toolCallId\":", value::quoted(call.id)[..], ",\"title\":", value::quoted(title)[..], ",\"kind\":\"other\",\"status\":\"pending\"},\"options\":[", choices[..], "],\"_meta\":{\"question\":{\"allowFreeText\":", free, ",\"hasChoices\":", has_choices, "},\"aster/confirmationTimeout\":{\"timeoutSecs\":", timeout[..], ",\"neverExpires\":", run.confirmation_sec == 0, "}}}");
    totals.questions++;
    var answer: u8[>..] = [];
    if !agent::request(run, "session/request_permission", params, run.confirmation_sec, answer) {
        out.append("Question timed out or cancelled");
        timeout_notice(run, call, out, answer, meta);
        sync::cancel_token_cancel(run.cancel);
        return false;
    }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let result, err = json::parse(answer, nodes, decoded);
    let outcome = json::member(result, "outcome");
    let followup = trim(value::text(json::member(result, "_meta"), "followup_message"));
    if err.len == 0 && free && followup.len > 0 && followup.len <= 8192 { out.append(followup); return true; }
    if err.len == 0 && value::text(outcome, "outcome") == "selected" && options {
        let chosen = value::text(outcome, "optionId");
        var index = 0;
        json::each(options) { opt =>
            if str("question-", index)[..] == chosen {
                let s, _ = json::as_string(opt);
                if trim(s).len > 0 { out.append(trim(s)); return true; }
            }
            index++;
        }
    }
    out.append("User did not select an answer");
    sync::cancel_token_cancel(run.cancel);
    return false;
}
