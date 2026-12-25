import std;
import aster_core;
import aster_core.memory_rank;
import aster_vec;

fn add_rank_document(c: avec::Collection&, id: const u8[:], body: const u8[:]) {
    var doc = avec::Document { content: avec::put(c, body), active: true, .. };
    doc.id.append(id);
    c.docs.push(doc);
}

fn test_memory_compiled_scores_reuse_and_invalidate() {
    var c = avec::Collection { .. };
    add_rank_document(c, "b", "maple maple syrup");
    add_rank_document(c, "a", "maple syrup");
    add_rank_document(c, "c", "maple_syrup tea");
    var cached = memory::View { .. };
    cached.root.append("collection");
    for query in split("maple|maple maple|syrup|maple syrup|yrup tea|missing|tea maple|maple_syrup", '|') {
        var cold = memory::View { .. };
        var left: i64[>..] = [];
        var right: i64[>..] = [];
        assert(memory::collect_ranks(cold, c, query, 3, left));
        assert(memory::collect_ranks(cached, c, query, 3, right));
        assert(cached.indexed && cached.groups.len == 4 && cached.scores.len == 6);
        assert(cold.groups.len == 0 && cold.scores.len == 0);
        assert(left.len == right.len);
        for v, i in left { assert(v == right[i]); }
        if query == "yrup tea" { assert(right.len == 1 && right[0] == 2); }
        if query == "maple" { assert(right.len == 3 && right[0] == 0); }
    }
    memory::invalidate(cached, c);
    assert(!cached.indexed && cached.groups.len == 0 && cached.scores.len == 0);
    add_rank_document(c, "new", "coffee");
    var after: i64[>..] = [];
    assert(memory::collect_ranks(cached, c, "tea", 1, after) && after.len == 0);
}
