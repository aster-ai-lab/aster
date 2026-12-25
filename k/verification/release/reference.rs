//! Drive the linked Rust contract only from isolated verification fixtures.
use aster_core::release::{
    agent_harness_compatibility_v1, AgentReleaseManifest, AgentReleaseProvenance,
};
use serde_json::{json, Value};
use std::io::{self, BufRead};

fn exercise(request: Value) -> Option<Value> {
    let admitted = AgentReleaseManifest::parse(request["source"].as_str()?).ok()?;
    let manifest = if let Some(binding) = request.get("bind") {
        let mut references = Vec::new();
        for item in binding["references"].as_array()? {
            references.push(
                AgentReleaseProvenance::new(
                    item["kind"].as_str()?,
                    item["uri"].as_str()?,
                    item["digest"].as_str()?,
                )
                .ok()?,
            );
        }
        admitted
            .bind_publication(binding["artifact"].as_str()?, references)
            .ok()?
    } else {
        admitted
    };
    Some(json!({
        "identity": manifest.identity(),
        "canonical": manifest.canonical_acl(),
        "verified": manifest.verify_compatibility(&agent_harness_compatibility_v1()).is_ok(),
    }))
}

fn main() -> io::Result<()> {
    for line in io::stdin().lock().lines() {
        let result = exercise(serde_json::from_str(&line?)?);
        println!("{}", result.unwrap_or(Value::Null));
    }
    Ok(())
}
