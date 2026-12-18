//! Проверяем реальные обработчики клавиш и ячейки экрана, без SSH.
mod common;
use chaos_md::{app::*, catalog::Scope, input::KeyOutcome, queue::Kind, state};
use common::*;
use crossterm::event::KeyCode::*;
use std::time::Instant;

fn run(a: &mut App) {
    a.view_mut().selected[0] = true;
    a.queue = a.view().queue().unwrap();
    a.runner = RunnerStatus::Running {
        step_idx: 0,
        started_at: Instant::now(),
        started_wall: chrono::Local::now(),
    };
}

#[test]
fn layout_and_time() {
    let mut a = fresh_app();
    a.view_mut().selected[0] = true;
    let s = snapshot_default(&a);
    for text in [
        "Chaos MD",
        "Каталог",
        "Параметры прогона",
        "[*]",
        "Нагрузка на процессор",
        "Журнал",
        "Очередь запуска",
        "Длительность",
        "00:40:00",
        "Окончание",
        "Пробный прогон",
        "Справка",
        "Настройки",
    ] {
        assert!(s.contains(text), "{text}: {s}")
    }
    for (w, h) in [(80, 23), (120, 45), (40, 12), (1, 1)] {
        snapshot(&a, w, h);
    }
    assert!(snapshot(&a, 80, 23).contains("Пробный прогон"));
}
#[test]
fn empty_log_is_blank_in_catalog_and_plan() {
    let mut a = fresh_app();
    for view in [0, 1] {
        a.change_view(view);
        let screen = snapshot(&a, 120, 39);
        for row in screen.lines().skip(2).take(23) {
            assert!(row.chars().skip(42).take(46).all(|c| c == ' '), "{row}");
        }
    }
}

#[test]
fn navigation_and_selection() {
    let mut a = fresh_app();
    press(&mut a, Enter);
    assert!(a.view().selected[0]);
    press_char(&mut a, ' ');
    assert!(!a.view().selected[0]);
    press_many(&mut a, &[Left, Left]);
    assert_eq!(a.view().rows()[1], Row::Group("disk".into()));
    press_many(&mut a, &[Right, Right]);
    assert_eq!(a.view().index(), Some(0));
    press(&mut a, End);
    assert_eq!(a.current().unwrap().entry.id, "dc-plus-node-kill");
    assert!(snapshot(&a, 90, 25).contains("Отказ ЦОД и узла"));
    press_many(&mut a, &[Home, Up]);
    assert_eq!(a.view().cursor, 0);
    for f in [
        Focus::Params,
        Focus::Start,
        Focus::Log,
        Focus::Queue,
        Focus::Timeline,
        Focus::Tests,
    ] {
        press(&mut a, Tab);
        assert_eq!(a.focus, f)
    }
    press(&mut a, BackTab);
    assert_eq!(a.focus, Focus::Timeline);
}
#[test]
fn arrows_follow_visible_rows_in_both_views() {
    let mut a = fresh_app();
    for index in [0, 1, 2] {
        a.change_view(index);
        press_many(&mut a, &[End, Down]);
        assert_eq!(a.focus, Focus::Params);
        press(&mut a, Left);
        assert_eq!(a.param, 0);
        press(&mut a, Down);
        assert_eq!(a.param, 2);
        press_many(&mut a, &[Up, Right, Right]);
        assert_eq!(a.param, 1);
        for row in 2..=6 {
            press(&mut a, Down);
            assert_eq!(a.param, row);
        }
        press(&mut a, Down);
        assert_eq!(a.focus, Focus::Start);
        press(&mut a, Down);
        assert_eq!(a.focus, Focus::Start);
        for row in (1..=6).rev() {
            press(&mut a, Up);
            assert_eq!(a.focus, Focus::Params);
            assert_eq!(a.param, row);
        }
        press(&mut a, Up);
        assert_eq!(a.focus, Focus::Tests);
        assert_eq!(a.view().cursor + 1, a.view().rows().len());
        assert_eq!(a.view().count(), 0);
        assert!(a.dry_run);
    }
    run(&mut a);
    press(&mut a, Down);
    assert_eq!(a.focus, Focus::Start);
    press(&mut a, Up);
    assert_eq!(a.focus, Focus::Tests);
}

#[test]
fn clock_height_defaults_to_double_and_keeps_progress_visible() {
    let mut a = fresh_app();
    run(&mut a);
    for (setting, rows) in [("", 5), ("1", 3), ("2", 5)] {
        if !setting.is_empty() {
            a.env_config
                .insert("CHAOS_CLOCK_HEIGHT".into(), setting.into());
        }
        for (width, height, margin) in [(80, 23, 0), (120, 23, 0), (80, 28, 1), (120, 39, 1)] {
            let s = snapshot(&a, width, height);
            let clock: Vec<_> = s
                .lines()
                .skip(2)
                .map(|line| line.rsplit('│').nth(1).unwrap())
                .take_while(|line| !line.contains('─'))
                .collect();
            assert_eq!(clock.len(), rows + 2 * margin, "{s}");
            if margin == 1 {
                assert!(
                    clock[0].trim().is_empty() && clock[rows + 1].trim().is_empty(),
                    "{s}"
                );
            }
            let clock = &clock[margin..margin + rows];
            assert!(clock.iter().all(|line| line.contains(['█', '▀', '▄'])));
            assert_eq!(
                clock.iter().any(|line| line.contains(['▀', '▄'])),
                rows == 3
            );
            assert!(s.contains("Всего  ░") && s.contains("Фаза   ░"), "{s}");
            assert_eq!(s.matches("Осталось").count(), 2);
        }
    }
}

#[test]
fn clock_shadow_and_field_margins_fit_the_panel() {
    let mut a = fresh_app();
    press_many(&mut a, &[Tab, Right]);
    for (w, h) in [
        (80, 23),
        (99, 32),
        (100, 23),
        (110, 38),
        (120, 39),
        (160, 50),
    ] {
        let text = snapshot(&a, w, h);
        assert!(text.contains("▀") && !text.contains("≈"));
        assert!(text.contains("❯[*] ЦОД"));
        let left: Vec<_> = text
            .lines()
            .filter_map(|row| row.strip_prefix('║')?.split_once('║').map(|(s, _)| s))
            .collect();
        assert_eq!(
            left.iter().filter(|s| s.ends_with(" с ")).count(),
            4,
            "{text}"
        );
        let button = left.iter().position(|s| s.contains("[S]")).unwrap();
        assert!(left[button].starts_with("▐") && left[button].ends_with("▌▖"));
        assert_eq!(button + 2, left.len());
        assert!(left[button + 1].starts_with(" ▝▀") && left[button + 1].ends_with("▀▘"));
        let mut bottom = text.lines().rev();
        assert!(bottom.next().unwrap().contains("Справка"));
        assert!(bottom.next().unwrap().starts_with("╚═"));
        assert!(bottom.next().unwrap().starts_with("║ ▝▀"));
        assert!(bottom.next().unwrap().contains("[S]"));
        assert!(text.lines().skip(2).take(4).any(|s| s.contains("█")));
    }
}

#[test]
fn phase_strip_separates_runs_and_progress_includes_pauses() {
    let mut a = fresh_app();
    a.change_view(1);
    a.view_mut().plan.defaults.pause_between_phases = 600;
    run(&mut a);
    let RunnerStatus::Running { started_at, .. } = &mut a.runner else {
        unreachable!()
    };
    *started_at -= std::time::Duration::from_secs(300);
    let s = snapshot_default(&a);
    assert!(s
        .lines()
        .any(|row| row.contains("Всего  █") && row.contains("16%")));
    assert!(s
        .lines()
        .any(|row| row.contains("Фаза   █") && row.contains("50%")));
    // Две фазы, а не пять сегментов с двумя снятиями и паузой.
    let strip = s
        .lines()
        .skip_while(|line| !line.contains("Очередь запуска"))
        .nth(1)
        .unwrap();
    let phases = strip.split('│').nth(1).unwrap();
    assert_eq!(phases.split_whitespace().collect::<Vec<_>>(), ["01", "01"]);
}

#[test]
fn full_catalog_uses_one_letter_per_narrow_segment() {
    let mut a = fresh_app();
    a.view_mut().plan.defaults.scope.push(Scope::DcAlt);
    a.view_mut().select_enabled();
    let queue = a.view().queue().unwrap();
    let count = queue.iter().filter(|s| s.kind == Kind::Run).count();
    let labels = |width| {
        let screen = snapshot(&a, width, 39);
        let row = screen
            .lines()
            .skip_while(|line| !line.contains("Очередь запуска"))
            .nth(1)
            .unwrap();
        row.split('│')
            .nth(1)
            .unwrap()
            .split_whitespace()
            .map(str::to_owned)
            .collect::<Vec<_>>()
    };
    // Панели и отступы занимают 76 колонок, разделители ещё count - 1.
    let threshold = (76 + 5 * count - 1) as u16;
    let compact = labels(threshold - 1);
    assert_eq!(compact.len(), count);
    assert!(compact.iter().all(|label| label.chars().count() == 1));
    assert_eq!(&compact[..3], ["У", "Ц", "В"]);
    assert_eq!(compact.last().unwrap(), "К");
    assert_eq!(&labels(threshold)[..2], ["Узел", "ЦОД"]);
    assert_eq!(labels(135).len(), count);
}

#[test]
fn plans_keep_separate_marks_and_restore_by_slug() {
    let mut a = fresh_app();
    press_char(&mut a, ' ');
    press_char(&mut a, 'p');
    assert!(snapshot_default(&a).contains("methodology-v1.yaml"));
    press_many(&mut a, &[Down, Enter]);
    assert_eq!(a.view().plan.tests.len(), 15);
    assert_eq!(a.view().plan.tests[12].entry.id, "net-drop");
    press_many(&mut a, &[Down, Enter]);
    press_char(&mut a, 'v');
    assert!(a.view().selected[0]);
    assert!(!a.view().selected[1]);
    press_char(&mut a, 'v');
    assert!(a.view().selected[1]);
    assert!(!a.view().selected[0]);
    state::save(&a).unwrap();
    let mut b = App::new(a.repo_root.clone(), None).unwrap();
    state::load(&mut b, false).unwrap();
    assert_eq!(a.active, b.active);
    assert_eq!(a.view().selected, b.view().selected)
}
#[test]
fn isolated_node_mark_does_not_select_a_whole_dc_after_reload() {
    let mut a = fresh_app();
    let i = a
        .view()
        .plan
        .tests
        .iter()
        .position(|t| t.entry.id == "net-drop")
        .unwrap();
    a.view_mut().selected[i] = true;
    a.view_mut().plan.tests[i].settings.scope = Some(vec![Scope::Node]);
    state::save(&a).unwrap();
    let mut b = App::new(a.repo_root.clone(), None).unwrap();
    state::load(&mut b, false).unwrap();
    assert!(!b.view().selected[i]);
}

#[test]
fn fields_commit_or_cancel() {
    let mut a = fresh_app();
    press_many(&mut a, &[Tab, Enter]);
    assert_eq!(a.view().plan.defaults.scope, vec![Scope::Dc]);
    press_many(
        &mut a,
        &[
            Enter,
            Down,
            Char('7'),
            Char('0'),
            Left,
            Char('1'),
            Char('i'),
        ],
    );
    assert_eq!(a.dialog, Some(Dialog::Settings));
    press_many(&mut a, &[Esc, Enter]);
    assert_eq!(a.view().plan.defaults.node, 710);
    press_many(&mut a, &[Char('0'), Enter]);
    assert!(a.edit.is_some());
    assert!(!a.message.is_empty());
    press(&mut a, Esc);
    assert_eq!(a.view().plan.defaults.node, 710);
    press_many(
        &mut a,
        &[
            Char('1'),
            Char('2'),
            Backspace,
            Char('3'),
            Tab,
            Char('4'),
            Enter,
        ],
    );
    assert_eq!(a.view().plan.defaults.node, 13);
    assert_eq!(a.view().plan.defaults.dc, 4);
    press_many(&mut a, &[End, Char(' ')]);
    assert!(!a.dry_run);
}
#[test]
fn test_editor_and_validation() {
    let mut a = fresh_app();
    press_many(&mut a, &[Char('e'), Down, Char('3'), Enter, End, Enter]);
    assert_eq!(a.dialog, None);
    assert_eq!(a.current().unwrap().settings.node, Some(3));
    press_many(&mut a, &[Char('e'), End, Up, Char('0'), Enter]);
    assert!(a.message.contains("cpu_percent"));
    press_many(&mut a, &[Esc, Char('8'), Char('0'), Enter, End, Enter]);
    assert_eq!(a.current().unwrap().params["cpu_percent"], "80");
    press_many(&mut a, &[Char('e'), Char('r'), Esc]);
    assert_eq!(a.current().unwrap().params["cpu_percent"], "80");
}
#[test]
fn help_card_and_safe_settings() {
    let mut a = fresh_app();
    a.env_config
        .insert("GRAFANA_TOKEN".into(), "hidden-value".into());
    a.env_config
        .insert("CLUSTER_HOSTS".into(), "node1 node2".into());
    assert!(a.stand().starts_with("node1"));
    a.env_config.insert("STAND_NAME".into(), "Lab".into());
    assert!(a.stand().starts_with("Lab"));
    press_char(&mut a, 'h');
    let s = snapshot_default(&a);
    assert!(s.contains("Горячие клавиши"));
    assert!(!s.contains("F1"));
    press_char(&mut a, 't');
    let s = snapshot_default(&a);
    assert!(s.contains("Назначение"));
    assert!(!s.contains("Технические подробности"));
    press_char(&mut a, 'i');
    let s = snapshot_default(&a);
    assert!(!s.contains("hidden-value"));
    assert!(s.contains("Настройки"));
    press(&mut a, Esc);
    press_char(&mut a, 'c');
    assert!(a.pending_check.is_none());
    a.dry_run = false;
    press_char(&mut a, 'c');
    assert_eq!(a.pending_check, Some(0));
    a.check_dialog = Some(CheckDialog {
        title: "Check".into(),
        lines: vec![],
        scroll: 0,
        loading: false,
    });
    press_char(&mut a, 'c');
    assert!(a.check_dialog.is_none());
}
#[test]
fn confirmation_defaults_to_cancel_and_requires_selection() {
    let mut a = fresh_app();
    press_char(&mut a, 's');
    assert!(a.dialog.is_none());
    press_many(&mut a, &[Enter, Tab, Tab, Enter]);
    assert_eq!(a.dialog, Some(Dialog::Start));
    assert_eq!(press(&mut a, Enter), KeyOutcome::Nothing);
    press_many(&mut a, &[Char(' '), Right]);
    assert_eq!(press(&mut a, Enter), KeyOutcome::StartQueue);
    assert!(!a.queue.is_empty());
}
#[test]
fn running_locks_changes_and_stop_requires_confirmation() {
    let mut a = fresh_app();
    run(&mut a);
    let s = snapshot_default(&a);
    assert!(s.contains("Остановить") && s.contains("Осталось") && s.contains("1/4"));
    assert!(s.contains("Всего  ░") && s.contains("Фаза   ░"));
    let flags = a.view().selected.clone();
    press_many(&mut a, &[Char(' '), Char('v'), Char('p'), Char('e')]);
    assert_eq!(a.active, 0);
    assert_eq!(a.view().selected, flags);
    assert_eq!(a.dialog, None);
    press_char(&mut a, 's');
    assert_eq!(a.dialog, Some(Dialog::Stop));
    press(&mut a, Esc);
    assert!(!a.stop_requested);
    press_many(&mut a, &[Char('q'), Enter]);
    assert!(!a.should_quit);
    press_many(&mut a, &[Char('s'), Right, Enter]);
    assert!(a.stop_requested);
    assert!(!a.should_quit);
}
#[test]
fn pause_has_no_running_test() {
    let mut a = fresh_app();
    a.view_mut().plan.defaults.pause_between_phases = 60;
    run(&mut a);
    assert_eq!(a.queue[2].kind, Kind::Pause);
    if let RunnerStatus::Running { step_idx, .. } = &mut a.runner {
        *step_idx = 2
    }
    let s = snapshot_default(&a);
    assert!(s.contains("Пауза"));
    assert!(!s.contains("▶[*]"));
    assert!(s.contains("Пауза  ░") && s.contains("Всего  █"));
}
fn scrollbar_column(screen: &str) -> String {
    let Some((top, col)) = screen
        .lines()
        .enumerate()
        .find_map(|(i, line)| line.chars().position(|c| c == '^').map(|col| (i, col)))
    else {
        return String::new();
    };
    screen
        .lines()
        .skip(top)
        .map(|row| row.chars().nth(col).unwrap())
        .take_while(|c| matches!(c, '^' | '█' | '▀' | '▄' | '▊' | 'v'))
        .collect()
}

#[test]
fn list_scrollbar_tracks_visible_rows_and_disappears_when_folded() {
    let mut a = fresh_app();
    let top = scrollbar_column(&snapshot(&a, 120, 28));
    assert!(top.starts_with("^█") && top.ends_with("▊v"), "{top}");
    press(&mut a, End);
    let bottom = scrollbar_column(&snapshot(&a, 120, 28));
    assert!(
        bottom.starts_with("^▊") && bottom.ends_with("█v"),
        "{bottom}"
    );
    assert!(!snapshot(&a, 120, 39).contains('^'));
    press_many(&mut a, &[Home, Left, Down, Left, Down, Left]);
    assert!(!snapshot(&a, 120, 28).contains('^'));
    press(&mut a, Right);
    assert!(snapshot(&a, 120, 28).contains('^'));
    a.change_view(2);
    assert!(snapshot(&a, 120, 28).contains('^'));
    assert!(!snapshot(&a, 120, 30).contains('^'));
}

#[test]
fn dialog_scrollbar_tracks_wrapped_text_and_resize() {
    let mut a = fresh_app();
    a.change_view(2);
    press_many(&mut a, &[End, Char('t')]);
    let top = scrollbar_column(&snapshot(&a, 120, 28));
    assert!(top.starts_with("^█") && top.ends_with("▊v"), "{top}");
    press(&mut a, End);
    let screen = snapshot(&a, 120, 28);
    let bottom = scrollbar_column(&screen);
    assert!(
        bottom.starts_with("^▊") && bottom.ends_with("█v"),
        "{bottom}"
    );
    assert!(screen.contains("Наблюдение на узел"));
    snapshot(&a, 120, 32);
    let max = a.viewport.dialog_max.get();
    press(&mut a, Up);
    assert_eq!(a.scroll, max - 1);
    assert!(!snapshot(&a, 120, 60).contains('^'));
    press_char(&mut a, 'i');
    assert!(!snapshot(&a, 120, 32).contains('^'));
}

#[test]
fn log_scrolls_by_wrapped_rows_and_keeps_the_live_line() {
    let mut a = fresh_app();
    a.focus = Focus::Log;
    a.log_lines
        .push_back(format!("BEGIN {} FINISH", "test ".repeat(440)).into());
    a.log_current = Some("live".into());
    let bottom = snapshot(&a, 120, 39);
    assert!(bottom.contains("live") && !bottom.contains("BEGIN"));
    let bar = scrollbar_column(&bottom);
    assert!(bar.starts_with("^▊") && bar.ends_with("█v"), "{bar}");
    press(&mut a, Home);
    let top = snapshot(&a, 120, 39);
    assert!(top.contains("BEGIN") && !top.contains("live"));
    assert!(scrollbar_column(&top).starts_with("^█"));
    press(&mut a, Down);
    let next = snapshot(&a, 120, 39);
    assert!(!next.contains("BEGIN"));
    assert!(scrollbar_column(&next).contains(['▄', '▀']));
    press(&mut a, End);
    assert!(snapshot(&a, 120, 39).contains("live"));
    assert!(!snapshot(&a, 210, 49).contains('^'));
    press_char(&mut a, 'l');
    assert!(!snapshot(&a, 120, 39).contains('^'));
    for i in 0..50 {
        a.timeline_lines.push_back(format!("event-{i}").into());
    }
    assert!(snapshot(&a, 120, 39).contains('^'));
    press(&mut a, Home);
    assert!(snapshot(&a, 120, 39).contains("event-0"));
}

#[test]
fn queue_scrollbar_tracks_steps_below_the_phase_strip() {
    let mut a = fresh_app();
    a.focus = Focus::Queue;
    a.view_mut().selected[0] = true;
    assert!(!snapshot(&a, 120, 39).contains('^'));
    a.view_mut().select_enabled();
    let top = scrollbar_column(&snapshot(&a, 120, 39));
    assert!(top.starts_with("^█") && top.ends_with("▊v"), "{top}");
    press(&mut a, End);
    let bottom = scrollbar_column(&snapshot(&a, 120, 39));
    assert!(
        bottom.starts_with("^▊") && bottom.ends_with("█v"),
        "{bottom}"
    );
    a.view_mut().selected.fill(false);
    assert!(!snapshot(&a, 120, 39).contains('^'));
}

#[test]
fn scrolling_up_after_end_moves_immediately() {
    let mut a = fresh_app();
    press_char(&mut a, 't');
    let top = snapshot(&a, 80, 23);
    press(&mut a, End);
    let bottom = snapshot(&a, 80, 23);
    assert_ne!(top, bottom);
    press(&mut a, Up);
    assert_ne!(bottom, snapshot(&a, 80, 23));
    press(&mut a, Esc);
    a.view_mut().select_enabled();
    a.focus = Focus::Queue;
    snapshot(&a, 80, 23);
    press(&mut a, End);
    let end = snapshot(&a, 80, 23);
    press(&mut a, Up);
    assert_ne!(end, snapshot(&a, 80, 23));
}

#[test]
fn clear_redraw_and_quit() {
    let mut a = fresh_app();
    a.log_lines.push_back("a".into());
    a.timeline_lines.push_back("b".into());
    press_shift_char(&mut a, 'K');
    assert!(a.log_lines.is_empty() && a.timeline_lines.is_empty());
    press_shift_char(&mut a, 'R');
    assert!(a.force_redraw);
    press_char(&mut a, 'q');
    assert!(a.should_quit);
}
