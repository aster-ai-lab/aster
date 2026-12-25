// Verification-only Rust reference. Never linked to the K product.
use aster_embedding::StaticEmbeddingProvider;
use std::io::{self, BufRead, BufWriter, Write};

fn main() {
    let model = StaticEmbeddingProvider::from_embedded().expect("verified assets");
    let mut out = BufWriter::new(io::stdout().lock());
    for line in io::stdin().lock().lines() {
        let text: String = serde_json::from_str(&line.unwrap()).unwrap();
        for value in &model.encode_batch(&[&text])[0] {
            out.write_all(&value.to_le_bytes()).unwrap();
        }
    }
    out.flush().unwrap();
}
