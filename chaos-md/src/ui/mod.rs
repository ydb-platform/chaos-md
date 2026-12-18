mod clock;
mod dialog;
mod log;
mod selector;
mod status;
use crate::{
    app::*,
    queue::{Kind, Step},
    theme::*,
};
use chrono::Local;
use ratatui::{
    prelude::*,
    widgets::{Block, BorderType, Paragraph},
};

// Полоса замещает правую рамку и не меняет ширину переноса текста.
fn scrollbar(f: &mut Frame, viewport: Rect, offset: usize, max_offset: usize, color: Color) {
    if max_offset == 0 || viewport.height < 4 {
        return;
    }
    let height = viewport.height as usize;
    // Координаты бегунка считаются в половинах строки между стрелками.
    let track = (height - 2) * 2;
    let total = height + max_offset;
    let size = ((track * height + total / 2) / total).clamp(2, track - 1);
    let start = (offset.min(max_offset) * (track - size) + max_offset / 2) / max_offset;
    let end = start + size;
    let column = Rect::new(viewport.right() - 1, viewport.y, 1, viewport.height);
    let arrow = |enabled| if enabled { bold(color) } else { bold(DIM) }.bg(BAR);
    line(f, column, 0, Line::styled("^", arrow(offset > 0)));
    for i in 0..height - 2 {
        let top = (start..end).contains(&(2 * i));
        let bottom = (start..end).contains(&(2 * i + 1));
        let (glyph, style) = match (top, bottom) {
            (true, true) => ("█", fg(color).bg(BAR)),
            (true, false) => ("▀", fg(color).bg(BAR)),
            (false, true) => ("▄", fg(color).bg(BAR)),
            // Фон виден только в правой четверти ячейки.
            _ => ("▊", fg(BAR).bg(BORDER)),
        };
        line(f, column, i as u16 + 1, Line::styled(glyph, style));
    }
    line(
        f,
        column,
        viewport.height - 1,
        Line::styled("v", arrow(offset < max_offset)),
    );
}

fn panel(f: &mut Frame, r: Rect, name: &str, focused: bool) -> Rect {
    let c = if focused { ACCENT } else { DIM };
    let b = Block::bordered()
        .title(Span::styled(format!(" {name} "), bold(c)))
        .border_type(if focused {
            BorderType::Double
        } else {
            BorderType::Plain
        })
        .border_style(fg(if focused { ACCENT } else { BORDER }));
    let inner = b.inner(r);
    f.render_widget(b, r);
    inner
}
fn line(f: &mut Frame, r: Rect, y: u16, l: impl Into<Line<'static>>) {
    if y < r.height {
        f.render_widget(
            Paragraph::new(l.into()),
            Rect::new(r.x, r.y + y, r.width, 1),
        )
    }
}
fn fit(s: &str, n: usize) -> String {
    if s.chars().count() <= n {
        return s.to_string();
    }
    if n == 0 {
        return String::new();
    }
    format!("{}…", s.chars().take(n - 1).collect::<String>())
}
fn pair(f: &mut Frame, r: Rect, y: u16, left: &str, right: &str, c: Color) {
    let n = (r.width as usize).saturating_sub(right.chars().count());
    line(
        f,
        r,
        y,
        Line::from(vec![
            Span::styled(format!("{:<n$}", fit(left, n)), fg(DIM)),
            Span::styled(right.to_string(), bold(c)),
        ]),
    )
}
fn key(k: &str, s: &str) -> Vec<Span<'static>> {
    vec![
        Span::styled(format!(" {k} "), bold(BG).bg(DIM)),
        Span::styled(format!(" {s} "), fg(TEXT)),
    ]
}
fn footer(f: &mut Frame, a: &App, r: Rect) {
    let help = if !a.message.is_empty() {
        Line::styled(format!(" {}", a.message), bold(WARN))
    } else {
        let mut keys = vec![];
        match a.dialog {
            Some(Dialog::Plans) => {
                keys.extend([("↑↓", "План"), ("Enter", "Открыть"), ("Esc", "Назад")])
            }
            Some(Dialog::Start | Dialog::Stop | Dialog::Quit) => keys.extend([
                ("← →", "Выбор"),
                ("Enter", "Подтвердить"),
                ("Esc", "Отмена"),
            ]),
            Some(Dialog::Edit) if a.edit.is_none() => keys.extend([
                ("↑↓", "Поле"),
                ("Enter", "Изменить"),
                ("R", "По умолчанию"),
                ("Esc", "Отмена"),
            ]),
            Some(Dialog::Help | Dialog::Description | Dialog::Settings) => {
                keys.extend([("↑↓", "Прокрутка"), ("Esc", "Закрыть")])
            }
            _ if a.edit.is_some() => {
                keys.extend([("Enter", "Принять"), ("Esc", "Отменить"), ("Tab", "Дальше")])
            }
            _ if a.check_dialog.is_some() => keys.extend([("↑↓", "Прокрутка"), ("Esc", "Закрыть")]),
            _ => {
                keys.push(("H", "Справка"));
                if a.focus == Focus::Tests && a.current().is_some() {
                    keys.push(("T", "О тесте"));
                    if !a.is_running() && r.width >= 93 {
                        keys.push(("E", "Правка"))
                    }
                }
                keys.push(("I", "Настройки"));
                if r.width >= 90 {
                    keys.push(("Tab", "Зона"))
                }
                if !a.is_running() {
                    keys.extend([("V", "Вид"), ("P", "Планы")])
                }
                keys.extend([
                    (
                        "S",
                        if a.is_running() {
                            "Стоп"
                        } else {
                            "Запуск"
                        },
                    ),
                    ("Q", "Выход"),
                ]);
                if a.focus == Focus::Tests && !a.dry_run && !a.is_running() && r.width >= 111 {
                    keys.push(("C", "Проверка"))
                }
            }
        }
        Line::from(
            keys.into_iter()
                .flat_map(|(k, s)| key(k, s))
                .collect::<Vec<_>>(),
        )
    };
    f.render_widget(Paragraph::new(help).style(fg(TEXT).bg(BAR)), r)
}
pub fn draw(f: &mut Frame, a: &App) {
    let area = f.area();
    f.render_widget(Block::default().style(fg(TEXT).bg(BG)), area);
    if area.width < 80 || area.height < 23 {
        line(f, area, 0, "Chaos MD: нужно окно от 80 × 23".to_string());
        if !a.is_running() {
            line(f, area, 1, "Q Выход".to_string());
        } else {
            line(f, area, 1, "Идут испытания. Увеличьте окно.".to_string())
        }
        return;
    }
    let [top, main, bottom] = Layout::vertical([
        Constraint::Length(1),
        Constraint::Min(0),
        Constraint::Length(1),
    ])
    .areas(area);
    let prefix = format!(
        " 🗿 Chaos MD · v{} │ {} ",
        env!("CARGO_PKG_VERSION"),
        if a.active == 0 {
            "Каталог"
        } else {
            "План"
        }
    );
    f.render_widget(
        Paragraph::new(Line::styled(prefix, bold(ACCENT))).style(fg(TEXT).bg(BAR)),
        top,
    );
    let stand = fit(&a.stand(), top.width.saturating_sub(38) as usize);
    f.render_widget(
        Paragraph::new(format!("{stand} "))
            .right_aligned()
            .style(fg(TEXT)),
        Rect::new(top.x + 36, top.y, top.width - 36, 1),
    );
    let wide = area.width >= 100;
    let [left, mid, right] = Layout::horizontal([
        Constraint::Length(if area.width >= 120 {
            41
        } else if wide {
            35
        } else {
            30
        }),
        Constraint::Min(22),
        Constraint::Length(if wide { 31 } else { 22 }),
    ])
    .areas(main);
    let [logs, q] = Layout::vertical([
        Constraint::Min(6),
        Constraint::Length((main.height / 3).clamp(7, 12)),
    ])
    .areas(mid);
    let preview = if a.is_running() {
        Ok(a.queue.clone())
    } else {
        a.view().queue()
    };
    let problem = preview.as_ref().err().map(|e| format!("{e:#}"));
    let steps = preview.unwrap_or_default();
    selector::draw(f, a, left, !steps.is_empty());
    log::draw(f, a, logs);
    status::queue(f, a, q, &steps);
    status::draw(f, a, right, &steps, problem);
    footer(f, a, bottom);
    dialog::draw(f, a, &steps)
}
