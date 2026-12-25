// Standalone ACP and Desktop must also work without an embedding/ folder.
namespace embedding_assets;
fn resource(ext: const u8[:]) -> const u8[:] {
    if ext == "config.json" { return embed_file("../../../crates/embedding/assets/potion-code-16M-v2.config.json"); }
    if ext == "tokenizer.json" { return embed_file("../../../crates/embedding/assets/potion-code-16M-v2.tokenizer.json"); }
    if ext == "safetensors" { return embed_file("../../../crates/embedding/assets/potion-code-16M-v2.safetensors"); }
    return "";
}
