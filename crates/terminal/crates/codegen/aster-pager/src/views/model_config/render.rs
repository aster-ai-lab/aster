//! Draw the provider/model modal: providers on the left, connection and models on the right.

use super::AccountImport;
use crossterm::event::KeyCode;
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use unicode_width::UnicodeWidthStr;

use super::state::{BodyAction, DetailField, Focus, ModelConfigState};
use crate::theme::Theme;
use crate::views::modal_window::{self, ModalSizing, ModalWindowConfig, Shortcut};

#[cfg(test)]
#[path = "render_tests.rs"]
mod tests;

pub(crate) const MODAL_TITLE: &str = "Models";

impl ModelConfigState {
    fn footer_actions(&self) -> Vec<(usize, &'static str, KeyCode)> {
        use KeyCode::{Char, Enter, Esc};
        if self.is_editing() {
            return vec![(6, "enter apply", Enter), (7, "esc cancel", Esc)];
        }
        let provider = self.selected_provider().is_some();
        let mut actions = Vec::new();
        if self.focus == Focus::Providers || !provider {
            actions.push((0, "a add provider", Char('a')));
        } else {
            actions.push((0, "a add model", Char('a')));
        }
        if self.focus == Focus::Providers {
            if provider {
                actions.push((1, "enter models", Enter));
                actions.push((2, "x remove", Char('x')));
            }
        } else if let Some(field) = self.current_field() {
            let model = super::state::model_index(field).is_some();
            let account = matches!(field, DetailField::ImportAccount(_));
            if !account && field != DetailField::AddModel {
                actions.push((1, "enter edit", Enter));
            }
            if model {
                actions.push((2, "x remove", Char('x')));
            }
            if model || account {
                actions.push((3, "space toggle", Char(' ')));
            }
        }
        actions.push((4, "s save", Char('s')));
        actions.push((5, "esc close", Esc));
        actions
    }

    pub(crate) fn shortcut_key(&self, id: usize) -> Option<KeyCode> {
        self.footer_actions()
            .into_iter()
            .find_map(|(action, _, key)| (action == id).then_some(key))
    }
}

pub(crate) fn render_model_config(
    buf: &mut Buffer,
    area: Rect,
    state: &mut ModelConfigState,
    compact: bool,
) {
    let theme = Theme::current();
    state.body_hits.clear();
    let mut shortcuts: Vec<_> = state
        .footer_actions()
        .into_iter()
        .map(|(id, label, _)| Shortcut {
            label,
            clickable: true,
            id,
        })
        .collect();
    // Seven-row margins otherwise hide setup fields in an 80×24 terminal.
    let sizing = ModalSizing::large()
        .with_compact(compact || area.height < 40)
        .reserve_body(area, &mut shortcuts, 3);
    let rows = detail_rows(state);
    let providers = state.draft.providers.len() + 2;
    let visible_rows = if sizing.content_width(area) >= 38 {
        providers.max(rows.len())
    } else if state.focus == Focus::Providers {
        providers
    } else {
        rows.len()
    };
    // Keep the status line and a gap above an otherwise flush footer.
    let footer = modal_window::shortcuts_rows_needed(&shortcuts, sizing.content_width(area));
    let gap = usize::from(footer >= sizing.footer_lines);
    let sizing = sizing.fit_body_rows(area, 1 + visible_rows + gap);
    let config = ModalWindowConfig {
        title: MODAL_TITLE,
        tabs: None,
        shortcuts: &shortcuts,
        sizing,
        fold_info: None,
    };
    let Some(content) =
        modal_window::render_modal_window(buf, area, &mut state.window, &config, &theme)
    else {
        return;
    };
    let mut body = content.content;
    if body.height > 3
        && state
            .window
            .shortcut_hits
            .first()
            .is_some_and(|hit| hit.rect.y == body.bottom())
    {
        body.height -= 1;
    }
    paint(buf, body, state, rows);
    if state.is_editing() {
        state.body_hits.clear();
    }
}

enum Row {
    Header(String),
    Models(usize),
    Empty,
    Field(usize, DetailField),
}

fn detail_rows(state: &ModelConfigState) -> Vec<Row> {
    let mut rows = vec![Row::Header("Signed-in accounts".into())];
    let fields = state.detail_fields();
    let mut saw_models = false;
    let mut saw_session = false;
    for (index, field) in fields.iter().enumerate() {
        if *field == DetailField::ProviderId {
            let title = state
                .selected_provider()
                .map(|provider| format!("Connection  {}", provider.id))
                .unwrap_or_else(|| "Connection".to_string());
            rows.push(Row::Header(title));
        }
        if !saw_models && is_model_section(*field) {
            let count = state
                .selected_provider()
                .map(|provider| provider.models.len())
                .unwrap_or(0);
            rows.push(Row::Models(count));
            saw_models = true;
            if count == 0 {
                rows.push(Row::Empty);
            }
        }
        if !saw_session && is_session(*field) {
            rows.push(Row::Header("Default".into()));
            saw_session = true;
        }
        rows.push(Row::Field(index, *field));
    }
    rows
}

fn paint(buf: &mut Buffer, area: Rect, state: &mut ModelConfigState, rows: Vec<Row>) {
    if area.width == 0 || area.height == 0 {
        return;
    }
    let theme = Theme::current();
    let normal = Style::default();
    let dim = Style::default().add_modifier(Modifier::DIM);
    let selected = Style::default().add_modifier(Modifier::REVERSED);
    let header = Style::default()
        .fg(theme.accent_user)
        .add_modifier(Modifier::BOLD);
    let status = if state.is_editing() {
        "Apply, then save to write changes."
    } else {
        &state.status
    };
    let status = crate::util::truncate_to_width(status, area.width as usize);
    buf.set_stringn(area.x, area.y, status.as_ref(), area.width as usize, dim);
    if area.height < 3 {
        return;
    }
    let body = Rect {
        x: area.x,
        y: area.y + 1,
        width: area.width,
        height: area.height - 1,
    };
    let single = body.width < 38;
    let left_width = if single {
        body.width
    } else {
        (body.width / 3)
            .clamp(18, 32)
            .min(body.width.saturating_sub(20))
    };
    let left = Rect {
        x: body.x,
        y: body.y,
        width: left_width.saturating_sub(1),
        height: body.height,
    };
    let has_divider = body.width.saturating_sub(left_width) >= 24;
    let right_x = if single {
        body.x
    } else if has_divider {
        body.x + left_width + 2
    } else {
        body.x + left_width
    };
    let right = Rect {
        x: right_x,
        y: body.y,
        width: body.x.saturating_add(body.width).saturating_sub(right_x),
        height: body.height,
    };
    if has_divider {
        let div_x = body.x + left_width;
        let div_style = Style::default().fg(theme.gray_dim);
        for y in body.y..body.y + body.height {
            if let Some(cell) = buf.cell_mut((div_x, y)) {
                cell.set_symbol("\u{2502}");
                cell.set_style(div_style);
            }
        }
    }
    if !single || state.focus == Focus::Providers {
        buf.set_stringn(left.x, left.y, "Providers", left.width as usize, header);
        let mut row = 1u16;
        let start = (state.provider_index + 2).saturating_sub(left.height as usize);
        for (index, provider) in state.draft.providers.iter().enumerate().skip(start) {
            if row >= left.height {
                break;
            }
            let is_selected = state.focus == Focus::Providers && state.provider_index == index;
            let marker = if is_selected { ">" } else { " " };
            let is_default_provider = state
                .draft
                .default_model
                .starts_with(&format!("{}/", provider.id));
            let status_dot = if is_default_provider {
                crate::glyphs::filled_dot()
            } else {
                "\u{25cb}"
            };
            let style = if is_selected { selected } else { normal };
            let models = provider.models.len();
            let line = format!(
                "{marker} {status_dot} {} {models} {}",
                provider.id,
                if models == 1 { "model" } else { "models" }
            );
            let line = if line.width() <= left.width as usize {
                line
            } else {
                let suffix = format!(" ({models})");
                let available = (left.width as usize).saturating_sub(4 + suffix.width());
                let name = crate::util::truncate_to_width(&provider.id, available);
                format!("{marker} {status_dot} {name}{suffix}")
            };
            let (end, _) = buf.set_stringn(
                left.x,
                left.y + row,
                line.as_str(),
                left.width as usize,
                style,
            );
            state.body_hits.push((
                Rect::new(left.x, left.y + row, end - left.x, 1),
                BodyAction::Provider(index),
            ));
            if !is_selected
                && is_default_provider
                && left.width > 2
                && let Some(cell) = buf.cell_mut((left.x + 2, left.y + row))
            {
                cell.set_style(Style::default().fg(theme.accent_success));
            }
            row += 1;
        }
        if row < left.height {
            let on_add = state.focus == Focus::Providers
                && state.provider_index == state.draft.providers.len();
            let (end, _) = buf.set_stringn(
                left.x,
                left.y + row,
                if on_add {
                    "> + Add provider"
                } else {
                    "  + Add provider"
                },
                left.width as usize,
                if on_add { selected } else { dim },
            );
            state.body_hits.push((
                Rect::new(left.x, left.y + row, end - left.x, 1),
                BodyAction::Provider(state.draft.providers.len()),
            ));
        }

        if single {
            return;
        }
    }

    let selected_row = rows.iter().position(|r| matches!(r, Row::Field(index, _) if state.focus == Focus::Detail && *index == state.detail_index)).unwrap_or(0);
    let offset = (selected_row + 1).saturating_sub(right.height as usize);
    for (line_y, row) in (right.y..right.bottom()).zip(rows.into_iter().skip(offset)) {
        let (index, field) = match row {
            Row::Header(text) => {
                buf.set_stringn(right.x, line_y, text, right.width as usize, header);
                continue;
            }
            Row::Models(count) => {
                let hint = if state.is_editing() { "" } else { "   a add" };
                let heading = state
                    .selected_provider()
                    .map(|provider| {
                        let title = format!("Models in {} ({count}){hint}", provider.id);
                        if title.width() <= right.width as usize {
                            title
                        } else {
                            format!("Models ({count}){hint}")
                        }
                    })
                    .unwrap_or_else(|| "Models".to_string());
                let (end, _) =
                    buf.set_stringn(right.x, line_y, &heading, right.width as usize, header);
                if !hint.is_empty() && heading.width() <= usize::from(right.width) {
                    let width = hint.trim_start().width() as u16;
                    state.body_hits.push((
                        Rect::new(end - width, line_y, width, 1),
                        BodyAction::AddModel,
                    ));
                }
                continue;
            }
            Row::Empty => {
                buf.set_stringn(
                    right.x,
                    line_y,
                    "  no models yet",
                    right.width as usize,
                    dim,
                );
                continue;
            }
            Row::Field(index, field) => (index, field),
        };
        let focused = state.focus == Focus::Detail && state.detail_index == index;
        let style = if focused { selected } else { normal };
        let width = usize::from(right.width.saturating_sub(2));
        let label = field_label(field);
        if focused && let Some(editor) = state.editor() {
            let available = width.saturating_sub(1).min(label.len());
            let prefix = label.get(..available).unwrap_or_default();
            let (x, _) = buf.set_stringn(
                right.x,
                line_y,
                format!("> {prefix}"),
                right.width as usize,
                selected,
            );
            let room = usize::from(right.right().saturating_sub(x));
            let viewport = editor.viewport(room);
            let visible = editor.text().get(viewport.visible_byte_range).unwrap_or("");
            buf.set_stringn(x, line_y, visible, room, normal);
            if viewport.cursor_display_column < room {
                buf[(x + viewport.cursor_display_column as u16, line_y)]
                    .set_style(theme.block_cursor_over(theme.bg_base));
            }
            continue;
        }
        let (text, tools) = field_line(state, field, width);
        let text = crate::util::truncate_to_width(&text, width);
        let shown = if focused {
            format!("> {text}")
        } else {
            format!("  {text}")
        };
        let (end, _) = buf.set_stringn(right.x, line_y, &shown, right.width as usize, style);
        let mut start = right.x;
        if let Some(span) = tools {
            let x = right.x + 2 + span.start as u16;
            let width = span.len() as u16;
            state.body_hits.push((
                Rect::new(start, line_y, x - start, 1),
                BodyAction::Field(index),
            ));
            state.body_hits.push((
                Rect::new(x, line_y, width, 1),
                BodyAction::ToggleTools(index),
            ));
            start = x + width;
        }
        if end > start {
            state.body_hits.push((
                Rect::new(start, line_y, end - start, 1),
                BodyAction::Field(index),
            ));
        }
    }
}

fn is_model_section(field: DetailField) -> bool {
    matches!(field, DetailField::ModelSummary(_) | DetailField::AddModel)
}

fn is_session(field: DetailField) -> bool {
    matches!(
        field,
        DetailField::DefaultModel
            | DetailField::ThinkingBudget
            | DetailField::TimeoutSeconds
            | DetailField::DefaultProvider
    )
}

fn field_label(field: DetailField) -> &'static str {
    match field {
        DetailField::ProviderId | DetailField::DefaultProvider => "Provider   ",
        DetailField::BaseUrl => "API URL    ",
        DetailField::ApiKey => "API key    ",
        DetailField::ModelId(_) => "    id       ",
        DetailField::ModelName(_) => "    name     ",
        DetailField::ModelBaseUrl(_) => "    API URL  ",
        DetailField::ModelApiKey(_) => "    API key  ",
        DetailField::ModelContext(_) => "    context  ",
        DetailField::ModelOutput(_) => "    output   ",
        DetailField::DefaultModel => "Model      ",
        DetailField::ThinkingBudget => "Reasoning  ",
        DetailField::TimeoutSeconds => "Timeout    ",
        DetailField::AddModel | DetailField::ImportAccount(_) | DetailField::ModelSummary(_) => "",
    }
}

fn field_line(
    state: &ModelConfigState,
    field: DetailField,
    width: usize,
) -> (String, Option<std::ops::Range<usize>>) {
    if let DetailField::ModelSummary(index) = field {
        return model_summary(state, index, width);
    }
    let value = state.field_text(field).unwrap_or_default();
    let text = match field {
        DetailField::ImportAccount(import) => {
            let name = match import {
                AccountImport::Codex => "Codex",
                AccountImport::Cursor => "Cursor",
                AccountImport::Grok => "Legacy CLI",
                AccountImport::Quark => "Quark",
            };
            let mark = if state.draft.import_accounts.contains(&import) {
                "x"
            } else {
                " "
            };
            format!("[{mark}] {name}")
        }
        DetailField::ApiKey | DetailField::ModelApiKey(_)
            if !value.is_empty() && !state.reveal_key =>
        {
            "••••••••".to_string()
        }
        DetailField::BaseUrl
        | DetailField::ApiKey
        | DetailField::DefaultProvider
        | DetailField::DefaultModel
            if value.is_empty() =>
        {
            "not set".to_string()
        }
        DetailField::ModelBaseUrl(_) | DetailField::ModelApiKey(_) if value.is_empty() => {
            "inherit".to_string()
        }
        DetailField::AddModel => "+ Add model".to_string(),
        DetailField::ThinkingBudget => format!("{} tokens", blank(&value, "runtime default")),
        DetailField::TimeoutSeconds => format!("{} sec", blank(&value, "runtime default")),
        _ => value,
    };
    (format!("{}{text}", field_label(field)), None)
}

fn model_summary(
    state: &ModelConfigState,
    index: usize,
    width: usize,
) -> (String, Option<std::ops::Range<usize>>) {
    let Some(provider) = state.selected_provider() else {
        return ("model".to_string(), None);
    };
    let Some(model) = provider.models.get(index) else {
        return ("model".to_string(), None);
    };
    let tools = if model.tool_call {
        "tools on"
    } else {
        "tools off"
    };
    let catalog_id = format!("{}/{}", provider.id, model.id);
    let is_default = state.draft.default_model == catalog_id;
    let default_mark = if is_default { "  \u{2605} default" } else { "" };
    let ctx_badge = if model.context > 0 {
        format!(
            "  ctx {}",
            crate::views::context_bar::fmt_tokens(u64::from(model.context))
        )
    } else {
        String::new()
    };
    let full = format!(
        "{}. {}   {}   {tools}{ctx_badge}{default_mark}",
        index + 1,
        model.id,
        model.name
    );
    if full.width() <= width {
        let end = full.width() - ctx_badge.width() - default_mark.width();
        return (full, Some(end - tools.width()..end));
    }

    let star = if is_default { "\u{2605} " } else { "" };
    let prefix = format!("{}. {star}", index + 1);
    let badges = format!("{ctx_badge}  {tools}");
    let has_tools = prefix.width() + model.id.width() + badges.width() <= width;
    let suffix = if has_tools { badges } else { ctx_badge };
    let id_width = width.saturating_sub(prefix.width() + suffix.width());
    let id = crate::util::truncate_to_width(&model.id, id_width);
    let line = format!("{prefix}{id}{suffix}");
    let toggle = has_tools.then(|| line.width() - tools.width()..line.width());
    (line, toggle)
}

fn blank(value: &str, fallback: &str) -> String {
    if value.is_empty() {
        fallback.to_string()
    } else {
        value.to_string()
    }
}
