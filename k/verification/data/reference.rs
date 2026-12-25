// Verification-only cross-version fixtures, linked with the baseline libraries.
// The candidate never links or launches this program.
use aster_core::durable_memory_vec::{MemoryRecord, VecMemoryStore};
use aster_okf::{WorkspaceKnowledgeInput, WorkspaceKnowledgeSource};
use serde_json::json;
use std::{env, fs, path::Path};

fn main() {
    let mut args = env::args().skip(1);
    let op = args.next().unwrap();
    let root = args.next().unwrap();
    let root = Path::new(&root);
    match op.as_str() {
        "put" => {
            let store = VecMemoryStore::open(root).unwrap();
            for i in 0..args.next().unwrap().parse::<usize>().unwrap() {
                store
                    .put(&MemoryRecord {
                        id: format!("record-{i}"),
                        content: format!("For project {i} use the recipe maple_{i}_syrup."),
                        tags: vec!["demo".into(), format!("scope-{i}")],
                        importance: 0.7,
                        memory_type: "\"procedural\"".into(),
                        timestamp: "2026-10-24T00:00:00Z".into(),
                        meta: "{}".into(),
                    })
                    .unwrap();
            }
        }
        "read" => {
            let store = VecMemoryStore::open(root).unwrap();
            let result = store.recall(&args.next().unwrap(), 100).unwrap();
            println!("{}", serde_json::to_string(&result).unwrap());
        }
        "publish" => {
            let revision = args.next().unwrap();
            let text = args.next().unwrap() + "\n";
            let file = root.join("source.md");
            assert!(!file.exists());
            fs::write(file, &text).unwrap();
            let input = WorkspaceKnowledgeInput::new(
                root,
                &revision,
                &format!("sha256:{}", "b".repeat(64)),
                vec![WorkspaceKnowledgeSource::text("source.md", text.as_bytes()).unwrap()],
            )
            .unwrap();
            let job = aster_okf::begin_workspace_knowledge_maintenance(&input)
                .unwrap()
                .unwrap();
            let stage = Path::new(&job.staging);
            fs::write(
                stage.join("concepts/overview.md"),
                format!("---\ntype: Synthesis\ntitle: {revision}\n---\n{text}"),
            )
            .unwrap();
            fs::write(stage.join(".wiki-changes.json"), json!({
                "sources": job.sources, "summary": "Fixture", "categories": {},
                "pages":[{"path":"concepts/overview.md","title":revision,"kind":"synthesis","change":"create",
                "reason":"Admitted source","requires_review":false,"sources":job.sources}]
            }).to_string()).unwrap();
            aster_okf::finish_workspace_knowledge_maintenance(&input, &job.id).unwrap();
            println!("{}", input.output_root().display());
        }
        _ => panic!("unexpected operation"),
    }
}
