//! Local ACP operations on the host file only. Never edit a merged workspace view.
use super::{read_layer_bounded, user_home};
use anyhow::{ensure, Context, Result};
use aster_acl::{Lexer, Token};
use aster_core::config::LayerAcl;
use aster_core::CodeConfig;
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::io::Write;
use std::ops::Range;
use std::path::Path;

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "camelCase", deny_unknown_fields)]
enum Action {
    Inspect,
    Remove {
        revision: String,
        provider: String,
        model: Option<String>,
    },
}

/// Inspect or explicitly remove a provider declaration. Reports syntax positions
/// without source text. Rejects stale revisions, ambiguous targets and symlinks.
/// Writes through a private sibling temporary file and atomically replaces the ACL.
pub fn provider_file(explicit: Option<&Path>, request: &str) -> Result<Value> {
    let action: Action = serde_json::from_str(request)?;
    let path = explicit
        .map(Path::to_owned)
        .or_else(|| user_home().map(|h| h.join(".aster").join("config.acl")))
        .context("home unavailable")?;
    if !path.try_exists()? && matches!(action, Action::Inspect) {
        return Ok(json!({"entries":[]}));
    }
    let source = read_layer_bounded(&path)?;
    let revision = format!("{:x}", Sha256::digest(source.as_bytes()));
    let document = match super::check_block_boundaries(&source)
        .and_then(|()| aster_acl::parse_acl(&source))
    {
        Ok(doc) => doc,
        Err(error) if matches!(action, Action::Inspect) => {
            return Ok(
                json!({"entries":[],"path":path,"line":error.span.start.line,"column":error.span.start.column}),
            )
        }
        Err(_) => anyhow::bail!("fix ACL syntax before editing"),
    };
    if let Action::Remove {
        revision: expected,
        provider,
        model,
    } = action
    {
        ensure!(expected == revision, "configuration changed, refresh first");
        let mut updated = remove_entry(&source, &provider, model.as_deref())?;
        if updated.trim().is_empty() {
            updated.push_str("# Aster\n");
        }
        aster_acl::parse_acl(&updated).context("invalid edited document")?;
        let mut temp = tempfile::NamedTempFile::new_in(path.parent().context("missing parent")?)?;
        temp.write_all(updated.as_bytes())?;
        temp.as_file().sync_all()?;
        ensure!(
            read_layer_bounded(&path)? == source,
            "configuration changed"
        );
        temp.persist(path)?;
        return Ok(json!({"entries":[]}));
    }
    let config = CodeConfig::from_catalog_layers(&[LayerAcl {
        trusted: true,
        acl: source,
    }]);
    let mut entries = Vec::new();
    for block in document.blocks.iter().filter(|b| b.name == "providers") {
        let [id] = block.labels.as_slice() else {
            continue;
        };
        let provider = config.as_ref().ok().and_then(|c| c.find_provider(id));
        let mut invalid = Vec::new();
        let mut missing = Vec::new();
        let mut models = Vec::new();
        for child in block.blocks.iter().filter(|b| b.name == "models") {
            let [model] = child.labels.as_slice() else {
                continue;
            };
            models.push(model);
            if let Some(p) = provider {
                match p.find_model(model) {
                    None => invalid.push(model),
                    Some(m)
                        if p.get_api_key(m)
                            .is_none_or(|key| key.trim().is_empty() || key == "替换为你的密钥")
                            && p.name != "quark" =>
                    {
                        missing.push(model)
                    }
                    _ => {}
                }
            }
        }
        entries.push(json!({"id":id,"models":models,"invalid":provider.is_none() && config.is_ok(),"invalidModels":invalid,"missing":missing}));
    }
    Ok(json!({"path":path,"revision":revision,"entries":entries,"invalid":config.is_err()}))
}

// Identify exact UTF-8 token ranges. Rendering a typed provider could expand
// env() expressions or drop comments and fields unknown to this build.
fn remove_entry(source: &str, provider: &str, model: Option<&str>) -> Result<String> {
    let tokens: Vec<_> = Lexer::new(source)
        .tokenize()
        .into_iter()
        .filter(|t| !matches!(t.token, Token::Newline | Token::Comment))
        .collect();
    let mut depth = 0usize;
    let mut parent = None;
    let mut nested = None;
    let mut matches: Vec<Range<usize>> = Vec::new();
    let mut defaults = Vec::new();
    for (i, t) in tokens.iter().enumerate() {
        match &t.token {
            Token::LeftBrace => {
                if let [.., name, label] = &tokens[..i] {
                    if let (Token::Ident(kind), Token::String(id)) = (&name.token, &label.token) {
                        if depth == 0 && kind == "providers" && id == provider {
                            parent = Some(name.span.start.offset);
                        }
                        if depth == 1
                            && parent.is_some()
                            && kind == "models"
                            && Some(id.as_str()) == model
                        {
                            nested = Some(name.span.start.offset);
                        }
                    }
                }
                depth += 1;
            }
            Token::RightBrace => {
                depth = depth.checked_sub(1).context("unbalanced ACL")?;
                let start = match depth {
                    0 => parent.take().filter(|_| model.is_none()),
                    1 => nested.take(),
                    _ => None,
                };
                if let Some(start) = start {
                    matches.push(start..t.span.end.offset);
                }
            }
            Token::Ident(name) if depth == 0 && name == "default_model" => {
                if let [eq, value, ..] = &tokens[i + 1..] {
                    if let (Token::Equal, Token::String(id)) = (&eq.token, &value.token) {
                        if id.split_once('/').is_some_and(|(p, m)| {
                            p == provider && model.is_none_or(|wanted| wanted == m)
                        }) {
                            defaults.push(t.span.start.offset..value.span.end.offset);
                        }
                    }
                }
            }
            _ => {}
        }
    }
    ensure!(
        depth == 0 && matches.len() == 1 && defaults.len() <= 1,
        "ambiguous or missing ACL entry"
    );
    matches.extend(defaults);
    matches.sort_by_key(|r| r.start);
    let mut output = source.to_owned();
    for range in matches.into_iter().rev() {
        output.replace_range(range, "");
    }
    Ok(output)
}

#[cfg(test)]
#[path = "provider_file_tests.rs"]
mod tests;
