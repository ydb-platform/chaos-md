use super::*;
use crate::{
    catalog::Scope,
    input::{values, TIMES},
    plan::Overrides,
};
pub fn field(text: &str, edit: Option<&FieldEdit>, width: usize) -> Vec<Span<'static>> {
    if let Some(e) = edit {
        let mut result = Vec::new();
        let pad = width.saturating_sub(e.text.len() + 1);
        let start = (e.cursor + 1).saturating_sub(width);
        result.push(Span::styled(" ".repeat(pad), fg(BG).bg(WARN)));
        for (i, ch) in e
            .text
            .chars()
            .chain([' '])
            .enumerate()
            .skip(start)
            .take(width)
        {
            let color = if i == e.cursor || e.pristine && i < e.text.len() {
                fg(WARN).bg(BG)
            } else {
                fg(BG).bg(WARN)
            };
            result.push(Span::styled(ch.to_string(), color))
        }
        result
    } else {
        vec![Span::styled(format!("{text:>width$}"), fg(TEXT).bg(BAR))]
    }
}
fn check(on: bool) -> Span<'static> {
    if on {
        Span::styled("[*]", bold(OK))
    } else {
        Span::styled("[ ]", fg(DIM))
    }
}
fn pointer(active: bool) -> Span<'static> {
    if !active {
        return Span::raw(" ");
    }
    let phase = Local::now().timestamp_millis().rem_euclid(2400) as f64 / 2400.0;
    let light = (1.0 + (std::f64::consts::TAU * phase).cos()) / 2.0;
    let color = Color::Rgb(255, 181 + (48.0 * light) as u8, 68 + (88.0 * light) as u8);
    Span::styled("❯", bold(color))
}
pub fn draw(f: &mut Frame, a: &App, r: Rect, has_steps: bool) {
    let v = a.view();
    let focused = matches!(a.focus, Focus::Tests | Focus::Params | Focus::Start);
    let width = r.width as usize - 12;
    let mut cap = fit(&v.plan.name, width);
    if cap != v.plan.name {
        let suffix = v.plan.name.split_whitespace().last().unwrap_or_default();
        let n = suffix.chars().count();
        if n < width / 2 {
            cap = format!("{} {}", fit(&v.plan.name, width - n - 1), suffix)
        }
    }
    let inner = panel(
        f,
        r,
        &format!("{}  {}/{}", cap, v.count(), v.plan.tests.len()),
        focused,
    );
    let h = inner.height - 11;
    let rows = v.rows();
    let selected = a.focus == Focus::Tests;
    let current = a
        .running_step()
        .and_then(|(s, _)| (s.kind == Kind::Run).then_some(s.test_idx));
    let cursor = if selected {
        v.cursor
    } else {
        current
            .and_then(|i| rows.iter().position(|row| *row == Row::Test(i)))
            .unwrap_or(v.cursor)
    };
    let max_offset = rows.len().saturating_sub(h as usize);
    let offset = cursor.saturating_sub(h as usize / 2).min(max_offset);
    let w = inner.width as usize;
    for (y, row) in rows.iter().enumerate().skip(offset).take(h as usize) {
        let active = selected && v.cursor == y;
        let mut parts = vec![pointer(active)];
        match row {
            Row::Group(g) => {
                let title = v
                    .plan
                    .tests
                    .iter()
                    .find(|t| t.entry.group == *g)
                    .unwrap()
                    .entry
                    .group_title();
                parts.push(Span::styled(
                    format!("{} {title}", if v.folded.contains(g) { "▶" } else { "▼" }),
                    bold(ACCENT),
                ))
            }
            Row::Test(i) => {
                let t = &v.plan.tests[*i];
                if current == Some(*i) {
                    parts[0] = Span::styled("▶", bold(OK))
                }
                parts.push(if t.enabled {
                    check(v.selected[*i])
                } else {
                    Span::styled("[-]", fg(DIM))
                });
                let over = t.settings != Overrides::default() || !t.params.is_empty();
                parts.push(Span::raw(" "));
                parts.push(Span::styled(
                    format!(
                        "{:<width$}",
                        fit(&t.label(), w - 5 - usize::from(over)),
                        width = w - 5 - usize::from(over)
                    ),
                    fg(if t.enabled { TEXT } else { DIM }),
                ));
                if over {
                    parts.push(Span::styled("+", bold(WARN)))
                }
            }
        }
        let l = Line::from(parts);
        line(
            f,
            inner,
            (y - offset) as u16,
            if active {
                l.style(bold(TEXT).bg(FOCUS))
            } else {
                l
            },
        )
    }
    let id = match (selected, a.running_step()) {
        (false, Some((s, _))) => s.scenario.as_str(),
        _ => a.current().map_or("", |t| t.entry.id.as_str()),
    };
    scrollbar(
        f,
        Rect::new(r.x, inner.y, r.width, h),
        offset,
        max_offset,
        if selected { ACCENT } else { DIM },
    );
    line(f, inner, h, Line::styled(fit(id, w), fg(DIM)));
    line(
        f,
        inner,
        h + 1,
        Line::styled(
            format!("─ Параметры прогона {}", "─".repeat(w.saturating_sub(20))),
            bold(ACCENT),
        ),
    );
    let p = if a.focus == Focus::Params {
        a.param
    } else {
        usize::MAX
    };
    let s = &v.plan.defaults;
    let controls = inner.inner(Margin::new(1, 0));
    let cw = controls.width as usize;
    let alt = s.scope.contains(&Scope::DcAlt);
    let col_width = controls.width / if alt { 3 } else { 2 };
    for (i, sc) in [Scope::Node, Scope::Dc].into_iter().enumerate() {
        let active = p == i;
        let x = i as u16 * col_width;
        let row = Line::from(vec![
            pointer(active),
            check(s.scope.contains(&sc)),
            Span::raw(format!(" {} ", scope_name(sc))),
        ]);
        line(
            f,
            Rect::new(
                controls.x + x,
                controls.y,
                controls.width - x,
                controls.height,
            ),
            h + 2,
            if active {
                row.style(bold(TEXT).bg(FOCUS))
            } else {
                row
            },
        );
    }
    if alt {
        let x = 2 * col_width;
        line(
            f,
            Rect::new(
                controls.x + x,
                controls.y,
                controls.width - x,
                controls.height,
            ),
            h + 2,
            Line::styled(" +ЦОД 2", fg(WARN)),
        )
    }
    for (j, val) in values(s).iter().enumerate() {
        let active = p == 2 + j;
        let mut text = vec![
            pointer(active),
            Span::raw(format!(" {:<width$}", TIMES[j], width = cw - 12)),
        ];
        text.extend(field(
            &val.to_string(),
            if active { a.edit.as_ref() } else { None },
            8,
        ));
        text.push(Span::raw(" с"));
        line(
            f,
            controls,
            h + 3 + j as u16,
            Line::from(text).style(if active { fg(TEXT).bg(FOCUS) } else { fg(TEXT) }),
        )
    }
    line(
        f,
        controls,
        h + 7,
        Line::from(vec![
            pointer(p == 6),
            check(a.dry_run),
            Span::styled(
                if a.force_dry {
                    " Пробный прогон (фикс)"
                } else {
                    " Пробный прогон"
                },
                if p == 6 {
                    bold(TEXT).bg(FOCUS)
                } else {
                    fg(TEXT)
                },
            ),
        ]),
    );
    let c = if a.is_running() {
        ERR
    } else if has_steps {
        OK
    } else {
        DIM
    };
    let label = if a.stop_teardown_running {
        "Восстановление"
    } else if a.is_running() {
        "■ Остановить [S]"
    } else if a.dry_run {
        "▶ Пробный прогон [S]"
    } else {
        "▶ Запустить [S]"
    };
    let title = if a.focus == Focus::Start {
        format!("› {label} ‹")
    } else {
        label.into()
    };
    let button = w - 3;
    let shadow = if a.is_running() {
        Color::Rgb(98, 49, 67)
    } else if has_steps {
        Color::Rgb(32, 85, 79)
    } else {
        BAR
    };
    line(
        f,
        inner,
        inner.height - 2,
        Line::from(vec![
            Span::styled("▐", fg(c)),
            Span::styled(format!("{title:^button$}"), bold(BG).bg(c)),
            Span::styled("▌", fg(c).bg(shadow)),
            Span::styled("▖", fg(shadow)),
        ]),
    );
    line(
        f,
        inner,
        inner.height - 1,
        Line::styled(format!(" ▝{}▘", "▀".repeat(button)), fg(shadow)),
    );
}
