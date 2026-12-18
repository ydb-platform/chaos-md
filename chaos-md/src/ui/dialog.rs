use super::*;
use crate::{
    input::{draft_value, TIMES},
    plan::Test,
};
use ratatui::widgets::{Clear, Wrap};
fn heading(name: &str) -> Line<'static> {
    Line::styled(name.to_string(), bold(ACCENT))
}
fn options(a: &App) -> Vec<Line<'static>> {
    let mut lines = vec![heading(&a.stand())];
    for (key, name) in [
        ("SINGLE_HOST", "Узел воздействия"),
        ("DC_HOSTS", "Основной ЦОД"),
        ("DC_ALT_HOSTS", "Второй ЦОД"),
        ("CHAOS_STORAGE_ROLLING_HOSTS", "Узлы обслуживания"),
        ("NET_IFACES", "Интерфейсы"),
        ("YDB_PORTS", "Порты YDB"),
        ("DEFAULT_DISK_DEVICE", "Диск"),
        ("YDBD_STORAGE_SERVICE", "Хранение"),
        ("YDBD_TENANT_SERVICES", "Вычисления"),
    ] {
        let val = a.env(key);
        if !val.is_empty() {
            lines.push(Line::raw(format!("{name}: {val}")))
        }
    }
    let v = a.view();
    let p = &v.plan.defaults;
    lines.extend([
        Line::raw(""),
        heading(&v.plan.name),
        Line::raw(format!("Выбрано: {} из {}", v.count(), v.plan.tests.len())),
        Line::raw(format!("Узел: {} с    ЦОД: {} с", p.node, p.dc)),
        Line::raw(format!(
            "Между фазами: {} с    Между тестами: {} с",
            p.pause_between_phases, p.pause_between_tests
        )),
        Line::raw(if a.dry_run {
            "Пробный прогон"
        } else {
            "Обычный прогон"
        }),
    ]);
    lines
}
fn description(a: &App, t: &Test) -> Vec<Line<'static>> {
    let mut lines = vec![
        heading(&t.label()),
        Line::styled(t.entry.id.clone(), fg(DIM)),
    ];
    let path = a.repo_root.join("docs").join(format!("{}.md", t.entry.id));
    if let Ok(doc) = std::fs::read_to_string(path) {
        for l in doc.lines().skip(1).take_while(|l| *l != "## Запуск") {
            if let Some(h) = l.strip_prefix("## ") {
                lines.push(heading(h))
            } else if !l.is_empty() {
                lines.push(Line::raw(l.replace(['`', '*'], "")))
            } else if lines.last().is_some_and(|l| l.style.fg != Some(ACCENT)) {
                lines.push(Line::raw(""))
            }
        }
    } else {
        lines.push(Line::styled("Описание недоступно", fg(ERR)))
    }
    lines.push(heading("Параметры запуска"));
    let s = t.effective(&a.view().plan.defaults);
    if t.entry.id == "dc-plus-node-kill" {
        lines.push(Line::raw(format!(
            "Основной ЦОД: {}   Ещё один узел: {}   Время: {} с",
            a.env("DC_HOSTS"),
            a.env("DC_ALT_HOSTS")
                .split_whitespace()
                .next()
                .unwrap_or("—"),
            s.dc
        )))
    }
    if t.entry.id == "dc-partition" {
        lines.push(Line::raw(format!("Второй ЦОД: {}", a.env("DC_ALT_HOSTS"))))
    }
    if t.entry.group == "disk" {
        lines.push(Line::raw(format!(
            "Устройство: {}",
            a.env("DEFAULT_DISK_DEVICE")
        )))
    }
    if t.entry.id == "storage-rolling-restart" {
        lines.push(Line::raw(format!(
            "Узлы: {}",
            a.env("CHAOS_STORAGE_ROLLING_HOSTS")
        )))
    }

    for scope in s.scope {
        if t.entry.id == "storage-rolling-restart" {
            lines.push(Line::raw(format!("Наблюдение на узел: {} с", s.node)));
            continue;
        }
        let (time, key) = match scope {
            crate::catalog::Scope::Node => (s.node, "SINGLE_HOST"),
            crate::catalog::Scope::Dc => (s.dc, "DC_HOSTS"),
            _ => (s.dc, "DC_ALT_HOSTS"),
        };
        lines.push(Line::raw(format!(
            "{}: {} с   {}",
            scope_name(scope),
            time,
            a.env(key)
        )));
    }
    for (key, _) in t.param_options() {
        let env_key = match key {
            "cpu_percent" => "DEFAULT_CPU_PERCENT",
            "mem_percent" => "DEFAULT_MEM_PERCENT",
            "rate_mb" => "DEFAULT_MEM_RATE",
            "delay_ms" => "DEFAULT_NET_DELAY",
            "loss_percent" => "DEFAULT_NET_LOSS",
            "rate_mbit" => "DEFAULT_BW_RATE",
            "restart_mode" => "CHAOS_DISK_RESTART_MODE",
            _ => "",
        };
        let val = t
            .params
            .get(key)
            .map(|s| s.as_str())
            .unwrap_or_else(|| a.env(env_key));
        let text = if val.is_empty() || val.starts_with("$") {
            "по умолчанию"
        } else {
            val
        };
        lines.push(Line::raw(format!("{key}: {text}")))
    }
    lines
}
fn editor(a: &App) -> Vec<Line<'static>> {
    let d = a.draft.as_ref().unwrap();
    let mut lines = vec![
        heading(&d.test.label()),
        Line::styled(
            "Пустое поле наследует значение. Изменения действуют до выхода.",
            fg(DIM),
        ),
        Line::raw(""),
    ];
    let mut labels = vec!["Фазы  ← →".to_string()];
    labels.extend(TIMES.map(|s| format!("{s}, с")));
    for (k, opts) in d.test.param_options() {
        labels.push(format!("{k} ({opts})"))
    }
    for (i, title) in labels.iter().enumerate() {
        let v = draft_value(d, i);
        let active = d.row == i;
        let mut parts = vec![Span::raw(format!(
            "{} {title:<39}",
            if active { "›" } else { " " }
        ))];
        parts.extend(super::selector::field(
            if v.is_empty() { "—" } else { &v },
            if active { a.edit.as_ref() } else { None },
            19,
        ));
        lines.push(Line::from(parts).style(if active { fg(TEXT).bg(FOCUS) } else { fg(TEXT) }))
    }
    lines.push(Line::raw(""));
    lines.push(Line::styled(
        "  Применить  ",
        if d.row == labels.len() {
            bold(BG).bg(OK)
        } else {
            fg(OK)
        },
    ));
    lines
}
pub fn draw(f: &mut Frame, a: &App, q: &[Step]) {
    let (title, mut body, scroll) = if let Some(d) = &a.check_dialog {
        (
            format!("{}{}", d.title, if d.loading { " …" } else { "" }),
            d.lines.iter().cloned().map(Line::raw).collect::<Vec<_>>(),
            d.scroll,
        )
    } else if let Some(d) = a.dialog {
        let (name, lines) = match d {
            Dialog::Help => (
                "Горячие клавиши",
                vec![
                    heading("Испытания"),
                    Line::raw("V       Переключить каталог и последний план"),
                    Line::raw("P       Выбрать план"),
                    Line::raw("T       Описание теста под курсором"),
                    Line::raw("E       Настроить один тест (+ показывает свои параметры)"),
                    Line::raw("I       Настройки стенда и прогона"),
                    Line::raw("C       Проверить по SSH (вне пробного прогона)"),
                    Line::raw("S       Запросить запуск или остановку"),
                    Line::raw("Q       Выйти"),
                    Line::raw(""),
                    heading("Навигация"),
                    Line::raw("Tab / Shift+Tab    Следующая / предыдущая зона"),
                    Line::raw("↑ / ↓              Список, параметры и кнопка запуска"),
                    Line::raw("← / →              Раскрытие групп или выбор узла и ЦОД"),
                    Line::raw("PgUp / PgDn        Прокрутить список или журнал"),
                    Line::raw("L                  События / журнал"),
                    Line::raw("Shift+K            Очистить вывод"),
                    Line::raw("Shift+R            Перерисовать экран"),
                    Line::raw("H / ?              Справка"),
                ],
            ),
            Dialog::Settings => ("Настройки · только просмотр", options(a)),
            Dialog::Description => (
                "О тесте",
                a.current().map(|t| description(a, t)).unwrap_or_default(),
            ),
            Dialog::Edit => ("Параметры теста", editor(a)),
            Dialog::Plans => {
                let mut lines = vec![];
                let h = (f.area().height as usize).saturating_sub(12).max(1);
                let start = 1 + a.picker.saturating_sub(h);
                for (i, v) in a.views.iter().enumerate().skip(start).take(h) {
                    let chosen = i == a.picker;
                    lines.push(Line::styled(
                        format!(
                            "{} {:<37}  Тестов: {:>3} {}",
                            if chosen { "›" } else { " " },
                            fit(&v.plan.name, 37),
                            v.plan.tests.len(),
                            if a.active == i {
                                "● текущий"
                            } else {
                                ""
                            }
                        ),
                        if chosen {
                            bold(TEXT).bg(FOCUS)
                        } else {
                            fg(TEXT)
                        },
                    ))
                }
                let v = &a.views[a.picker];
                lines.extend([
                    Line::raw(""),
                    heading(
                        &v.path
                            .as_ref()
                            .unwrap()
                            .file_name()
                            .unwrap_or_default()
                            .to_string_lossy(),
                    ),
                    Line::raw(v.plan.description.clone()),
                    Line::raw(format!("Выбрано: {}", v.count())),
                ]);
                ("Выбор плана испытаний", lines)
            }
            Dialog::Start | Dialog::Stop | Dialog::Quit => {
                let prompt = match d {
                    Dialog::Start if a.dry_run => "Запустить пробный прогон?",
                    Dialog::Start => "Запустить испытания?",
                    Dialog::Stop => "Остановить испытания?",
                    _ => "Остановить испытания и выйти?",
                };
                let action = match d {
                    Dialog::Start => "Запустить",
                    Dialog::Stop => "Остановить",
                    _ => "Остановить и выйти",
                };
                let selected = bold(BG).bg(if d == Dialog::Start { OK } else { ERR });
                (
                    prompt,
                    vec![
                        heading(&a.stand()),
                        Line::raw(a.view().plan.name.clone()),
                        Line::raw(format!(
                            "Тестов: {}   Фаз: {}   Время: {}",
                            a.view().count(),
                            q.iter().filter(|s| s.kind == Kind::Run).count(),
                            duration(q.iter().map(|s| s.seconds as u64).sum())
                        )),
                        Line::raw(""),
                        Line::styled(
                            if a.dry_run {
                                "Без выполнения команд на стенде"
                            } else {
                                "Команды выполняются на стенде"
                            },
                            bold(WARN),
                        ),
                        Line::raw(""),
                        Line::from(vec![
                            Span::styled("  Отмена  ", if !a.yes { selected } else { fg(TEXT) }),
                            Span::raw("    "),
                            Span::styled(
                                format!("  {action}  "),
                                if a.yes { selected } else { fg(TEXT) },
                            ),
                        ]),
                    ],
                )
            }
        };
        (name.to_string(), lines, a.scroll)
    } else {
        return;
    };
    let area = f.area();
    let w = area.width.min(78) - 4;
    let text = Paragraph::new(std::mem::take(&mut body)).wrap(Wrap { trim: false });
    let n = text.line_count(w - 4);
    let h = (n + 4).min(area.height as usize - 4) as u16;
    let max_scroll = n.saturating_sub((h - 4) as usize).min(u16::MAX as usize);
    a.viewport.dialog_max.set(max_scroll);
    let r = Rect::new((area.width - w) / 2, (area.height - h) / 2, w, h);
    f.render_widget(Clear, r);
    let block = Block::bordered()
        .border_type(BorderType::Double)
        .style(fg(TEXT).bg(PANEL))
        .border_style(fg(WARN))
        .title(Span::styled(format!(" {title} "), bold(WARN)))
        .title_bottom(Line::from(vec![
            Span::styled(" Esc ", bold(BG).bg(WARN)),
            Span::styled(" Закрыть ", bold(TEXT).bg(BAR)),
        ]));
    f.render_widget(block, r);
    let offset = scroll.min(max_scroll);
    let content = r.inner(Margin::new(2, 2));
    f.render_widget(text.scroll((offset as u16, 0)), content);
    if a.check_dialog.is_some()
        || matches!(
            a.dialog,
            Some(Dialog::Help | Dialog::Settings | Dialog::Description)
        )
    {
        scrollbar(f, r.inner(Margin::new(0, 2)), offset, max_scroll, WARN);
    }
}
