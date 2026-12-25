//! Test-only adapter to the existing aggregator and structural window selector.
use aster_search::{select_structural_window, Aggregator, RetrievalRequirements, SearchResult};
use serde_json::{json, Value};
use std::io::{self, BufRead};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    for line in io::stdin().lock().lines() {
        let case: Value = serde_json::from_str(&line?)?;
        let limit = case["limit"].as_u64().ok_or("missing limit")? as usize;
        let mut aggregator = Aggregator::new();
        let mut ranking = aster_search::RankingConfig::default();
        ranking.rrf_rank_constant = case["constant"].as_f64().unwrap_or(60.0);
        ranking.native_relevance_weight = case["native"].as_f64().unwrap_or(0.2);
        aggregator.set_ranking_config(ranking);
        let mut sources = Vec::new();
        for source in case["sources"].as_array().ok_or("sources")? {
            let mut results = Vec::new();
            for row in source["rows"].as_array().ok_or("rows")? {
                let mut result = SearchResult::new(
                    row["url"].as_str().ok_or("url")?,
                    row["title"].as_str().ok_or("title")?,
                    row["content"].as_str().ok_or("content")?,
                );
                result.relevance_score = row["relevance_score"].as_f64();
                results.push(result);
            }
            let label = source["name"].as_str().ok_or("name")?;
            if let Some(weight) = source["weight"].as_f64() {
                aggregator.set_engine_weight(label, weight);
            }
            sources.push((label.to_owned(), results));
        }
        let results = aggregator.aggregate(sources);
        let requirements = RetrievalRequirements::for_limit(limit);
        let health = requirements.evaluate(&results);
        let items: Vec<_> = select_structural_window(&results, limit, requirements)
            .into_iter()
            .map(|r| {
                let mut engines: Vec<_> = r.engines.iter().collect();
                engines.sort_unstable();
                json!({
                    "url": r.url, "title": r.title, "content": r.content,
                    "engines": engines, "score": r.score,
                })
            })
            .collect();
        let record = json!({
            "health": [health.usable_result_count, health.unique_host_count,
                       health.contributing_engine_count, health.consensus_result_count],
            "met": requirements.is_met(&health), "items": items,
        });
        println!("{record}");
    }
    Ok(())
}
