use super::{ModelConfigState, model_summary};
use crate::views::model_config::document::ConfigDraft;
use unicode_width::UnicodeWidthStr;

#[test]
fn narrow_catalog_row_keeps_default_and_context_with_long_model_name() {
    let draft = ConfigDraft::from_source(
        "fixture.acl".into(),
        r#"
default_model = "fixture/gpt"
providers "fixture" {
  models "gpt" {
    name = "长模型名称 Navigation Model with a Long Display Name"
    limit = { context = 100000, output = 4096 }
  }
}
"#
        .into(),
    );
    assert!(draft.load_error.is_none());
    let state = ModelConfigState::from_draft(draft);
    let wide = model_summary(&state, 0, 100);
    assert!(wide.contains("Long Display Name"), "{wide}");
    assert!(wide.contains("★ default"), "{wide}");
    let narrow = model_summary(&state, 0, 31);
    assert!(narrow.contains("★ gpt"), "{narrow}");
    assert!(narrow.contains("ctx 100K"), "{narrow}");
    assert!(narrow.width() <= 31, "{narrow}");
}
