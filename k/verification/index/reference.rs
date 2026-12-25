// Open a K publication through the unmodified Rust Code workspace API.
use aster_core::workspace::{
    LexicalSearchRequest, WorkspaceLexicalEngine, WorkspacePersistentIndex,
};
use std::{env, path::PathBuf};

fn main() {
    let mut args = env::args_os().skip(1);
    let path = PathBuf::from(args.next().unwrap()).join(".aster/index");
    let engine = WorkspacePersistentIndex::open(path, WorkspaceLexicalEngine::AsterVec).unwrap();
    assert!(engine.is_ready());
    for text in args {
        let result = engine
            .search(&LexicalSearchRequest::new(text.to_str().unwrap()))
            .unwrap();
        let hits: Vec<_> = result.hits.iter().map(|h| {
            serde_json::json!({"path": h.chunk.path.as_ref(), "score": h.score, "id": h.chunk.id.as_str()})
        }).collect();
        println!("{}", serde_json::to_string(&hits).unwrap());
    }
}
