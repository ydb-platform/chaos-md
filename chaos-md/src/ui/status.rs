use super::*;
use crate::catalog::Scope;

fn phase_label(s: &Step) -> &'static str {
    s.scope.map(scope_name).unwrap_or("ЦОД+1")
}

fn short_phase(s: &Step) -> &'static str {
    match s.scope {
        Some(Scope::Node) => "У",
        Some(Scope::Dc) => "Ц",
        Some(Scope::DcAlt) => "В",
        None => "К",
    }
}

// Показываем только фазы воздействия. Паузы и снятие остаются в списке шагов.
fn phase_strip(q: &[Step], width: usize, current: usize, offset: usize) -> Line<'static> {
    let phases: Vec<_> = q
        .iter()
        .enumerate()
        .filter(|(_, s)| s.kind == Kind::Run)
        .collect();
    if phases.is_empty() {
        return Line::default();
    }
    let count = phases.len().min(width.div_ceil(2));
    let first = phases
        .partition_point(|(idx, _)| *idx < offset)
        .min(phases.len() - count);
    let available = width - (count - 1);
    // У соседних сегментов ширина может отличаться на одну ячейку.
    let compact = available / count < 4;
    let mut bar = Vec::new();
    for (i, (idx, s)) in phases.iter().skip(first).take(count).enumerate() {
        if i > 0 {
            bar.push(Span::raw(" "));
        }
        let len = (i + 1) * available / count - i * available / count;
        let (bg, fg_color) = if idx + 1 == current {
            (OK, BG)
        } else if idx + 1 < current {
            (Color::Rgb(29, 78, 73), OK)
        } else if (first + i).is_multiple_of(2) {
            (FOCUS, TEXT)
        } else {
            (Color::Rgb(39, 77, 117), TEXT)
        };
        let text = if !s.number.is_empty() && s.number.chars().count() <= len {
            s.number.as_str()
        } else if !compact && phase_label(s).chars().count() <= len {
            phase_label(s)
        } else {
            short_phase(s)
        };
        bar.push(Span::styled(format!("{text:^len$}"), bold(fg_color).bg(bg)));
    }
    Line::from(bar)
}

fn progress(f: &mut Frame, r: Rect, y: u16, label: &str, done: u64, total: u64, color: Color) {
    let width = r.width as usize - 12;
    let done = done.min(total);
    let total = total.max(1);
    let filled = (done * width as u64 / total) as usize;
    let percent = done * 100 / total;
    line(
        f,
        r,
        y,
        Line::from(vec![
            Span::styled(format!("{label:<7}"), fg(DIM)),
            Span::styled("█".repeat(filled), fg(color)),
            Span::styled("░".repeat(width - filled), fg(BORDER)),
            Span::styled(format!(" {percent:>3}%"), bold(color)),
        ]),
    );
}
pub fn queue(f: &mut Frame, a: &App, r: Rect, q: &[Step]) {
    let focus = a.focus == Focus::Queue;
    let current = a.step_count().0;
    let phases = q.iter().filter(|s| s.kind == Kind::Run).count();
    let cap = if r.width < 34 {
        if a.is_running() {
            format!("Очередь {current}/{}", q.len())
        } else {
            format!("Очередь · фаз: {phases}")
        }
    } else if a.is_running() {
        format!("Очередь запуска {current}/{}", q.len())
    } else {
        format!("Очередь запуска · фаз: {phases}")
    };
    let inner = panel(f, r, &cap, focus).inner(Margin::new(1, 0));
    let width = inner.width as usize;
    let first_row = if inner.height >= 8 { 2 } else { 1 };
    let h = inner.height as usize - first_row;
    let max_offset = q.len().saturating_sub(h);
    a.viewport.queue_max.set(max_offset);
    if q.is_empty() {
        line(f, inner, 0, Line::styled(" Нет шагов", fg(DIM)));
        return;
    }
    let offset = if a.is_running() && !focus {
        current.saturating_sub(2)
    } else {
        a.queue_scroll
    }
    .min(max_offset);
    scrollbar(
        f,
        Rect::new(r.x, inner.y + first_row as u16, r.width, h as u16),
        offset,
        max_offset,
        if focus { ACCENT } else { DIM },
    );
    line(f, inner, 0, phase_strip(q, width, current, offset));
    for (i, s) in q.iter().enumerate().skip(offset).take(h) {
        let active = i + 1 == current;
        let c = if active {
            OK
        } else if s.kind == Kind::Run {
            TEXT
        } else {
            DIM
        };
        let mark = if active {
            "▶"
        } else if i + 1 < current {
            "✓"
        } else {
            " "
        };
        let phase = match s.kind {
            Kind::Run | Kind::Teardown => phase_label(s),
            Kind::Pause => "",
        };
        let right = if s.kind == Kind::Teardown {
            phase.into()
        } else {
            format!("{phase} {} с", s.seconds)
        };
        let n = width.saturating_sub(right.chars().count() + 3);
        let text = fit(&s.label, n);
        line(
            f,
            inner,
            (i - offset + first_row) as u16,
            Line::styled(
                format!("{mark} {text:<n$} {right}"),
                if active { bold(c) } else { fg(c) },
            ),
        )
    }
}
pub fn draw(f: &mut Frame, a: &App, r: Rect, q: &[Step], problem: Option<String>) {
    let frame = panel(f, r, "Состояние", false);
    let clock_margin = u16::from(frame.height >= 24);
    let inner = frame.inner(Margin::new(u16::from(frame.width >= 27), clock_margin));
    let now = Local::now();
    let index = a.step_count().0.saturating_sub(1);
    let total = q.iter().map(|s| s.seconds as u64).sum::<u64>();
    let elapsed = a.running_step().map_or(0, |(s, start)| {
        let start = if s.kind == Kind::Run {
            a.chaos_started_at.unwrap_or(start)
        } else {
            start
        };
        start.elapsed().as_secs().min(s.seconds as u64)
    });
    let seconds = q
        .iter()
        .skip(index)
        .map(|s| s.seconds as u64)
        .sum::<u64>()
        .saturating_sub(elapsed);
    let eta = now.checked_add_signed(chrono::Duration::seconds(
        seconds.min(i32::MAX as u64) as i64
    ));
    let end = eta
        .map(|t| t.format("%H:%M:%S").to_string())
        .unwrap_or_default();
    let w = inner.width as usize;
    let clock_height = clock::draw(f, inner, now, a.env("CHAOS_CLOCK_HEIGHT") != "1");
    let divider = inner.y + clock_height + clock_margin;
    let inner = Rect::new(inner.x, divider, inner.width, frame.bottom() - divider);
    line(f, inner, 0, Line::styled("─".repeat(w), fg(BORDER)));
    pair(
        f,
        inner,
        1,
        if a.is_running() {
            "Осталось"
        } else {
            "Длительность"
        },
        &duration(seconds),
        ACCENT,
    );
    pair(
        f,
        inner,
        2,
        "Окончание",
        if q.is_empty() { "—" } else { &end },
        ACCENT,
    );
    if let Some(dt) = eta.filter(|dt| dt.date_naive() != now.date_naive()) {
        pair(f, inner, 3, "", &dt.format("%d.%m.%Y").to_string(), DIM)
    }
    let (msg, c) = match a.runner {
        RunnerStatus::Running { .. } if a.stop_teardown_running => ("Восстановление", WARN),
        RunnerStatus::Running { .. } if q.get(index).is_some_and(|s| s.kind == Kind::Pause) => {
            ("Пауза", WARN)
        }
        RunnerStatus::Running { .. } => ("Идут испытания", OK),
        _ if problem.is_some() => ("Ошибка параметров", ERR),
        _ if q.is_empty() => ("Нет выбранных тестов", DIM),
        RunnerStatus::Finished { ok: false, .. } => ("Прогон прерван", ERR),
        RunnerStatus::Finished { .. } => ("Прогон завершён", OK),
        _ => ("Готов к запуску", OK),
    };
    line(f, inner, 4, Line::styled(format!("{msg:^w$}"), bold(c)));
    line(f, inner, 5, Line::styled("─".repeat(w), fg(BORDER)));
    let v = a.view();
    pair(
        f,
        inner,
        6,
        "Тесты",
        &format!("{} из {}", v.count(), v.plan.tests.len()),
        TEXT,
    );
    pair(
        f,
        inner,
        7,
        "Фазы",
        &q.iter().filter(|s| s.kind == Kind::Run).count().to_string(),
        TEXT,
    );
    pair(
        f,
        inner,
        8,
        "Порядок",
        if a.active == 0 {
            "По каталогу"
        } else {
            "По плану"
        },
        TEXT,
    );
    pair(
        f,
        inner,
        9,
        "Прогон",
        if a.dry_run {
            "Пробный"
        } else {
            "Обычный"
        },
        if a.dry_run { ACCENT } else { WARN },
    );
    let mut extra = vec![];
    let mut y = if inner.height < 15 { 10 } else { 11 };
    if let Some(e) = problem {
        extra.push(Line::styled(e, fg(ERR)))
    }
    if let Some((s, _)) = a.running_step() {
        if !a.stop_teardown_running {
            progress(f, inner, y, "Всего", total - seconds, total, ACCENT);
            y += 1;
        }
        if s.seconds > 0 {
            let pause = s.kind == Kind::Pause;
            progress(
                f,
                inner,
                y,
                if pause { "Пауза" } else { "Фаза" },
                elapsed,
                s.seconds as u64,
                if pause { WARN } else { OK },
            );
            y += 1;
            pair(
                f,
                inner,
                y,
                "Осталось",
                &duration(s.seconds as u64 - elapsed),
                TEXT,
            );
            y += 1;
        }
        if inner.height > y + 3 {
            y += 1;
        }
        extra.push(Line::styled(s.label.clone(), bold(ACCENT)));
        if let Some(ev) = &a.current_event {
            extra.push(Line::styled(ev.raw_details.clone(), fg(DIM)))
        }
    } else if let Some(t) = a.current() {
        extra.push(Line::styled(t.name.clone(), bold(ACCENT)));
        let p = t.effective(&v.plan.defaults);
        if t.entry.scopes.is_empty() {
            extra.push(Line::raw(format!("ЦОД + узел: {} с", p.dc)))
        }
        if t.entry.id == "storage-rolling-restart" {
            extra.push(Line::raw(format!(
                "{} × {} с на узел",
                t.repetitions, p.node
            )));
            if a.env("CHAOS_STORAGE_ROLLING_HOSTS").is_empty() {
                extra.push(Line::styled("Узлы не заданы", fg(WARN)))
            }
        }
        for s in p
            .scope
            .into_iter()
            .filter(|_| t.entry.id != "storage-rolling-restart")
        {
            extra.push(Line::raw(format!(
                "{}: {} с",
                scope_name(s),
                if s == crate::catalog::Scope::Node {
                    p.node
                } else {
                    p.dc
                }
            )))
        }
        for (k, v) in &t.params {
            extra.push(Line::styled(format!("{k}: {v}"), fg(WARN)))
        }
    }
    f.render_widget(
        Paragraph::new(extra).wrap(ratatui::widgets::Wrap { trim: false }),
        Rect::new(
            inner.x,
            inner.y + y,
            inner.width,
            inner.height.saturating_sub(y),
        ),
    )
}
