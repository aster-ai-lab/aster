import std;
import json;
import aster_core;

fn test_task_draft_requires_an_interactive_desktop_host() {
    let tool = "draft_scheduled_task";
    let host = tools::HostFeatures { scheduled_task_draft: true, .. };
    for responses in [false, true] {
        assert(find(tools::schemas(responses, false, 3), tool) < 0);
        assert(find(tools::schemas(responses, true, 3, "", host), tool) < 0);
        assert(find(tools::schemas(responses, false, 3, "", host), tool) >= 0);
        let restricted = tools::HostFeatures { scheduled_task_draft: true, tool_scope: "read", .. };
        assert(find(tools::schemas(responses, false, 3, "", restricted), tool) < 0);
    }
    assert(tools::action(tool) == 0);
    let card = tools::card(tool, """{"prompt":"review","variant":"Write"}""");
    assert(find(card, "ScheduledTaskDraft") >= 0 && find(card, "Write") < 0);
}

fn valid_draft(data: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let request, issue = json::parse(data, nodes, decoded);
    return issue.len == 0 && tools::valid_task_draft(request);
}

fn test_task_draft_accepts_only_display_fields_and_a_bounded_schedule() {
    let start = """{"title":"喝水","prompt":"Remind me","repeat":""";
    assert(valid_draft(str(start, """"cron","expression":"10 * * * *"}""")));
    assert(valid_draft(str(start, """"once","expression":"2028-02-29T16:00"}""")));
    assert(valid_draft(str(start, """"interval","expression":"525600"}""")));
    assert(valid_draft(str(start, """"interval","expression":"1","remainingRuns":5}""")));
    assert(!valid_draft(str(start, """"cron","expression":"10 * * * *","remainingRuns":0}""")));
    assert(!valid_draft(str(start, """"once","expression":"2028-02-29T16:00","remainingRuns":5}""")));
    assert(!valid_draft(str(start, """"interval","expression":"525601"}""")));
    assert(!valid_draft(str(start, """"interval","expression":"0"}""")));
    assert(!valid_draft(str(start, """"once","expression":"2027-02-29T16:00"}""")));
    assert(!valid_draft(str(start, """"once","expression":"2028-02-29T24:00"}""")));
    assert(!valid_draft(str(start, """"cron","expression":"10 * * *"}""")));
    assert(!valid_draft(str(start, """"cron","expression":"10 * * * *","executionMode":"yolo"}""")));
    assert(!valid_draft(str(start, """"cron","expression":"10 * * * *","title":"duplicate"}""")));
    assert(!valid_draft("""{"title":" ","prompt":"x","repeat":"interval","expression":"1"}"""));
}
