use super::*;
use crate::ansi::parse_ansi_line;
use ratatui::widgets::Wrap;
fn rows(entry: &LogLine, width: u16) -> usize {
    let (cached, n) = entry.wrapped.get();
    if cached == width {
        return n;
    }
    let n = Paragraph::new(entry.text.clone())
        .wrap(Wrap { trim: false })
        .line_count(width)
        .max(1);
    entry.wrapped.set((width, n));
    n
}

pub fn draw(f: &mut Frame, a: &App, r: Rect) {
    let timeline = a.focus == Focus::Timeline;
    let title = if timeline {
        "События"
    } else {
        "Журнал"
    };
    let inner = panel(f, r, title, matches!(a.focus, Focus::Log | Focus::Timeline));
    let (history, scroll) = if timeline {
        (&a.timeline_lines, a.timeline_scroll)
    } else {
        (&a.log_lines, a.log_scroll)
    };
    let h = inner.height as usize;
    let tail = if timeline {
        history
            .is_empty()
            .then(|| Line::styled("Событий пока нет", fg(DIM)))
    } else {
        a.log_current.as_deref().map(parse_ansi_line)
    }
    .map(LogLine::from);
    let entries = history.iter().chain(&tail);
    let total = entries
        .clone()
        .map(|entry| rows(entry, inner.width))
        .sum::<usize>();
    let max = total.saturating_sub(h);
    a.viewport.log_max.set(max);
    let offset = max.saturating_sub(scroll);
    scrollbar(
        f,
        r.inner(Margin::new(0, 1)),
        offset,
        max,
        if matches!(a.focus, Focus::Log | Focus::Timeline) {
            ACCENT
        } else {
            DIM
        },
    );

    // В журнале смещение отсчитывается от конца. Рисуем только видимые записи.
    let mut skip = scroll.min(max);
    let mut visible = Vec::new();
    let mut height = 0;
    for entry in entries.rev() {
        let n = rows(entry, inner.width);
        if skip >= n {
            skip -= n;
            continue;
        }
        height += n - skip;
        skip = 0;
        visible.push(entry.text.clone());
        if height >= h {
            break;
        }
    }
    visible.reverse();
    let first = height.saturating_sub(h).min(u16::MAX as usize) as u16;
    let para = Paragraph::new(visible)
        .wrap(Wrap { trim: false })
        .scroll((first, 0));
    f.render_widget(para, inner);
}
