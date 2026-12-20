//! Feedback modal layout and rendering.

use ratatui::buffer::Buffer;
use ratatui::layout::Rect;

use super::{
    CANCEL_SHORTCUT_ID, DraftSubmitTerminal, DraftsState, FEEDBACK_TABS, FeedbackModalRender,
    FeedbackModalState, FeedbackModalStep, FeedbackTab, FeedbackTraceChoice,
};
use crate::theme::Theme;
use crate::views::modal_window::footer_key;
use crate::views::modal_window::{self, ModalSizing, ModalWindowConfig, Shortcut};
use crate::views::prompt_widget::PromptStyle;

impl FeedbackModalState {
    pub fn render(
        &mut self,
        buf: &mut Buffer,
        area: Rect,
        theme: &Theme,
        compact: bool,
    ) -> Option<FeedbackModalRender> {
        self.trace_rows = Rect::default();
        self.window.active_tab = self.active_tab().index();
        if self.active_tab() == FeedbackTab::Drafts {
            return self.render_drafts(buf, area, theme, compact);
        }
        let trace_selected = match &self.step {
            FeedbackModalStep::Trace { selected, .. } => Some(*selected),
            _ => None,
        };
        // The order seeded at open; membership is identical to the payload's.
        let fields = self.field_order.clone();
        let shortcuts: &[Shortcut<'static>] = match self.submit_terminal {
            Some(DraftSubmitTerminal::OutcomeUnknown) => Self::UNKNOWN_SUBMIT_SHORTCUTS,
            Some(DraftSubmitTerminal::CleanupFailed) => Self::TERMINAL_SUBMIT_SHORTCUTS,
            None if trace_selected.is_some() => Self::TRACE_SHORTCUTS,
            None if self.enum_picker.is_some() => Self::PICKER_SHORTCUTS,
            None if self.metadata_focus.is_some() => Self::METADATA_SHORTCUTS,
            None if fields.is_empty() => Self::WRITE_SHORTCUTS,
            None => Self::WRITE_SHORTCUTS_WITH_LABELS,
        };
        let mut config = Self::window_config(shortcuts, compact, trace_selected.is_some());
        config.sizing = config.sizing.fit_picker(area, config.shortcuts);
        if trace_selected.is_some() && config.sizing.content_width(area) < 20 {
            config.sizing.h_pad = 1;
        }
        let minimum =
            if trace_selected.is_some() || (self.error.is_some() && self.enum_picker.is_none()) {
                4
            } else if self.enum_picker.is_some() {
                3
            } else {
                2
            };
        if area.height < config.sizing.footer_lines + 4 + minimum {
            config.sizing.footer_lines = config.sizing.footer_lines.saturating_sub(1);
        }
        let (prompt, disclosure);
        let trace_lines = if trace_selected.is_some() {
            let width = usize::from(config.sizing.content_width(area));
            prompt = ratatui::text::Line::styled(
                self.trace_prompt(),
                ratatui::style::Style::default().fg(theme.text_primary),
            );
            disclosure = ratatui::text::Line::styled(
                "One archive of this session is sent with this report only. Nothing is turned on for future sessions.",
                ratatui::style::Style::default().fg(theme.gray),
            );
            let lines: Vec<_> = [&prompt, &disclosure]
                .into_iter()
                .flat_map(|text| crate::render::wrapping::word_wrap_line(text, width.max(1)))
                .collect();

            let rows = lines.len()
                + 1
                + FeedbackTraceChoice::ALL.len()
                + 2 * usize::from(self.error.is_some());
            // One tab row and its separator replace vertical padding.
            config.sizing.v_pad = 2;
            config.sizing.v_margin = 0;
            config.sizing = config.sizing.fit_body_rows(area, rows);
            lines
        } else {
            if self.error.is_some() {
                config.sizing.v_margin = config
                    .sizing
                    .v_margin
                    .min(area.height.saturating_sub(18) / 2);
            }
            Vec::new()
        };
        self.metadata_row_areas.clear();
        let areas = modal_window::render_modal_with_body_minimum(
            buf,
            area,
            &mut self.window,
            &config,
            theme,
            minimum,
        )?;
        if let Some(selected) = trace_selected {
            self.render_trace_step(buf, areas.content, theme, selected, trace_lines);
            // The composer is hidden behind the question, so there is no caret to place.
            return Some(FeedbackModalRender {
                cursor: None,
                post_flush: None,
            });
        }
        let mut content = areas.content;
        // Reserve one full-width row per supplied enum, but only while the composer keeps at
        // least two rows; a too-small render drops the labels, never the draft.
        let label_rows = fields.len() as u16;
        let body_rows = if self.enum_picker.is_some() { 3 } else { 2 };
        if label_rows > 0 && content.height >= label_rows + body_rows {
            self.render_metadata_rows(buf, content, areas.inner_x, theme, &fields);
            let inset = label_rows + u16::from(content.height > label_rows + body_rows);
            content.y += inset;
            content.height -= inset;
        } else {
            // No rows on screen (absent enums or a too-small render, e.g. after a resize):
            // nothing is focusable, and a lingering focus would only hide the caret.
            if label_rows > 0 && self.enum_picker.is_none() && self.submit_terminal.is_none() {
                config.shortcuts = Self::WRITE_SHORTCUTS;
                modal_window::render_modal_with_body_minimum(
                    buf,
                    area,
                    &mut self.window,
                    &config,
                    theme,
                    minimum,
                )?;
            }
            if self.enum_picker.is_none() {
                self.metadata_focus = None;
            }
        }
        if self.enum_picker.is_some() {
            self.render_enum_picker(buf, content, areas.inner_x, areas.inner_width, theme);
            // The picker's search bar paints its own inverse-video cursor cell; no terminal caret.
            return Some(FeedbackModalRender {
                cursor: None,
                post_flush: None,
            });
        }
        if let Some(error) = self.error.as_deref()
            && content.width > 0
        {
            let message = ratatui::text::Line::styled(
                error,
                ratatui::style::Style::default().fg(theme.accent_error),
            );
            let lines = crate::render::wrapping::word_wrap_line(&message, content.width as usize);
            let count = lines.len().min(content.height.saturating_sub(2) as usize);
            content.height -= count as u16;
            for (row, line) in lines.iter().take(count).enumerate() {
                buf.set_line(
                    content.x,
                    content.bottom() + row as u16,
                    line,
                    content.width,
                );
            }
        }
        let prompt_result =
            self.composer
                .draw(buf, content, Some(area), &Self::prompt_style(), None, None);
        Some(FeedbackModalRender {
            // The terminal caret is the composer-focus signal; a focused label row hides it.
            cursor: if self.metadata_focus.is_some() {
                None
            } else {
                prompt_result.cursor_pos
            },
            post_flush: prompt_result.post_flush_escapes.map(Into::into),
        })
    }

    fn render_drafts(
        &mut self,
        buf: &mut Buffer,
        area: Rect,
        theme: &Theme,
        compact: bool,
    ) -> Option<FeedbackModalRender> {
        let pending = if self.draft_delete.is_some() {
            Some("Deleting…")
        } else if self.draft_load.is_some() {
            Some("Opening draft…")
        } else {
            None
        };
        let confirm = if self.discard_confirm.is_some() {
            Some(("Discard current edits and open this draft?", "y discard"))
        } else {
            self.delete_confirm.as_ref().map(|id| {
                let question = if self.metadata.draft_id.as_ref() == Some(id) {
                    "Delete the recovery copy? Current edits will remain."
                } else {
                    "Delete this draft?"
                };
                (question, "y delete")
            })
        };
        let mut shortcuts = Vec::new();
        let mut body_rows = 3;
        let mut filtered_count = None;
        if pending.is_none() {
            if let Some((_, label)) = confirm {
                shortcuts.push(Shortcut {
                    label,
                    clickable: true,
                    id: footer_key::YES,
                });
                shortcuts.push(Shortcut {
                    label: "Esc cancel",
                    clickable: true,
                    id: footer_key::ESC,
                });
            } else if let DraftsState::Browse {
                rows,
                search_focused,
                selected_id,
                error,
                query,
            } = &self.drafts
            {
                // Size against the original list so typing a filter never moves the search field.
                body_rows =
                    2 + rows.len().max(1) + usize::from(error.is_some() || self.error.is_some());
                let visible = self.visible_drafts();
                if *search_focused && !query.text().is_empty() {
                    filtered_count = Some(visible.len());
                }
                if rows.len() > 1 {
                    let mut up = Shortcut::UP;
                    let mut down = Shortcut::DOWN;
                    up.clickable = visible.first().map(|draft| &draft.id) != selected_id.as_ref();
                    down.clickable = visible.last().map(|draft| &draft.id) != selected_id.as_ref();
                    shortcuts.extend([up, down]);
                }
                if *search_focused {
                    shortcuts.push(Shortcut {
                        label: "Esc exit search",
                        clickable: true,
                        id: footer_key::ESC,
                    });
                } else {
                    shortcuts.push(Shortcut {
                        label: "/ search",
                        clickable: true,
                        id: footer_key::SEARCH,
                    });
                }
                if !rows.is_empty() {
                    shortcuts.push(Shortcut {
                        label: "Enter open",
                        clickable: true,
                        id: footer_key::ENTER,
                    });
                    if !search_focused {
                        shortcuts.push(Shortcut {
                            label: "d delete",
                            clickable: true,
                            id: footer_key::DELETE,
                        });
                    }
                }
                modal_window::push_vim_search_button(&mut shortcuts, *search_focused);
            }
        }
        let mut config = Self::window_config(&[], compact, false);
        config.sizing = config
            .sizing
            .fit_picker(area, &shortcuts)
            .limit_body(area, body_rows);
        if matches!(self.drafts, DraftsState::Unloaded) {
            config.sizing.v_pad = 2;
            config.sizing = config.sizing.fit_body_rows(area, body_rows);
        }
        // Only shrink the controls after measuring the unfiltered footer. A
        // wrapped footer otherwise shifts the search row on odd-height grids.
        if let Some(count) = filtered_count {
            shortcuts.retain_mut(|shortcut| match shortcut.id {
                footer_key::UP | footer_key::DOWN => count > 1,
                footer_key::ENTER => count > 0,
                footer_key::ESC => {
                    shortcut.label = "Esc clear";
                    true
                }
                _ => true,
            });
        }
        config.shortcuts = &shortcuts;
        if area.height < config.sizing.footer_lines + 7 {
            config.sizing.footer_lines = config.sizing.footer_lines.saturating_sub(1);
        }

        self.draft_search_area = None;
        self.draft_row_areas.clear();
        let areas = modal_window::render_modal_window(buf, area, &mut self.window, &config, theme)?;
        let content = areas.content;
        let normal = ratatui::style::Style::default().fg(theme.text_secondary);
        let dim = ratatui::style::Style::default().fg(theme.gray);
        if let Some(message) = pending.or_else(|| confirm.map(|(question, _)| question)) {
            let text = ratatui::text::Line::styled(message, normal);
            for (y, line) in (content.y..content.bottom()).zip(
                crate::render::wrapping::word_wrap_line(&text, content.width as usize),
            ) {
                buf.set_line(content.x, y, &line, content.width);
            }
            return Some(FeedbackModalRender {
                cursor: None,
                post_flush: None,
            });
        }
        let error = matches!(&self.drafts, DraftsState::Browse { error: Some(_), .. })
            || self.error.is_some();
        let divider = content.height >= 3 + u16::from(error);
        if matches!(self.drafts, DraftsState::Browse { .. }) {
            let header_rows = 1 + usize::from(divider) + usize::from(error);
            self.update_drafts_viewport((content.height as usize).saturating_sub(header_rows));
        }
        match &self.drafts {
            DraftsState::Unloaded => {
                let text = ratatui::text::Line::styled("Open Drafts to load saved feedback.", dim);
                for (y, line) in
                    (content.y..content.bottom()).zip(crate::render::wrapping::word_wrap_line(
                        &text,
                        usize::from(content.width).max(1),
                    ))
                {
                    buf.set_line(content.x, y, &line, content.width);
                }
            }
            DraftsState::Loading { .. } => {
                buf.set_stringn(
                    content.x,
                    content.y,
                    "Loading drafts…",
                    content.width as usize,
                    dim,
                );
            }
            DraftsState::Browse {
                rows,
                selected_id,
                query,
                search_focused,
                error,
            } => {
                let mut y = content.y;
                if content.height > 0 {
                    self.draft_search_area = Some(Rect::new(content.x, y, content.width, 1));
                    crate::views::picker::render_line_editor_search_bar(
                        buf,
                        content.x,
                        y,
                        content.width,
                        theme,
                        query,
                        *search_focused,
                        true,
                        Some(theme.bg_base),
                    );
                    y = y.saturating_add(1);
                }
                if divider {
                    crate::views::picker::render_divider(
                        buf,
                        content.x,
                        y,
                        content.width,
                        theme,
                        Some(theme.bg_base),
                    );
                    y = y.saturating_add(1);
                }
                if let Some(error) = error.as_ref().or(self.error.as_ref())
                    && y < content.bottom()
                {
                    buf.set_stringn(
                        content.x,
                        y,
                        error,
                        content.width as usize,
                        ratatui::style::Style::default().fg(theme.accent_error),
                    );
                    y = y.saturating_add(1);
                }
                let capacity = content.bottom().saturating_sub(y) as usize;
                let visible: Vec<_> = self.visible_drafts().into_iter().cloned().collect();
                let mut rendered = 0usize;
                for draft in visible
                    .into_iter()
                    .skip(self.drafts_viewport_start)
                    .take(capacity)
                {
                    let is_selected = selected_id.as_ref() == Some(&draft.id);
                    let marker = if is_selected { "❯" } else { " " };
                    let preview = draft
                        .details
                        .lines()
                        .find(|line| !line.trim().is_empty())
                        .unwrap_or(draft.title.as_str());
                    let failure = draft
                        .failure_mode
                        .map(|value| format!(" · {}", value.label()))
                        .unwrap_or_default();
                    let r#type = draft.r#type.map_or("Unclassified", |value| value.label());
                    let task = draft.task_category.map_or("Other", |value| value.label());
                    let line = if content.width < 36 {
                        format!("{marker} {preview}")
                    } else {
                        format!("{marker} {type} · {task}{failure} · {preview}")
                    };
                    let line =
                        crate::render::line_utils::truncate_str(&line, content.width as usize);
                    let style = if is_selected {
                        ratatui::style::Style::default()
                            .fg(theme.text_primary)
                            .add_modifier(ratatui::style::Modifier::BOLD)
                    } else {
                        normal
                    };
                    buf.set_stringn(content.x, y, line, content.width as usize, style);
                    self.draft_row_areas
                        .push((draft.id.clone(), Rect::new(content.x, y, content.width, 1)));
                    y += 1;
                    rendered += 1;
                }
                if rendered == 0 && y < content.bottom() && error.is_none() && self.error.is_none()
                {
                    let empty = if rows.is_empty() {
                        "No drafts."
                    } else {
                        "No matching drafts."
                    };
                    buf.set_stringn(content.x, y, empty, content.width as usize, dim);
                }
            }
        }
        Some(FeedbackModalRender {
            cursor: None,
            post_flush: None,
        })
    }

    /// Keep the three choices visible when the full disclosure cannot fit.
    fn render_trace_step(
        &mut self,
        buf: &mut Buffer,
        content: Rect,
        theme: &Theme,
        selected: FeedbackTraceChoice,
        lines: Vec<ratatui::text::Line<'_>>,
    ) {
        if content.width == 0 {
            return;
        }
        let width = content.width as usize;
        let bottom = content.y.saturating_add(content.height);
        let mut y = content.y;
        let line = |buf: &mut Buffer, y: &mut u16, text: &str, style: ratatui::style::Style| {
            if *y < bottom {
                buf.set_stringn(content.x, *y, text, width, style);
                *y += 1;
            }
        };
        let choices = FeedbackTraceChoice::ALL.len();
        let compact = lines.len() + choices > usize::from(content.height) || width < 30;
        if compact {
            if usize::from(content.height) > choices {
                line(
                    buf,
                    &mut y,
                    "This session only",
                    ratatui::style::Style::default().fg(theme.text_primary),
                );
            }
        } else {
            for wrapped in lines {
                buf.set_line(content.x, y, &wrapped, content.width);
                y += 1;
            }
        }
        if usize::from(bottom - y) > choices {
            y += 1;
        }
        self.trace_rows = Rect::new(
            content.x,
            y,
            content.width,
            (bottom - y).min(choices as u16),
        );
        for (index, choice) in FeedbackTraceChoice::ALL.into_iter().enumerate() {
            let (marker, style) = if choice == selected {
                (
                    "\u{276F}",
                    ratatui::style::Style::default()
                        .fg(theme.text_primary)
                        .add_modifier(ratatui::style::Modifier::BOLD),
                )
            } else {
                (" ", ratatui::style::Style::default().fg(theme.gray))
            };
            let label = if compact {
                match choice {
                    FeedbackTraceChoice::SendThisSession => "Send trace once",
                    FeedbackTraceChoice::FeedbackOnly => "Feedback only",
                    FeedbackTraceChoice::NeverAsk => "Never ask again",
                }
            } else {
                choice.label()
            };
            line(
                buf,
                &mut y,
                &format!("{marker} {}. {label}", index + 1),
                style,
            );
        }
        if let Some(error) = &self.error {
            line(buf, &mut y, "", ratatui::style::Style::default());
            line(
                buf,
                &mut y,
                error,
                ratatui::style::Style::default().fg(theme.accent_error),
            );
        }
    }

    pub(super) fn prompt_style() -> PromptStyle {
        PromptStyle {
            show_prefix: false,
            placeholder_when_focused: true,
            placeholder_override: Some("Tell us what happened"),
            // Chips only: the fullscreen preview overlay would paint over the modal.
            image_preview: false,
            ..PromptStyle::overlay()
        }
    }

    const WRITE_SHORTCUTS: &[Shortcut<'static>] = &[
        Shortcut {
            label: "Enter submit",
            clickable: true,
            id: footer_key::ENTER,
        },
        Shortcut {
            label: "Esc cancel",
            clickable: true,
            id: CANCEL_SHORTCUT_ID,
        },
    ];

    const UNKNOWN_SUBMIT_SHORTCUTS: &[Shortcut<'static>] = &[Shortcut {
        label: "Esc close",
        clickable: true,
        id: CANCEL_SHORTCUT_ID,
    }];

    const TERMINAL_SUBMIT_SHORTCUTS: &[Shortcut<'static>] = &[Shortcut {
        label: "Esc close",
        clickable: true,
        id: CANCEL_SHORTCUT_ID,
    }];

    /// Same as [`Self::WRITE_SHORTCUTS`] plus the label-row hint; shown only when enums were supplied.
    const WRITE_SHORTCUTS_WITH_LABELS: &[Shortcut<'static>] = &[
        Shortcut {
            label: "Enter submit",
            clickable: true,
            id: footer_key::ENTER,
        },
        Shortcut {
            label: "↑/Tab labels",
            clickable: true,
            id: footer_key::TAB,
        },
        Shortcut {
            label: "Esc cancel",
            clickable: true,
            id: CANCEL_SHORTCUT_ID,
        },
    ];

    // Esc while a label row is focused returns to the composer, so no cancel hint here.
    const METADATA_SHORTCUTS: &[Shortcut<'static>] = &[
        Shortcut::UP,
        Shortcut::DOWN,
        Shortcut {
            label: "← prev",
            clickable: true,
            id: footer_key::LEFT,
        },
        Shortcut {
            label: "→ next",
            clickable: true,
            id: footer_key::RIGHT,
        },
        Shortcut {
            label: "Enter edit",
            clickable: true,
            id: footer_key::ENTER,
        },
        Shortcut {
            label: "Tab done",
            clickable: true,
            id: footer_key::TAB,
        },
    ];

    // Consent requires keyboard confirmation. Esc returns to Write.
    const TRACE_SHORTCUTS: &[Shortcut<'static>] = &[
        Shortcut {
            label: "Press Enter",
            clickable: false,
            id: 0,
        },
        Shortcut {
            label: "Esc back",
            clickable: true,
            id: footer_key::ESC,
        },
    ];

    pub(super) fn window_config<'a>(
        shortcuts: &'a [Shortcut<'a>],
        compact: bool,
        trace_step: bool,
    ) -> ModalWindowConfig<'a> {
        let mut sizing = ModalSizing::large().with_compact(compact);
        if trace_step {
            sizing.v_margin = sizing.v_margin.min(3);
        }
        ModalWindowConfig {
            title: "Feedback",
            tabs: Some(FEEDBACK_TABS),
            shortcuts,
            sizing,
            fold_info: None,
        }
    }
}
