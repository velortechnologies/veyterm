use veyterm::{gateway, incoming, journal, shared::*};

mod render;
#[cfg(test)]
use serde_json::Value;
use std::{io, sync::mpsc, time::Duration};

use crossterm::event::{self, Event, KeyCode, KeyEventKind, KeyModifiers};
use ratatui::{
    DefaultTerminal, Frame,
    layout::{Constraint, Layout},
    style::{Color, Modifier, Style},
    text::{Line, Span},
    widgets::{Block, List, ListItem, ListState, Paragraph},
};

const CYAN: Color = Color::Rgb(75, 230, 230);
const PINK: Color = Color::Rgb(240, 100, 190);
const MUTED: Color = Color::Rgb(125, 140, 160);
const BG: Color = Color::Rgb(13, 17, 26);

fn draw(frame: &mut Frame, app: &mut App) {
    let area = frame.area();
    frame.render_widget(
        Block::default().style(Style::default().bg(BG).fg(Color::White)),
        area,
    );
    let rows = Layout::vertical([
        Constraint::Length(0),
        Constraint::Length(if app.selected.is_some() { 0 } else { 3 }),
        Constraint::Min(1),
        Constraint::Length(2),
        Constraint::Length(if app.selected.is_none() {
            0
        } else {
            (app.input.lines().count() + usize::from(app.input.ends_with('\n'))).clamp(1, 10) as u16
                + 2
        }),
        Constraint::Length(1),
    ])
    .split(area);
    app.page_height = rows[2]
        .height
        .saturating_sub(if app.selected.is_some() { 1 } else { 2 })
        .max(1);
    let connection_title = Line::from(vec![
        Span::styled(
            format!(
                " {}{}",
                app.endpoint
                    .trim_start_matches("wss://")
                    .trim_end_matches("/"),
                app.connection
                    .strip_prefix("CONNECTED · Gateway ")
                    .map(|v| format!(" {v}"))
                    .unwrap_or_default()
            ),
            Style::default().fg(MUTED),
        ),
        Span::styled(" [ ", Style::default().fg(Color::Reset)),
        Span::styled(
            if app.connection.starts_with("CONNECTED") {
                "LIVE"
            } else {
                "OFFLINE"
            },
            Style::default().fg(if app.connection.starts_with("CONNECTED") {
                Color::Green
            } else {
                MUTED
            }),
        ),
        Span::styled(" ]", Style::default().fg(Color::Reset)),
    ])
    .right_aligned();
    frame.render_widget(
        Paragraph::new(format!("⌕ {}▏", app.search))
            .style(Style::default().fg(CYAN))
            .block(
                Block::bordered()
                    .title(" SEARCH / type to filter ")
                    .border_style(Style::default().fg(MUTED)),
            ),
        rows[1],
    );
    if let Some(selected) = app.selected {
        let body = if app.live.is_empty() {
            app.display_chat()
        } else {
            format!("{}\n\nassistant › {}", app.display_chat(), app.live)
        };
        let body = render::tables(&body);
        let mut user = false;
        let mut command = false;
        let command_color = command_color();
        let mut styled: Vec<Line> = body
            .lines()
            .map(|line| {
                let text = if let Some(text) = line.strip_prefix("user › ") {
                    user = true;
                    command = false;
                    format!("> {text}")
                } else if let Some(text) = line.strip_prefix("assistant › ") {
                    user = false;
                    command = false;
                    text.to_owned()
                } else if line.starts_with("⚙ ") {
                    user = false;
                    command = true;
                    line.to_owned()
                } else {
                    line.to_owned()
                };
                render::bold(
                    text,
                    Style::default().fg(
                        if line.starts_with("📎 ") && line.ends_with(" · saved") {
                            Color::Green
                        } else if line.starts_with("📎 ") && line.ends_with(" · ignored") {
                            MUTED
                        } else if command {
                            command_color
                        } else if user {
                            MUTED
                        } else {
                            Color::White
                        },
                    ),
                )
            })
            .collect();
        styled.push(Line::raw(""));
        let paragraph = Paragraph::new(styled).wrap(ratatui::widgets::Wrap { trim: false });
        let lines = paragraph.line_count(rows[2].width);
        app.max_scroll = lines
            .saturating_sub(app.page_height as usize)
            .min(u16::MAX as usize) as u16;
        app.scroll = if app.follow {
            app.max_scroll
        } else {
            app.scroll.min(app.max_scroll)
        };
        frame.render_widget(
            paragraph.scroll((app.scroll, 0)).block(
                Block::default()
                    .borders(ratatui::widgets::Borders::BOTTOM)
                    .title_bottom(format!("{} ", app.sessions[selected].name))
                    .title_bottom(connection_title.clone())
                    .border_style(Style::default().fg(Color::Rgb(145, 117, 42))),
            ),
            rows[2],
        );
    } else {
        let mut items: Vec<ListItem> = app
            .visible()
            .iter()
            .map(|&i| {
                let s = &app.sessions[i];
                ListItem::new(Line::from(vec![
                    Span::raw(format!(" {}  ", s.name)),
                    Span::styled(s.key.as_str(), Style::default().fg(MUTED)),
                ]))
            })
            .collect();
        items.push(ListItem::new(" ＋ New session"));
        let list = List::new(items)
            .block(
                Block::bordered()
                    .title(" SESSIONS ")
                    .title(connection_title.clone())
                    .border_style(Style::default().fg(CYAN)),
            )
            .highlight_symbol("▸ ")
            .highlight_style(
                Style::default()
                    .bg(Color::Rgb(29, 53, 65))
                    .fg(CYAN)
                    .add_modifier(Modifier::BOLD),
            );
        let mut state = ListState::default()
            .with_selected(app.selection.selected())
            .with_offset(app.selection.offset);
        frame.render_stateful_widget(list, rows[2], &mut state);
        app.selection.offset = state.offset();
    }
    frame.render_widget(
        Paragraph::new(vec![
            Line::styled(
                if app.selected.is_some() {
                    " F2 model · F3 thinking · F4 reasoning · F5 verbose · F8 stop · C-q quit"
                } else {
                    " ↑↓ select · PgUp/PgDn page · Home/End · Enter open · type search · C-q quit"
                },
                Style::default().fg(MUTED),
            ),
            Line::styled(
                if app.working {
                    format!(
                        " {} ━╸ Thinking / working",
                        ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"][app.tick % 10]
                    )
                } else {
                    format!(" {}", app.notice)
                },
                Style::default().fg(PINK),
            ),
        ]),
        rows[3],
    );
    let before = &app.input[..app.cursor.min(app.input.len())];
    let cursor_row = before.bytes().filter(|b| *b == b'\n').count();
    let cursor_col = before.rsplit('\n').next().unwrap_or("").chars().count();
    let input_height = rows[4].height.saturating_sub(2).max(1) as usize;
    let offset = cursor_row.saturating_sub(input_height - 1);
    let horizontal = cursor_col.saturating_sub(rows[4].width.saturating_sub(4) as usize);
    frame.render_widget(
        Paragraph::new(app.input.as_str())
            .scroll((offset as u16, horizontal as u16))
            .style(Style::default().fg(Color::Reset))
            .block(
                Block::bordered()
                    .padding(ratatui::widgets::Padding::new(1, 0, 0, 0))
                    .title(" INPUT / Enter send · Shift+Enter newline "),
            ),
        rows[4],
    );
    if app.incoming.is_empty()
        && app.modal.is_none()
        && app.selected.is_some()
        && rows[4].width > 3
        && rows[4].height > 2
    {
        frame.set_cursor_position((
            rows[4].x + 2 + (cursor_col - horizontal) as u16,
            rows[4].y + 1 + (cursor_row - offset) as u16,
        ));
    }
    let selected = app.selected.and_then(|i| app.sessions.get(i));
    let details = selected.map_or("Choose a session".into(), |s| {
        format!(
            "{} │ {} │ think {} │ reas {}",
            s.model,
            context_label(s, &app.models),
            s.thinking,
            s.reasoning
        )
    });
    let quota = app.quota(selected.map(|s| s.provider.as_str()));
    frame.render_widget(
        Paragraph::new(vec![Line::raw(format!(
            " {} │ {} │ {}",
            details,
            if app.verbose { "verb" } else { "noverb" },
            quota
        ))])
        .style(Style::default().bg(Color::Rgb(27, 38, 52)).fg(CYAN)),
        rows[5],
    );
    if let Some((kind, options, state)) = &mut app.modal {
        let width = area.width.saturating_sub(4).min(80);
        let height = area.height.saturating_sub(4).min(20);
        let popup = ratatui::layout::Rect::new(
            (area.width - width) / 2,
            (area.height - height) / 2,
            width,
            height,
        );
        frame.render_widget(ratatui::widgets::Clear, popup);
        let query = app.modal_filter.to_lowercase();
        let items: Vec<ListItem> = options
            .iter()
            .filter(|v| v.to_lowercase().contains(&query))
            .map(|v| ListItem::new(v.as_str()))
            .collect();
        let mut terminal_state = ListState::default()
            .with_selected(state.selected())
            .with_offset(state.offset);
        frame.render_stateful_widget(
            List::new(items)
                .block(Block::bordered().title(format!(
                    " {kind} · filter: {} · Enter apply · Esc cancel ",
                    app.modal_filter
                )))
                .highlight_symbol("▸ ")
                .highlight_style(
                    Style::default()
                        .bg(Color::Rgb(29, 53, 65))
                        .fg(CYAN)
                        .add_modifier(Modifier::BOLD),
                )
                .style(Style::default().bg(BG)),
            popup,
            &mut terminal_state,
        );
        state.offset = terminal_state.offset();
    }
    if let Some(file) = app.incoming.front() {
        let width = area.width.saturating_sub(4).min(90);
        let height = area.height.min(5);
        let popup = ratatui::layout::Rect::new(
            (area.width - width) / 2,
            (area.height - height) / 2,
            width,
            height,
        );
        frame.render_widget(ratatui::widgets::Clear, popup);
        frame.render_widget(
            Paragraph::new(file.name.as_str())
                .wrap(ratatui::widgets::Wrap { trim: false })
                .block(
                    Block::bordered()
                        .title(" Incoming file ")
                        .title_bottom(Line::from(" Enter - save · Esc - ignore ").centered())
                        .padding(ratatui::widgets::Padding::new(1, 1, 1, 0))
                        .border_style(Style::default().fg(CYAN)),
                )
                .style(Style::default().bg(BG).fg(Color::Reset)),
            popup,
        );
    }
}
fn run(
    terminal: &mut DefaultTerminal,
    app: &mut App,
    rx: mpsc::Receiver<gateway::Update>,
) -> io::Result<()> {
    let mut dirty = true;
    let mut modal_was_open = false;
    let mut escape_prefix = false;
    loop {
        dirty |= app.poll_background();
        for update in rx.try_iter() {
            app.update(update);
            dirty = true;
        }
        if app.working {
            app.tick = app.tick.wrapping_add(1);
            dirty = true;
        }
        if dirty {
            if modal_was_open != app.modal.is_some() {
                terminal.clear()?;
                modal_was_open = app.modal.is_some();
            }
            terminal.draw(|f| draw(f, app))?;
            dirty = false;
        }
        if !event::poll(Duration::from_millis(100))? {
            continue;
        }
        dirty = true;
        let Event::Key(key) = event::read()? else {
            continue;
        };
        if key.kind == KeyEventKind::Release {
            continue;
        }
        if key.modifiers.contains(KeyModifiers::CONTROL) && key.code == KeyCode::Char('q') {
            return Ok(());
        }
        if !app.incoming.is_empty() {
            if matches!(key.code, KeyCode::Enter | KeyCode::Esc) {
                let file = app.incoming.pop_front().unwrap();
                if key.code == KeyCode::Esc {
                    app.chat
                        .push_str(&format!("\n\n📎 {} · ignored", file.name));
                } else {
                    app.chat.push_str(&format!("\n\n📎 {} · saving", file.name));
                    let (tx, rx) = mpsc::channel();
                    app.downloads.push(rx);
                    let endpoint = app.endpoint.clone();
                    let insecure = app.tls_insecure;
                    let pin = app.tls_pin.clone();
                    std::thread::spawn(move || {
                        let status =
                            match incoming::save(&file, &endpoint, insecure, pin.as_deref()) {
                                Ok(path) => format!("📎 {path} · saved"),
                                Err(error) => format!("📎 {} · failed: {error}", file.name),
                            };
                        let _ = tx.send(status);
                    });
                }
                terminal.clear()?;
            }
            continue;
        }
        let escaped = std::mem::take(&mut escape_prefix);
        if app.modal.is_none() && app.selected.is_some() {
            if key.code == KeyCode::Esc {
                escape_prefix = true;
                continue;
            }
            let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
            let word = (key.code == KeyCode::Backspace
                && (escaped
                    || key.modifiers.intersects(
                        KeyModifiers::SHIFT | KeyModifiers::ALT | KeyModifiers::CONTROL,
                    )))
                || (ctrl && key.code == KeyCode::Char('w'));
            if word || (ctrl && key.code == KeyCode::Char('u')) {
                app.completion = None;
                erase_input(&mut app.input, &mut app.cursor, word);
                continue;
            }
        }
        if app.modal.is_none()
            && app.selected.is_some()
            && matches!(key.code, KeyCode::Tab | KeyCode::BackTab)
        {
            app.complete(key.code == KeyCode::BackTab);
            continue;
        }
        app.completion = None;
        if let Some((kind, options, state)) = &mut app.modal {
            let query = app.modal_filter.to_lowercase();
            let visible: Vec<usize> = options
                .iter()
                .enumerate()
                .filter(|(_, v)| v.to_lowercase().contains(&query))
                .map(|(i, _)| i)
                .collect();
            let count = visible.len();
            let selected = state.selected().unwrap_or(0);
            match key.code {
                KeyCode::Esc => app.modal = None,
                KeyCode::Up => state.select(Some(selected.saturating_sub(1))),
                KeyCode::Down => state.select(Some((selected + 1).min(count.saturating_sub(1)))),
                KeyCode::Home => state.select(Some(0)),
                KeyCode::End => state.select(Some(count.saturating_sub(1))),
                KeyCode::Enter if count > 0 => {
                    let kind = kind.clone();
                    let choice = options[visible[selected.min(count - 1)]].clone();
                    let command = if kind == "model" { "/model" } else { "/think" };
                    app.send_chat(format!("{command} {choice}"));
                    app.modal = None;
                }
                KeyCode::Backspace => {
                    app.modal_filter.pop();
                    state.select(Some(0));
                }
                KeyCode::Char(c)
                    if !key
                        .modifiers
                        .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT) =>
                {
                    app.modal_filter.push(c);
                    state.select(Some(0));
                }
                _ => (),
            }
            continue;
        }
        if key.modifiers.contains(KeyModifiers::CONTROL) {
            match key.code {
                KeyCode::Up => {
                    app.follow = false;
                    app.scroll = app.scroll.saturating_sub(1);
                }
                KeyCode::Down => {
                    app.scroll = app.scroll.saturating_add(1).min(app.max_scroll);
                    app.follow = app.scroll == app.max_scroll;
                }
                KeyCode::Left => app.word_move(false),
                KeyCode::Right => app.word_move(true),
                KeyCode::Char('j') => {
                    if app.selected.is_some() {
                        app.input.insert(app.cursor, '\n');
                        app.cursor += 1;
                    }
                }
                KeyCode::Char('q') => return Ok(()),
                KeyCode::Char('c') => {
                    if app.input.is_empty()
                        && let Some(i) = app.selected
                    {
                        app.request(
                            "chat.abort",
                            serde_json::json!({"sessionKey":app.sessions[i].key}),
                        );
                    }
                    app.input.clear();
                    app.cursor = 0;
                }
                _ => (),
            }
            continue;
        }
        match key.code {
            KeyCode::F(4) if app.selected.is_some() && app.reasoning_pending.is_none() => {
                app.cycle_reasoning();
            }
            KeyCode::F(n @ (2 | 3)) if app.selected.is_some() => {
                let kind = if n == 2 { "model" } else { "thinkingLevel" };
                app.modal_filter.clear();
                app.open_modal(kind);
                app.request(
                    "models.list",
                    serde_json::json!({"sessionKey":app.sessions[app.selected.unwrap()].key}),
                );
            }
            KeyCode::F(5) => {
                app.verbose = !app.verbose;
            }
            KeyCode::F(8) => {
                if let Some(i) = app.selected {
                    app.request(
                        "chat.abort",
                        serde_json::json!({"sessionKey":app.sessions[i].key}),
                    );
                }
            }
            KeyCode::Esc => {
                if app.selected.is_none() {
                    app.search.clear();
                    app.selection.select(Some(0));
                }
            }
            KeyCode::Char('b') | KeyCode::Left if key.modifiers.contains(KeyModifiers::ALT) => {
                app.word_move(false)
            }
            KeyCode::Char('f') | KeyCode::Right if key.modifiers.contains(KeyModifiers::ALT) => {
                app.word_move(true)
            }
            _ if app.selected.is_some() => match key.code {
                KeyCode::PageUp => {
                    app.follow = false;
                    app.scroll = app.scroll.saturating_sub(app.page_height);
                }
                KeyCode::PageDown => {
                    app.scroll = app
                        .scroll
                        .saturating_add(app.page_height)
                        .min(app.max_scroll);
                    app.follow = app.scroll == app.max_scroll;
                }
                KeyCode::Home => {
                    app.cursor = app.input[..app.cursor].rfind('\n').map_or(0, |i| i + 1)
                }
                KeyCode::End => {
                    app.cursor = app.input[app.cursor..]
                        .find('\n')
                        .map_or(app.input.len(), |i| app.cursor + i)
                }
                KeyCode::Left => {
                    if let Some((i, _)) = app.input[..app.cursor].char_indices().next_back() {
                        app.cursor = i;
                    }
                }
                KeyCode::Right => {
                    if let Some(c) = app.input[app.cursor..].chars().next() {
                        app.cursor += c.len_utf8();
                    }
                }
                KeyCode::Up => app.move_cursor_vertical(-1),
                KeyCode::Down => app.move_cursor_vertical(1),
                KeyCode::Backspace => {
                    if let Some((i, _)) = app.input[..app.cursor].char_indices().next_back() {
                        app.input.drain(i..app.cursor);
                        app.cursor = i;
                    }
                }
                KeyCode::Delete => {
                    if let Some(c) = app.input[app.cursor..].chars().next() {
                        app.input.drain(app.cursor..app.cursor + c.len_utf8());
                    }
                }
                KeyCode::Char(c) => {
                    app.input.insert(app.cursor, c);
                    app.cursor += c.len_utf8();
                }
                KeyCode::Enter
                    if key.modifiers.contains(KeyModifiers::SHIFT)
                        || key.modifiers.contains(KeyModifiers::ALT) =>
                {
                    app.input.insert(app.cursor, '\n');
                    app.cursor += 1;
                }
                KeyCode::Enter if !app.input.trim().is_empty() => {
                    let message = std::mem::take(&mut app.input);
                    app.cursor = 0;
                    app.send_chat(message);
                }
                _ => (),
            },
            KeyCode::PageUp => app.move_selection(-(app.page_height as isize)),
            KeyCode::PageDown => app.move_selection(app.page_height as isize),
            KeyCode::Home => app.selection.select(Some(0)),
            KeyCode::End => app.selection.select(Some(app.visible().len())),
            KeyCode::Up => app.move_selection(-1),
            KeyCode::Down => app.move_selection(1),
            KeyCode::Enter => app.pick(),
            KeyCode::Backspace => {
                app.search.pop();
                app.selection.select(Some(0));
            }
            KeyCode::Char(c) if !key.modifiers.contains(KeyModifiers::ALT) => {
                app.search.push(c);
                app.selection.select(Some(0));
            }
            _ => (),
        }
    }
}
fn main() -> io::Result<()> {
    use clap::Parser;
    let cli = Cli::parse();
    let address = cli.endpoint;
    let endpoint = if address.contains("://") {
        address
    } else {
        format!("wss://{address}")
    };
    let pin = cli.tls_sha256;
    let (commands, command_rx) = mpsc::channel();
    let mut app = App::new(endpoint.clone(), commands);
    app.journal = cli
        .log
        .as_ref()
        .map(|path| journal::Journal::open(path, &endpoint, cli.session.as_deref()))
        .transpose()?;
    app.verbose = cli.verbose;
    app.startup_session = cli.session;
    app.tls_insecure = cli.tls_insecure;
    app.tls_pin = pin.clone();
    let (tx, rx) = mpsc::channel();
    gateway::start(endpoint, pin, cli.tls_insecure, tx, command_rx);
    let mut terminal = ratatui::init();
    let _ = crossterm::execute!(
        io::stdout(),
        event::PushKeyboardEnhancementFlags(
            event::KeyboardEnhancementFlags::DISAMBIGUATE_ESCAPE_CODES
                | event::KeyboardEnhancementFlags::REPORT_ALL_KEYS_AS_ESCAPE_CODES
        )
    );
    let result = run(&mut terminal, &mut app, rx);
    let _ = crossterm::execute!(io::stdout(), event::PopKeyboardEnhancementFlags);
    ratatui::restore();
    result
}

fn command_color() -> Color {
    let colorterm = std::env::var("COLORTERM")
        .unwrap_or_default()
        .to_ascii_lowercase();
    let term = std::env::var("TERM")
        .unwrap_or_default()
        .to_ascii_lowercase();
    if matches!(colorterm.as_str(), "truecolor" | "24bit") || term.ends_with("-direct") {
        Color::Rgb(120, 148, 176)
    } else {
        Color::Blue
    }
}

#[cfg(test)]
mod editing_tests {
    use super::*;
    #[test]
    fn terminal_deletion() {
        let mut s = "одне два  suffix".to_owned();
        let mut c = "одне два  ".len();
        erase_input(&mut s, &mut c, true);
        assert_eq!(s, "одне suffix");
        assert_eq!(c, "одне ".len());
        s = "first\nдругий рядок suffix".into();
        c = "first\nдругий рядок".len();
        erase_input(&mut s, &mut c, false);
        assert_eq!(s, "first\n suffix");
        assert_eq!(c, 6);
        c = 0;
        erase_input(&mut s, &mut c, true);
        assert_eq!(c, 0);
    }
}

#[cfg(test)]
mod session_arg_tests {
    use super::*;
    #[test]
    fn exact_resolution_and_duplicates() {
        let rows = vec![
            serde_json::json!({"key":"k1","sessionId":"id1","label":"x2"}),
            serde_json::json!({"key":"k2","sessionId":"id2","label":"x2"}),
        ];
        assert!(resolve_startup_session(&rows, "x2").is_err());
        assert_eq!(resolve_startup_session(&rows, "id2").unwrap(), "k2");
        assert_eq!(resolve_startup_session(&rows[..1], "x2").unwrap(), "k1");
        assert!(resolve_startup_session(&rows, "x").is_err());
    }
    #[test]
    fn session_alias() {
        use clap::Parser;
        assert_eq!(
            Cli::try_parse_from(["veyterm", "host:123", "-s", "x2"])
                .unwrap()
                .session
                .as_deref(),
            Some("x2")
        );
        assert!(Cli::try_parse_from(["veyterm", "--demo"]).is_err());
    }
}

#[cfg(test)]
mod tool_call_tests {
    use super::*;

    #[test]
    fn displays_nested_mcp_arguments_and_shell_options() {
        let data = serde_json::json!({"name":"tb_primary.read", "args":{"path":"/notes", "options":{"limit":3}}});
        let label = tool_call_label(&data);
        assert!(label.starts_with("tb_primary.read\n"));
        let parsed: Value = serde_json::from_str(label.split_once('\n').unwrap().1).unwrap();
        assert_eq!(parsed, data["args"]);
        let shell = serde_json::json!({"name":"exec", "args":{"command":"pwd", "workdir":"/tmp"}});
        assert!(tool_call_label(&shell).contains("workdir"));
        assert_eq!(tool_call_label(&serde_json::json!({"name":"read"})), "read");
    }
}

#[cfg(test)]
mod context_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn context_updates_with_session_model_and_preserves_unknown() {
        let (tx, _rx) = mpsc::channel();
        let mut app = App::new("test".into(), tx);
        app.update(gateway::Update::Sessions(json!({"sessions":[{
            "key":"test", "model":"a", "totalTokens":42300,
            "totalTokensFresh":true, "contextTokens":200000
        }]})));
        assert_eq!(context_label(&app.sessions[0], &[]), "42.3k/200k");
        app.update(gateway::Update::Sessions(json!({"sessions":[{
            "key":"test", "model":"b", "totalTokens":42300,
            "totalTokensFresh":false, "contextTokens":1000000
        }]})));
        assert_eq!(context_label(&app.sessions[0], &[]), "?/1000k");
        app.update(gateway::Update::Sessions(
            json!({"sessions":[{"key":"test"}]}),
        ));
        assert_eq!(context_label(&app.sessions[0], &[]), "?/?");
    }

    #[test]
    fn catalog_fallback_matches_provider_and_prefers_session_limit() {
        let (tx, _rx) = mpsc::channel();
        let mut app = App::new("test".into(), tx);
        app.update(gateway::Update::Sessions(json!({"sessions":[{
            "key":"test", "model":"p/m", "totalTokens":0
        }]})));
        let models = vec![
            json!({"provider":"other", "id":"m", "contextWindow":1000}),
            json!({"provider":"p", "id":"m", "contextWindow":128000}),
        ];
        assert_eq!(context_label(&app.sessions[0], &models), "0k/128k");
        app.sessions[0].context_limit = Some(64000);
        assert_eq!(context_label(&app.sessions[0], &models), "0k/64k");
    }
}

#[cfg(test)]
mod history_refresh_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn late_command_history_does_not_hide_next_user_message() {
        let (tx, _rx) = mpsc::channel();
        let mut app = App::new(String::new(), tx);
        app.connection = "CONNECTED".into();
        app.update(gateway::Update::Sessions(
            json!({"sessions":[{"key":"test"}]}),
        ));
        app.selected = Some(0);
        app.send_chat("/model sol".into());
        app.update(gateway::Update::Event(json!({
            "event":"chat", "payload":{"sessionKey":"test", "state":"final",
            "message":{"content":"Model switched"}}
        })));
        // A command schedules delayed history refreshes. The next user turn
        // can be sent before one of those older snapshots arrives.
        app.send_chat("Наступне повідомлення".into());
        let visible = app.chat.clone();
        let history = json!({"messages":[
            {"role":"user","content":"/model sol"},
            {"role":"assistant","content":"Model switched"}
        ]});
        app.update(gateway::Update::Reply("chat.history".into(), history));
        assert_eq!(app.chat, visible);
        app.update(gateway::Update::Event(json!({
            "event":"chat", "payload":{"sessionKey":"test", "state":"delta",
            "message":{"content":"Відповідаю"}}
        })));
        assert!(app.chat.contains("user › Наступне повідомлення"));
        app.update(gateway::Update::Event(json!({
            "event":"chat", "payload":{"sessionKey":"test", "state":"final",
            "message":{"content":"Готово"}}
        })));
        let history = json!({"messages":[
            {"role":"user","content":"/model sol"},
            {"role":"assistant","content":"Model switched"},
            {"role":"user","content":"Наступне повідомлення"},
            {"role":"assistant","content":"Готово"}
        ]});
        app.update(gateway::Update::Reply("chat.history".into(), history));
        assert_eq!(app.chat.matches("user › Наступне повідомлення").count(), 1);
        assert!(app.chat.ends_with("assistant › Готово"));
    }
}

#[cfg(test)]
mod overlapping_run_tests {
    use super::*;
    use serde_json::json;

    fn connected() -> (App, mpsc::Receiver<gateway::Request>) {
        let (tx, rx) = mpsc::channel();
        let mut app = App::new(String::new(), tx);
        app.connection = "CONNECTED".into();
        app.update(gateway::Update::Sessions(
            json!({"sessions":[{"key":"test"}]}),
        ));
        app.selected = Some(0);
        (app, rx)
    }
    fn send(app: &mut App, rx: &mpsc::Receiver<gateway::Request>, message: &str) -> String {
        app.send_chat(message.into());
        let request = rx.try_recv().unwrap();
        let (method, params) = (request.method, request.params);
        assert_eq!(method, "chat.send");
        assert_eq!(params["queueMode"], "steer");
        params["idempotencyKey"].as_str().unwrap().to_owned()
    }
    fn event(app: &mut App, run: &str, state: &str, text: &str) {
        app.update(gateway::Update::Event(json!({"event":"chat","payload":{
            "sessionKey":"test", "runId":run,"state":state,"message":{"content":text}
        }})));
    }
    #[test]
    fn old_terminal_cannot_hide_pending_followup_or_replace_its_live_text() {
        let (mut app, rx) = connected();
        let first = send(&mut app, &rx, "first");
        let second = send(&mut app, &rx, "second");
        assert_ne!(first, second);
        event(&mut app, &second, "delta", "new live response");
        event(&mut app, &first, "aborted", "");
        assert!(app.working);
        assert_eq!(app.live, "new live response");
        let chat = app.chat.clone();
        app.update(gateway::Update::Reply(
            "chat.history".into(),
            json!({"messages":[]}),
        ));
        assert_eq!(app.chat, chat);
        event(&mut app, &second, "final", "new response");
        assert!(!app.working);
        assert!(app.live.is_empty());
        assert!(app.chat.ends_with("assistant › new response"));
    }
    #[test]
    fn steering_receipt_does_not_finish_original_run() {
        let (mut app, rx) = connected();
        let original = send(&mut app, &rx, "first");
        event(&mut app, &original, "delta", "still working");
        let steered = send(&mut app, &rx, "addition");
        assert_eq!(app.live, "still working");
        event(&mut app, &steered, "final", "");
        assert!(app.working);
        assert_eq!(app.live, "still working");
        app.update(gateway::Update::Event(json!({"event":"agent","payload":{
            "sessionKey":"test","runId":steered,"stream":"lifecycle","data":{"phase":"end"}
        }})));
        assert!(app.working);
        event(&mut app, &original, "final", "all done");
        assert!(!app.working);
    }
}

#[cfg(test)]
mod reconnect_tests {
    use super::*;
    use serde_json::json;
    fn app() -> (App, mpsc::Receiver<gateway::Request>) {
        let (tx, rx) = mpsc::channel();
        let mut app = App::new(String::new(), tx);
        app.connection = "CONNECTED".into();
        app.update(gateway::Update::Sessions(
            json!({"sessions":[{"key":"one"},{"key":"two"}]}),
        ));
        app.selected = Some(0);
        (app, rx)
    }
    fn history(app: &App, serial: u64) -> gateway::Request {
        gateway::Request {
            method: "chat.history".into(),
            params: json!({"sessionKey":"one"}),
            epoch: app.view_epoch,
            serial,
        }
    }
    fn snapshot(text: &str) -> Value {
        json!({"messages":[{"role":"user","content":text}]})
    }
    #[test]
    fn heartbeat_notice_and_stale_live_clear_on_recovery() {
        let (mut a, rx) = app();
        a.live = "old partial answer".into();
        a.live_run = Some("old".into());
        a.update(gateway::Update::Error("Gateway heartbeat timed out".into()));
        a.update(gateway::Update::Status("CONNECTING".into()));
        a.update(gateway::Update::Status("CONNECTED · Gateway test".into()));
        assert!(a.notice.is_empty());
        assert!(a.live.is_empty());
        assert!(a.live_run.is_none());
        assert!(
            rx.try_iter()
                .any(|r| r.method == "chat.history" && r.epoch == a.view_epoch)
        );
    }
    #[test]
    fn history_cannot_cross_disconnect_send_or_session_boundaries() {
        let (mut a, rx) = app();
        let old = history(&a, 1);
        a.update(gateway::Update::Error("timeout".into()));
        a.update(gateway::Update::Status("CONNECTED".into()));
        a.chat = "current".into();
        a.update(gateway::Update::Response(
            old,
            snapshot("old connection"),
            true,
        ));
        assert_eq!(a.chat, "current");
        let before_send = history(&a, 2);
        a.send_chat("newest".into());
        let sent = rx.try_iter().find(|r| r.method == "chat.send").unwrap();
        let id = sent.params["idempotencyKey"].as_str().unwrap();
        a.update(gateway::Update::Event(json!({"event":"chat","payload":{"sessionKey":"one","runId":id,"state":"final","message":{"content":"latest reply"}}})));
        let current = a.chat.clone();
        a.update(gateway::Update::Response(
            before_send,
            snapshot("before newest message"),
            true,
        ));
        assert_eq!(a.chat, current);
        let wrong_session = history(&a, 3);
        a.selected = Some(1);
        a.update(gateway::Update::Response(
            wrong_session,
            snapshot("wrong session"),
            true,
        ));
        assert_eq!(a.chat, current);
    }
    #[test]
    fn older_history_reply_cannot_replace_newer_snapshot() {
        let (mut a, _) = app();
        let older = history(&a, 1);
        let newer = history(&a, 2);
        a.update(gateway::Update::Response(newer, snapshot("new"), true));
        a.update(gateway::Update::Response(older, snapshot("old"), true));
        assert_eq!(a.chat, "user › new");
    }
    #[test]
    fn unrelated_rpc_error_does_not_retire_running_chat() {
        let (mut a, rx) = app();
        a.send_chat("latest".into());
        let send = rx.try_recv().unwrap();
        let mut query = history(&a, 2);
        query.method = "models.list".into();
        a.update(gateway::Update::Response(
            query,
            json!({"message":"unavailable"}),
            false,
        ));
        assert!(a.working);
        assert!(
            a.active_runs
                .contains(send.params["idempotencyKey"].as_str().unwrap())
        );
    }
    #[test]
    fn failed_send_remains_visible_after_connection_recovers() {
        let (mut a, rx) = app();
        a.send_chat("uncertain message".into());
        let request = rx.try_recv().unwrap();
        a.update(gateway::Update::Error("heartbeat timeout".into()));
        a.update(gateway::Update::RequestFailed(request));
        a.update(gateway::Update::Status("CONNECTED".into()));
        assert!(a.notice.contains("unconfirmed"));
        assert!(!a.working);
        assert!(a.chat.contains("uncertain message"));
        assert!(!rx.try_iter().any(|r| r.method == "chat.send"));
    }
    #[test]
    fn late_event_or_ack_cannot_resurrect_finished_run() {
        let (mut a, rx) = app();
        a.send_chat("one".into());
        let request = rx.try_recv().unwrap();
        let id = request.params["idempotencyKey"]
            .as_str()
            .unwrap()
            .to_owned();
        let final_event = json!({"event":"chat","payload":{"sessionKey":"one","runId":id,"state":"final","message":{"content":"done"}}});
        a.update(gateway::Update::Event(final_event.clone()));
        let chat = a.chat.clone();
        a.update(gateway::Update::Response(
            request,
            json!({"runId":id,"status":"started"}),
            true,
        ));
        a.update(gateway::Update::Event(json!({"event":"chat","payload":{"sessionKey":"one","runId":id,"state":"delta","message":{"content":"old delta"}}})));
        a.update(gateway::Update::Event(final_event));
        assert!(!a.working);
        assert!(a.live.is_empty());
        assert_eq!(a.chat, chat);
    }
}

#[cfg(test)]
mod local_log_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn save_is_local_offline_and_includes_live_text() {
        let (tx, rx) = mpsc::channel();
        let mut app = App::new("wss://host".into(), tx);
        let path =
            std::env::temp_dir().join(format!("veyterm-snapshot-{}.txt", std::process::id()));
        app.chat = "user › hello".into();
        app.snapshot
            .borrow_mut()
            .push(app.message_record("user", "hello"));
        app.live = "reply in progress".into();
        app.send_chat(format!("/save {}", path.display()));
        let records: Vec<Value> = std::fs::read_to_string(&path)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(records[0]["type"], "session");
        assert_eq!(records[0]["data"]["server"], "host:443");
        assert_eq!(records[1]["data"]["text"], "hello");
        assert_eq!(records[2]["data"]["text"], "reply in progress");
        assert_eq!(
            app.notice,
            format!("History snapshot saved to {}", path.display())
        );
        assert!(rx.try_recv().is_err());
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn session_header_is_below_chat_and_first_row_is_available() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("wss://host".into(), tx);
        app.update(gateway::Update::Sessions(
            json!({"sessions":[{"key":"test","displayName":"test session"}]}),
        ));
        app.selected = Some(0);
        app.chat = "user › First message".into();
        let backend = ratatui::backend::TestBackend::new(100, 24);
        let mut terminal = ratatui::Terminal::new(backend).unwrap();
        terminal.draw(|frame| draw(frame, &mut app)).unwrap();
        let buffer = terminal.backend().buffer();
        let row = |y| {
            (0..100)
                .map(|x| buffer[(x, y)].symbol())
                .collect::<String>()
        };
        assert!(row(0).contains("First message"), "{}", row(0));
        assert!(row(17).contains("host"), "{}", row(17));
    }
}

#[cfg(test)]
mod conversation_log_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn logs_conversation_once_without_api_or_stream_noise() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("wss://host:18789".into(), tx);
        app.update(gateway::Update::Sessions(
            json!({"sessions":[{"key":"test"}]}),
        ));
        app.selected = Some(0);
        let path = std::env::temp_dir().join(format!(
            "veyterm-conversation-{}.ndjson",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&path);
        app.journal = Some(journal::Journal::open(&path, &app.endpoint, Some("test")).unwrap());
        app.update(gateway::Update::Status("CONNECTED".into()));
        app.request("models.list", json!({}));
        app.update(gateway::Update::Usage(json!({"providers":[]})));
        app.update(gateway::Update::Reply(
            "models.list".into(),
            json!({"models":[]}),
        ));
        let history = json!({"messages":[
            {"role":"user","content":"hello","timestamp":1},
            {"role":"assistant","content":"hi","timestamp":2}
        ]});
        app.update(gateway::Update::Reply(
            "chat.history".into(),
            history.clone(),
        ));
        app.update(gateway::Update::Reply(
            "chat.history".into(),
            history.clone(),
        ));
        app.request("chat.send", json!({"message":"/model sol"}));
        app.update(gateway::Update::Event(json!({"event":"agent","payload":{
            "sessionKey":"test","stream":"tool","data":{"phase":"start","name":"exec","args":{"command":"pwd"}}
        }})));
        app.update(gateway::Update::Event(json!({"event":"chat","payload":{
            "sessionKey":"test","runId":"new-run","state":"final",
            "message":{"content":"new reply"}
        }})));
        app.update(gateway::Update::Reply(
            "chat.history".into(),
            history.clone(),
        ));
        app.update(gateway::Update::Reply(
            "chat.history".into(),
            history.clone(),
        ));
        assert_eq!(app.snapshot.borrow().len(), 3);
        app.update(gateway::Update::Error("connection lost".into()));
        app.update(gateway::Update::Error("retry failed".into()));
        app.update(gateway::Update::Status("CONNECTED".into()));
        let records: Vec<Value> = std::fs::read_to_string(&path)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        let kinds: Vec<_> = records
            .iter()
            .map(|r| r["type"].as_str().unwrap())
            .collect();
        assert_eq!(
            kinds,
            [
                "session",
                "command",
                "tool_call",
                "message",
                "connection",
                "connection"
            ]
        );
        assert_eq!(records[1]["data"]["text"], "/model sol");
        assert_eq!(records[2]["data"]["name"], "exec");
        assert_eq!(records[2]["data"]["args"]["command"], "pwd");
        assert_eq!(records[3]["data"]["text"], "new reply");
        assert_eq!(records[4]["data"]["status"], "disconnected");
        assert_eq!(records[5]["data"]["status"], "restored");
        assert!(
            !records
                .iter()
                .any(|r| matches!(r["data"]["text"].as_str(), Some("hello" | "hi")))
        );
        std::fs::remove_file(path).unwrap();
    }
}
