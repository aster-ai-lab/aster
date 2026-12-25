use aster_core::{
    AgentProtocolChangeSetV1, AgentProtocolCommandReceiptV1, AgentProtocolCommandV1,
    AgentProtocolEventPageV1,
};
use serde_json::{json, Value};
use std::io::{self, BufRead};

fn exercise(row: &Value) -> Option<Value> {
    let command: AgentProtocolCommandV1 = serde_json::from_value(row["command"].clone()).ok()?;
    let digest = command.digest().ok()?;
    if let Some(value) = row.get("receipt") {
        let receipt: AgentProtocolCommandReceiptV1 = serde_json::from_value(value.clone()).ok()?;
        receipt.validate_for(&command).ok()?;
    }
    if let Some(value) = row.get("page") {
        let page: AgentProtocolEventPageV1 = serde_json::from_value(value.clone()).ok()?;
        page.validate().ok()?;
        if &page.identity != command.identity() {
            return None;
        }
    }
    if let Some(value) = row.get("changes") {
        let changes: AgentProtocolChangeSetV1 = serde_json::from_value(value.clone()).ok()?;
        changes.validate().ok()?;
        if &changes.identity != command.identity() {
            return None;
        }
    }
    Some(json!({"command_digest": digest, "identity_digest": command.identity().digest().ok()?}))
}

fn main() -> io::Result<()> {
    for line in io::stdin().lock().lines() {
        let result = exercise(&serde_json::from_str(&line?)?);
        println!("{}", result.unwrap_or(Value::Null));
    }
    Ok(())
}
