import std;
import json;
import aster_core;
import aster_web;

fn test_rank_fusion_policy_and_neutral_scores() {
    var rank = web::Ranking { .. };
    let source = web::source_index("wiki");
    rank.tuning.weights[source] = 2.5;
    assert(web::contribute(rank, source, 2, "https://example.org/page", "Page", ""));
    web::rank(rank);
    assert(rank.rows[0].score == 2.5 * (61.0 / 62.0));
    rank.tuning.rrf_rank_constant = 0.0;
    web::rank(rank);
    assert(rank.rows[0].score == 1.25);
    rank.tuning.rrf_rank_constant = 0.5;
    web::rank(rank);
    assert(rank.rows[0].score == 1.5);
    rank.tuning.rrf_rank_constant = 1000001.0;
    web::rank(rank);
    assert(rank.rows[0].score == 2.5 * (61.0 / 62.0));
}

fn test_native_relevance_deduplicates_before_calibration() {
    var rank = web::Ranking { .. };
    let source = web::source_index("wiki");
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let rows, err = json::parse("""
    [{"url":"https://a.example/p","title":"One","relevance_score":0.2},
     {"url":"https://b.example/p","title":"Two","relevance_score":0.4},
     {"url":"https://a.example/p","title":"One","relevance_score":0.9},
     {"url":"https://c.example/p","title":"Three","relevance_score":0.8}]
    """, nodes, bytes);
    assert(err.len == 0 && web::merge_rows(rank, source, rows) == 3);
    web::rank(rank);
    assert(rank.rows[0].positions[source] == 1 && rank.rows[0].score == 1.1);
    assert(rank.rows[1].positions[source] == 3 && rank.rows[1].score == 61.0 / 63.0);
    assert(rank.rows[2].positions[source] == 2 && rank.rows[2].score == 0.9 * (61.0 / 62.0));
}
