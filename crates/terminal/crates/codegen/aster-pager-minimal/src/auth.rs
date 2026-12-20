//! Minimal-mode sign-in / folder-trust rendering for the live region.
//!
//! Minimal has no welcome screen, so before any agent session exists the live region shows the sign-in flow itself.
//! [`draw_live`](super::live::draw_live) maps [`AuthState`] and [`TrustState`] to a [`MinimalAuthHint`] and renders it via [`render_auth`].

use std::path::PathBuf;
use unicode_width::UnicodeWidthStr;

use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};

use aster_pager::app::app_view::{AuthState, TrustState};
use aster_pager::theme::Theme;

/// What the minimal live region shows when there is no active agent yet.
/// Computed before the draw closure so the closure can own it.
pub(super) enum MinimalAuthHint {
    /// Interactive sign-in underway: show the URL (when known) and the device code (when the URL carries one).
    /// Covers device flow and the external command flow, where the provider opens its own browser and `url` may be `None`.
    SigningIn {
        url: Option<String>,
        code: Option<String>,
    },
    /// The last sign-in attempt failed; show the error.
    Failed(String),
    /// Authenticated, but the cwd has untrusted repo-local config: ask before creating a session.
    /// Input (y/Enter trust, n/Esc quit) is handled by the welcome interceptor in `AppView::handle_input`; this is render-only.
    TrustFolder { workspace: PathBuf },
    /// Authenticated and trusted; the session is being created (brief transient).
    Starting,
}

/// Map the app's auth and trust state to what the no-agent live region should show.
/// Mirrors the welcome screen's gate order: trust is only offered after auth is `Done`, when the user has access and is not ZDR-blocked.
/// Those gates already block sessions, and the input interceptor only answers trust under the same conditions.
pub(super) fn minimal_auth_hint(
    auth: &AuthState,
    trust: &TrustState,
    has_access: bool,
    is_zdr_blocked: bool,
) -> MinimalAuthHint {
    match auth {
        AuthState::Authenticating { auth_url, .. } => MinimalAuthHint::SigningIn {
            url: auth_url.clone(),
            code: auth_url
                .as_deref()
                .and_then(device_user_code)
                .map(str::to_owned),
        },
        AuthState::Pending { error: Some(err) } => MinimalAuthHint::Failed(err.clone()),
        // Login is starting (auto-triggered at startup); the URL arrives via AuthUrlReady, which flips us to `Authenticating`
        AuthState::Pending { error: None } => MinimalAuthHint::SigningIn {
            url: None,
            code: None,
        },
        AuthState::Done if has_access && !is_zdr_blocked => {
            if let TrustState::Pending { workspace } = trust {
                MinimalAuthHint::TrustFolder {
                    workspace: workspace.clone(),
                }
            } else {
                MinimalAuthHint::Starting
            }
        }
        AuthState::Done => MinimalAuthHint::Starting,
    }
}

const TRUST_KEYS: &str = "Enter or y to trust · n or Esc to quit";

/// Rows the no-agent live region needs for `hint`, including wrapped text.
/// Used by the overlay host so the viewport grows enough to show the trust question instead of clipping to the idle prompt height.
pub(super) fn auth_hint_rows(hint: &MinimalAuthHint, width: u16) -> u16 {
    match hint {
        // header + blank + "Opening browser…"
        MinimalAuthHint::SigningIn { url: None, code: _ } => 3,
        // header + blank + "Open this URL" + url rows + optional code block + blank + "Waiting…"
        MinimalAuthHint::SigningIn {
            url: Some(url),
            code,
        } => {
            let url_rows = wrapped_rows(url, width).len();
            let code_rows = if code.is_some() { 2 } else { 0 }; // blank + "Code: …"
            u16::try_from(5 + url_rows + code_rows).unwrap_or(u16::MAX)
        }
        // "Sign-in failed" + blank + error
        MinimalAuthHint::Failed(err) => {
            u16::try_from(2 + error_rows(err, width).len()).unwrap_or(u16::MAX)
        }
        // question + path rows + blank + 2 warning + blank + 2 menu + blank + hint
        MinimalAuthHint::TrustFolder { workspace } => {
            let path = workspace.display().to_string();
            let path_rows = wrapped_rows(&path, width).len();
            let chrome = if usize::from(width) < TRUST_KEYS.width() {
                6
            } else {
                9
            };
            u16::try_from(path_rows + chrome).unwrap_or(u16::MAX)
        }
        MinimalAuthHint::Starting => 1,
    }
}

/// Keep URLs and paths contiguous and split only between display graphemes.
fn wrapped_rows(text: &str, width: u16) -> Vec<String> {
    let printable: String = text.chars().filter(|c| !c.is_control()).collect();
    let mut rest = printable.as_str();
    let mut rows = Vec::new();
    while !rest.is_empty() {
        let end = aster_pager::util::byte_offset_at_width(rest, usize::from(width));
        if end == 0 {
            rows.push("…".into());
            break;
        }
        let (row, tail) = rest.split_at(end);
        rows.push(row.to_owned());
        rest = tail;
    }
    rows
}

fn error_rows(text: &str, width: u16) -> Vec<Line<'static>> {
    text.lines()
        .flat_map(|line| {
            let line = Line::from(line.to_owned());
            aster_pager::render::wrapping::word_wrap_line(&line, usize::from(width.max(1)))
                .into_iter()
                .map(|row| Line::from(row.to_string()))
                .collect::<Vec<_>>()
        })
        .collect()
}

/// Parse the device-flow `user_code` from a verification URL (`None` if absent or malformed).
/// Mirrors `views::welcome::extract_user_code`, kept local so minimal does not depend on welcome-screen internals.
fn device_user_code(url: &str) -> Option<&str> {
    let code = url
        .split('?')
        .nth(1)?
        .split('&')
        .find_map(|kv| kv.strip_prefix("user_code="))?;
    (!code.is_empty() && code.chars().all(|c| c.is_ascii_alphanumeric() || c == '-'))
        .then_some(code)
}

/// Write `line` at row `y` (when it fits) and return the next row.
fn put_line(buf: &mut Buffer, area: Rect, y: u16, bottom: u16, line: Line<'_>) -> u16 {
    if y < bottom {
        buf.set_line(area.x, y, &line, area.width);
        y + 1
    } else {
        y
    }
}

fn render_url(
    buf: &mut Buffer,
    area: Rect,
    mut y: u16,
    bottom: u16,
    rows: Vec<String>,
    style: Style,
) -> u16 {
    let remaining = usize::from(bottom.saturating_sub(y));
    let clipped = rows.len() > remaining;
    for (i, row) in rows.into_iter().take(remaining).enumerate() {
        if clipped && i + 1 == remaining {
            let label = aster_pager::util::truncate_to_width(
                &row,
                usize::from(area.width.saturating_sub(1)),
            );
            return put_line(
                buf,
                area,
                y,
                bottom,
                Line::from(Span::styled(
                    format!("{}…", label.trim_end_matches('…')),
                    style,
                )),
            );
        }
        y = put_line(buf, area, y, bottom, Line::from(Span::styled(row, style)));
    }
    y
}

/// Render the sign-in / trust flow (or transient status) in the live region when no agent exists yet.
/// Top-aligned in `area`; clips to its height.
pub(super) fn render_auth(buf: &mut Buffer, area: Rect, theme: &Theme, hint: &MinimalAuthHint) {
    let area = area.intersection(buf.area);
    if area.width == 0 || area.height == 0 {
        return;
    }
    let bottom = area.y + area.height;
    let fit = |long: &'static str, short: &'static str| {
        if long.width() <= usize::from(area.width) {
            long
        } else {
            short
        }
    };
    let mut y = area.y;
    let gray = theme.muted().bg(Color::Reset);
    let bold = Style::default()
        .fg(theme.text_primary)
        .add_modifier(Modifier::BOLD)
        .bg(Color::Reset);

    match hint {
        MinimalAuthHint::SigningIn { url, code } => {
            y = put_line(
                buf,
                area,
                y,
                bottom,
                Line::from(Span::styled("Sign in to Aster", bold)),
            );
            if let Some(url) = url {
                let rows = wrapped_rows(url, area.width);
                let fixed = 3 + rows.len() + usize::from(code.is_some());
                let spare = usize::from(area.height).saturating_sub(fixed);
                y += u16::from(spare >= 1);
                if fixed <= usize::from(area.height) {
                    let prompt = fit(
                        "Open this URL in your browser to approve:",
                        "Open in browser:",
                    );
                    y = put_line(buf, area, y, bottom, Line::from(Span::styled(prompt, gray)));
                }
                let reserved = 1 + u16::from(code.is_some());
                y = render_url(
                    buf,
                    area,
                    y,
                    bottom.saturating_sub(reserved),
                    rows,
                    Style::default().fg(theme.accent_user).bg(Color::Reset),
                );
                if let Some(code) = code {
                    y += u16::from(spare >= 3);
                    y = put_line(
                        buf,
                        area,
                        y,
                        bottom,
                        Line::from(vec![
                            Span::styled("Code: ", gray),
                            Span::styled(code.clone(), bold),
                        ]),
                    );
                }
                y += u16::from(spare >= 2);
                let status = fit("Waiting for approval…", "Waiting…");
                put_line(buf, area, y, bottom, Line::from(Span::styled(status, gray)));
            } else {
                y += u16::from(area.height >= 3);
                let status = fit("Opening your browser to sign in…", "Opening browser…");
                put_line(buf, area, y, bottom, Line::from(Span::styled(status, gray)));
            }
        }
        MinimalAuthHint::Failed(err) => {
            let warn = Style::default()
                .fg(theme.warning)
                .add_modifier(Modifier::BOLD)
                .bg(Color::Reset);
            y = put_line(
                buf,
                area,
                y,
                bottom,
                Line::from(Span::styled("Sign-in failed", warn)),
            );
            let rows = error_rows(err, area.width);
            y += u16::from(usize::from(area.height) > rows.len() + 1);
            for row in rows {
                y = put_line(buf, area, y, bottom, row.style(gray));
            }
        }
        MinimalAuthHint::TrustFolder { workspace } => {
            let rows = wrapped_rows(&workspace.display().to_string(), area.width);
            let spare = usize::from(area.height).saturating_sub(rows.len() + 4);
            let title = fit(
                "Do you trust the contents of this directory?",
                "Trust this folder?",
            );
            y = put_line(buf, area, y, bottom, Line::from(Span::styled(title, bold)));
            y = render_url(
                buf,
                area,
                y,
                bottom.saturating_sub(3),
                rows,
                Style::default().fg(theme.accent_user).bg(Color::Reset),
            );
            y += u16::from(spare >= 2);
            let warning = if area.width >= 50 {
                [
                    "Aster may run or modify contents in this directory,",
                    "posing security risks.",
                ]
            } else {
                ["Risk: Aster may run", "or edit files here."]
            };
            for text in warning {
                if y < bottom.saturating_sub(1) {
                    y = put_line(buf, area, y, bottom, Line::from(Span::styled(text, gray)));
                }
            }
            y += u16::from(spare >= 1);
            if spare >= 5 && usize::from(area.width) >= TRUST_KEYS.width() {
                for (key, label) in [("y", "  Yes, proceed"), ("n", "  No, quit")] {
                    y = put_line(
                        buf,
                        area,
                        y,
                        bottom,
                        Line::from(vec![Span::styled(key, bold), Span::styled(label, gray)]),
                    );
                }
                y += 1;
            }
            let keys = if usize::from(area.width) >= TRUST_KEYS.width() {
                TRUST_KEYS
            } else {
                "y: trust · n: quit"
            };
            put_line(buf, area, y, bottom, Line::from(Span::styled(keys, gray)));
        }
        MinimalAuthHint::Starting => {
            let _ = put_line(
                buf,
                area,
                y,
                bottom,
                Line::from(Span::styled(
                    fit("Signing in… starting your session.", "Starting session…"),
                    gray,
                )),
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn device_user_code_parses_verification_url() {
        assert_eq!(
            device_user_code("https://accounts.aster.ai/oauth2/device?user_code=ABCD-EFGH"),
            Some("ABCD-EFGH")
        );
        assert_eq!(
            device_user_code("https://accounts.aster.ai/oauth2/device"),
            None
        );
        assert_eq!(device_user_code("https://x/device?other=1"), None);
    }

    #[test]
    fn auth_hint_maps_auth_state() {
        use aster_pager::app::app_view::AuthMode;

        let trust_done = TrustState::Done;

        // Device flow maps to SigningIn carrying the URL and the parsed code
        let st = AuthState::Authenticating {
            request_seq: 1,
            handle: None,
            auth_url: Some("https://accounts.aster.ai/device?user_code=ABCD-EFGH".into()),
            mode: AuthMode::Device,
        };
        match minimal_auth_hint(&st, &trust_done, true, false) {
            MinimalAuthHint::SigningIn { url, code } => {
                assert_eq!(
                    url.as_deref(),
                    Some("https://accounts.aster.ai/device?user_code=ABCD-EFGH")
                );
                assert_eq!(code.as_deref(), Some("ABCD-EFGH"));
            }
            _ => panic!("expected SigningIn"),
        }

        // External command flow maps to SigningIn with the URL and no code
        let st = AuthState::Authenticating {
            request_seq: 2,
            handle: None,
            auth_url: Some("https://provider.example/login".into()),
            mode: AuthMode::Command,
        };
        match minimal_auth_hint(&st, &trust_done, true, false) {
            MinimalAuthHint::SigningIn { url, code } => {
                assert_eq!(url.as_deref(), Some("https://provider.example/login"));
                assert!(code.is_none());
            }
            _ => panic!("expected SigningIn"),
        }

        assert!(matches!(
            minimal_auth_hint(&AuthState::Done, &trust_done, true, false),
            MinimalAuthHint::Starting
        ));
        assert!(matches!(
            minimal_auth_hint(
                &AuthState::Pending {
                    error: Some("nope".into())
                },
                &trust_done,
                true,
                false
            ),
            MinimalAuthHint::Failed(_)
        ));
    }

    #[test]
    fn auth_hint_maps_pending_trust_after_auth() {
        let trust = TrustState::Pending {
            workspace: PathBuf::from("/tmp/untrusted-repo"),
        };
        match minimal_auth_hint(&AuthState::Done, &trust, true, false) {
            MinimalAuthHint::TrustFolder { workspace } => {
                assert_eq!(workspace, PathBuf::from("/tmp/untrusted-repo"));
            }
            _ => panic!("expected TrustFolder"),
        }

        // Access / ZDR gates suppress the trust question (matches welcome and the input interceptor)
        assert!(matches!(
            minimal_auth_hint(&AuthState::Done, &trust, false, false),
            MinimalAuthHint::Starting
        ));
        assert!(matches!(
            minimal_auth_hint(&AuthState::Done, &trust, true, true),
            MinimalAuthHint::Starting
        ));

        // Trust is not offered while auth is still in flight.
        assert!(matches!(
            minimal_auth_hint(&AuthState::Pending { error: None }, &trust, true, false),
            MinimalAuthHint::SigningIn { .. }
        ));
    }

    #[test]
    fn render_auth_shows_url_and_code() {
        let theme = Theme::current();
        let area = Rect::new(0, 0, 80, 12);
        let mut buf = Buffer::empty(area);
        let hint = MinimalAuthHint::SigningIn {
            url: Some("https://accounts.aster.ai/device?user_code=ABCD-EFGH".into()),
            code: Some("ABCD-EFGH".into()),
        };
        render_auth(&mut buf, area, &theme, &hint);
        let text = crate::buffer_text(&buf);
        assert!(text.contains("Sign in to Aster"), "header: {text:?}");
        assert!(text.contains("accounts.aster.ai/device"), "url: {text:?}");
        assert!(text.contains("ABCD-EFGH"), "device code: {text:?}");
        assert!(
            text.contains("Waiting for approval"),
            "waiting line: {text:?}"
        );
    }

    #[test]
    fn render_auth_shows_trust_question() {
        let theme = Theme::current();
        let area = Rect::new(0, 0, 80, 14);
        let mut buf = Buffer::empty(area);
        let hint = MinimalAuthHint::TrustFolder {
            workspace: PathBuf::from("/home/agent/project"),
        };
        render_auth(&mut buf, area, &theme, &hint);
        let text = crate::buffer_text(&buf);
        assert!(
            text.contains("Do you trust the contents of this directory?"),
            "question: {text:?}"
        );
        assert!(
            text.contains("/home/agent/project"),
            "workspace path: {text:?}"
        );
        assert!(text.contains("Yes, proceed"), "yes option: {text:?}");
        assert!(text.contains("No, quit"), "no option: {text:?}");
        assert!(text.contains("Enter or y to trust"), "hint line: {text:?}");
        assert!(text.contains("posing security risks"), "warning: {text:?}");
    }

    #[test]
    fn auth_hint_rows_covers_trust_path_wrap() {
        let long = "x".repeat(200);
        let hint = MinimalAuthHint::TrustFolder {
            workspace: PathBuf::from(long),
        };
        let rows = auth_hint_rows(&hint, 40);
        // The 200-char path wraps to 5 rows at width 40, so the total sits well above the fixed rows
        assert!(rows >= 12, "expected room for wrapped path, got {rows}");
    }
}

#[cfg(test)]
#[path = "auth_layout_tests.rs"]
mod auth_layout_tests;
