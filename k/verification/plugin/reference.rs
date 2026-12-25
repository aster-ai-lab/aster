// Test-only writer of real ReconcileStore publications. Does not start ACP.
use aster_use_reconcile::{
    files_sha256, PackageFile, PackageSpec, Payload, ReconcileStore, SurfaceKind, SurfaceSpec,
};
use std::{env, fs, path::Path};

fn main() {
    let args: Vec<_> = env::args().collect();
    let root = Path::new(&args[1]);
    let store = ReconcileStore::open(root).unwrap();
    let script = fs::read(&args[2]).unwrap();
    let files = vec![
        PackageFile {
            path: "bin/sample".into(),
            bytes: script,
        },
        PackageFile {
            path: "label.txt".into(),
            bytes: b"cedar-3901\n".to_vec(),
        },
    ];
    let mut surfaces = vec![SurfaceSpec {
        kind: SurfaceKind::Tool,
        id: "lookup_release_label".into(),
        sha256: files_sha256(&files).unwrap(),
        entry: Some(files[0].path.clone()),
        payload: Payload::Files(files),
    }];
    if let Some(server) = args.get(3) {
        let files = vec![
            PackageFile {
                path: "server.json".into(),
                bytes: br#"{"type":"stdio","command":"server"}"#.to_vec(),
            },
            PackageFile {
                path: "server".into(),
                bytes: fs::read(server).unwrap(),
            },
        ];
        surfaces.push(SurfaceSpec {
            kind: SurfaceKind::Mcp,
            id: "lab".into(),
            sha256: files_sha256(&files).unwrap(),
            entry: Some("server".into()),
            payload: Payload::Files(files),
        });
    }
    let package = store
        .apply_sync(&PackageSpec {
            package_id: "test/release".into(),
            surfaces,
        })
        .unwrap();
    let selected = store
        .publish_selection_sync("studio-installed-plugins", None, &[package.cursor()])
        .unwrap();
    println!("{}", serde_json::to_string(&selected.cursor()).unwrap());
}
