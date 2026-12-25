// Independent reader using the unmodified baseline effect crate.
use aster_effect::{FileLog, LogStore};
use std::{env, path::PathBuf};

fn main() {
    let dir = PathBuf::from(env::args_os().nth(1).unwrap());
    let sid = dir.file_name().unwrap().to_str().unwrap();
    let log = FileLog::open(&dir).unwrap();
    let facts = log.read(sid).unwrap();
    let probe = aster_effect::inspect_coding_phase(&facts).unwrap();
    let freeze = log.freeze(sid).unwrap();
    println!(
        "{}",
        serde_json::json!({
            "seq":freeze.cut.seq, "bytes":freeze.byte_len, "digest":freeze.cut.digest,
            "pending": probe.has_unresolved_preparation, "schema_error":probe.schema_error,
            "legacy":probe.has_legacy_pending, "phase": format!("{:?}",probe.phase)
        })
    );
}
