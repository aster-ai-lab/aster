//! Serialize the linked reference SDK's public inventory for offline comparison.
use aster_core::{sdk_baseline_capabilities, sdk_capabilities, sdk_capabilities_schema};
use serde_json::json;
use std::io::{self, Write};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut output = io::stdout().lock();
    let inventory = json!({
        "schema": sdk_capabilities_schema(),
        "capabilities": sdk_capabilities(),
        "baseline": sdk_baseline_capabilities(),
    });
    serde_json::to_writer(&mut output, &inventory)?;
    writeln!(output)?;
    Ok(())
}
