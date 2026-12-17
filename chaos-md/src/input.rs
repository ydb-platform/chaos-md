use crate::{
    app::*,
    catalog::Scope,
    plan::{Overrides, Settings},
};
use crossterm::event::{KeyCode as K, KeyEvent, KeyModifiers};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyOutcome {
    Nothing,
    StartQueue,
}

pub fn on_key(a: &mut App, key: KeyEvent) -> KeyOutcome {
    use KeyOutcome::*;
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    let k = match key.code {
        K::Char('c') if ctrl => K::Char('q'),
        K::Char('r') if ctrl => K::Char('R'),
        K::Char(c) => K::Char(match c.to_ascii_lowercase() {
            'р' => 'h',
            'е' => 't',
            'ш' => 'i',
            'м' => 'v',
            'з' => 'p',
            'у' => 'e',
            'ы' => 's',
            'й' => 'q',
            'с' => 'c',
            'д' => 'l',
            'к' => 'r',
            'К' => 'R',
            'Л' => 'K',
            'k' | 'r' => c,
            other => other,
        }),
        other => other,
    };
    let delta = match k {
        K::Up => -1,
        K::Down => 1,
        K::PageUp => -8,
        K::PageDown => 8,
        K::Home => -1000000,
        K::End => 1000000,
        _ => 0,
    };
    let accept = matches!(k, K::Enter | K::Char(' '));
    a.message.clear();
    if let Some(d) = &mut a.check_dialog {
        if matches!(k, K::Esc | K::Char('c' | 'q')) {
            a.check_dialog = None
        } else {
            d.scroll = d
                .scroll
                .min(a.viewport.dialog_max.get())
                .saturating_add_signed(delta)
                .min(a.viewport.dialog_max.get())
        }
        return Nothing;
    }
    use Dialog::*;
    if let Some(d @ (Start | Stop | Quit)) = a.dialog {
        match k {
            K::Esc | K::Char('n') => a.dialog = None,
            K::Left | K::Right | K::Tab | K::BackTab => a.yes = !a.yes,
            K::Enter | K::Char(' ') => {
                a.dialog = None;
                if a.yes {
                    if d == Start {
                        match a.view().queue().and_then(|q| {
                            a.preflight(&q)?;
                            Ok(q)
                        }) {
                            Ok(q) => {
                                a.queue = q;
                                return StartQueue;
                            }
                            Err(e) => a.message = format!("{e:#}"),
                        }
                    } else {
                        a.quit_after_stop = d == Quit;
                        a.stop_requested = true
                    }
                }
            }
            _ => {}
        }
        return Nothing;
    }
    if a.dialog == Some(Plans) {
        if k == K::Esc {
            a.dialog = None
        } else if accept {
            a.change_view(a.picker);
            a.dialog = None
        } else {
            a.picker = a
                .picker
                .saturating_add_signed(delta)
                .clamp(1, a.views.len() - 1)
        }
        return Nothing;
    }
    if a.dialog != Some(Edit) {
        let info = match k {
            K::Char('h' | '?') => Some(Help),
            K::Char('i') => Some(Settings),
            K::Char('t') if a.focus == Focus::Tests && a.current().is_some() => Some(Description),
            _ => None,
        };
        if let Some(d) = info {
            if a.dialog == Some(d) {
                a.dialog = None
            } else {
                a.open(d)
            }
            return Nothing;
        }
        if a.dialog.is_some() {
            if k == K::Esc {
                a.dialog = None
            } else {
                a.scroll = a
                    .scroll
                    .min(a.viewport.dialog_max.get())
                    .saturating_add_signed(delta)
                    .min(a.viewport.dialog_max.get())
            }
            return Nothing;
        }
    }
    if a.edit.is_some() {
        edit_key(a, k);
        return Nothing;
    }
    if a.dialog == Some(Edit) {
        let draft = a.draft.as_mut().unwrap();
        let last = 5 + draft.test.param_options().len();
        let row = draft.row;
        if k == K::Esc {
            a.dialog = None;
            a.draft = None
        } else if k == K::Char('r') {
            draft.test.settings = Overrides::default();
            draft.test.params.clear()
        } else if row == last && accept {
            if let Err(e) = draft.test.validate(&a.views[a.active].plan.defaults) {
                a.message = e.to_string();
                return Nothing;
            }
            let i = a.view().index().unwrap();
            let draft = a.draft.take().unwrap();
            a.view_mut().plan.tests[i] = draft.test;
            a.dialog = None;
        } else if row == 0 && (accept || matches!(k, K::Left | K::Right)) {
            let t = &mut draft.test;
            let mut opts = vec![None];
            for &s in &t.entry.scopes {
                opts.push(Some(vec![s]))
            }
            if t.entry.scopes.contains(&Scope::Node) && t.entry.scopes.contains(&Scope::Dc) {
                opts.extend([
                    Some(vec![Scope::Node, Scope::Dc]),
                    Some(vec![Scope::Dc, Scope::Node]),
                ])
            }
            let pos = opts
                .iter()
                .position(|v| v == &t.settings.scope)
                .unwrap_or_default();
            let n = if k == K::Left { opts.len() - 1 } else { 1 };
            t.settings.scope = opts[(pos + n) % opts.len()].clone();
        } else if row > 0 && row < last && (accept || matches!(k, K::Char('0'..='9'))) {
            begin_edit(a, k)
        } else {
            let d = match k {
                K::Tab => 1,
                K::BackTab => -1,
                _ => delta,
            };
            draft.row = row.saturating_add_signed(d).min(last)
        }
        return Nothing;
    }
    let locked = a.is_running();
    if !locked && matches!(a.runner, RunnerStatus::Finished { .. }) {
        a.runner = RunnerStatus::Idle
    }
    let tests = a.focus == Focus::Tests;
    match k {
        K::Char('q') if !locked => a.should_quit = true,
        K::Char('q') if !a.stop_teardown_running && !a.stop_requested => a.open(Quit),
        K::Char('l') => {
            a.focus = if a.focus == Focus::Timeline {
                Focus::Log
            } else {
                Focus::Timeline
            }
        }
        K::Char('K') => {
            a.log_lines.clear();
            a.timeline_lines.clear();
            a.log_scroll = 0;
            a.timeline_scroll = 0
        }
        K::Char('R') => a.force_redraw = true,
        K::Char('c') if tests && a.dry_run => {
            a.message = "Для проверки по SSH нужно отключить пробный прогон".into()
        }
        K::Char('c') if tests && !locked => {
            if let Some(i) = a.view().index() {
                a.pending_check = Some(i)
            }
        }
        K::Char('v') if !locked => a.change_view(if a.active == 0 { a.last_plan } else { 0 }),
        K::Char('p') if !locked => {
            if a.views.len() > 1 {
                a.picker = a.last_plan;
                a.open(Plans)
            } else {
                a.message = "Нет доступных планов".into()
            }
        }
        K::Char('e') if tests && !locked => {
            if let Some(t) = a.current() {
                a.draft = Some(Draft {
                    test: t.clone(),
                    row: 0,
                });
                a.open(Edit)
            }
        }
        K::Char('s') | K::Enter | K::Char(' ') if a.focus == Focus::Start || k == K::Char('s') => {
            if locked {
                if !a.stop_teardown_running && !a.stop_requested {
                    a.open(Stop)
                }
            } else {
                match a.view().queue().and_then(|q| a.preflight(&q)) {
                    Ok(()) => a.open(Start),
                    Err(e) => a.message = format!("{e:#}"),
                }
            }
        }
        K::Tab | K::BackTab => {
            let order = [
                Focus::Tests,
                Focus::Params,
                Focus::Start,
                Focus::Log,
                Focus::Queue,
                Focus::Timeline,
            ];
            let jump = if k == K::Tab { 1 } else { order.len() - 1 };
            let mut n = order.iter().position(|x| *x == a.focus).unwrap();
            loop {
                n = (n + jump) % order.len();
                if !(locked && order[n] == Focus::Params) {
                    break;
                }
            }
            a.focus = order[n];
            if a.focus == Focus::Params {
                a.param = if jump == 1 { a.scope_column } else { 6 }
            }
        }
        K::Down if tests && a.view().cursor + 1 == a.view().rows().len() => {
            a.focus = if locked { Focus::Start } else { Focus::Params };
            a.param = a.scope_column;
        }
        K::Up if a.focus == Focus::Start && !locked => {
            a.focus = Focus::Params;
            a.param = 6;
        }
        K::Up
            if (a.focus == Focus::Params && a.param < 2) || (a.focus == Focus::Start && locked) =>
        {
            a.focus = Focus::Tests;
            a.view_mut().cursor = a.view().rows().len() - 1;
        }
        K::Down if a.focus == Focus::Params && a.param == 6 => a.focus = Focus::Start,
        _ if tests => {
            let v = a.view_mut();
            let rows = v.rows();
            match &rows[v.cursor] {
                Row::Group(g) if accept || matches!(k, K::Left | K::Right) => {
                    if k == K::Left || accept && !v.folded.contains(g) {
                        v.folded.insert(g.clone());
                    } else if !v.folded.remove(g) {
                        v.cursor += 1
                    }
                }
                Row::Test(i) if accept && !locked && v.plan.tests[*i].enabled => {
                    v.selected[*i] = !v.selected[*i]
                }
                Row::Test(_) if k == K::Left && v.path.is_none() => {
                    v.cursor = rows[..v.cursor]
                        .iter()
                        .rposition(|r| matches!(r, Row::Group(_)))
                        .unwrap_or(0)
                }
                _ => v.cursor = v.cursor.saturating_add_signed(delta).min(rows.len() - 1),
            }
        }
        _ if a.focus == Focus::Params && !locked => {
            if (2..=5).contains(&a.param) && (accept || matches!(k, K::Char('0'..='9'))) {
                begin_edit(a, k)
            } else if accept && a.param < 2 {
                let scope = if a.param == 0 { Scope::Node } else { Scope::Dc };
                let list = &mut a.view_mut().plan.defaults.scope;
                if list.contains(&scope) {
                    list.retain(|s| *s != scope)
                } else {
                    list.push(scope)
                }
            } else if accept && a.param == 6 && !a.force_dry {
                a.dry_run = !a.dry_run
            } else if a.param < 2 && matches!(k, K::Left | K::Right) {
                a.scope_column = usize::from(k == K::Right);
                a.param = a.scope_column;
            } else {
                move_param(a, delta)
            }
        }
        _ if a.focus == Focus::Queue => {
            let max = a.viewport.queue_max.get();
            a.queue_scroll = a
                .queue_scroll
                .min(max)
                .saturating_add_signed(delta)
                .min(max);
        }
        _ if matches!(a.focus, Focus::Log | Focus::Timeline) => {
            let max = a.viewport.log_max.get();
            let scroll = if a.focus == Focus::Log {
                &mut a.log_scroll
            } else {
                &mut a.timeline_scroll
            };
            *scroll = (*scroll).min(max).saturating_add_signed(-delta).min(max);
        }
        _ => {}
    }
    Nothing
}

// У двух флагов одна строка. При возврате с поля времени сохраняем столбец.
fn move_param(a: &mut App, delta: isize) {
    let row = a
        .param
        .saturating_sub(1)
        .saturating_add_signed(delta)
        .min(5);
    a.param = if row == 0 { a.scope_column } else { row + 1 };
}

pub const TIMES: [&str; 4] = ["Узел", "ЦОД", "Между фазами", "Между тестами"];
pub fn values(s: &Settings) -> [u32; 4] {
    [s.node, s.dc, s.pause_between_phases, s.pause_between_tests]
}
pub fn draft_value(d: &Draft, row: usize) -> String {
    let o = &d.test.settings;
    match row {
        0 => o.scope.as_ref().map(|v| {
            v.iter()
                .map(|s| scope_name(*s))
                .collect::<Vec<_>>()
                .join(", ")
        }),
        1..=4 => [o.node, o.dc, o.pause_between_phases, o.pause_between_tests][row - 1]
            .map(|n| n.to_string()),
        _ => d
            .test
            .params
            .get(d.test.param_options()[row - 5].0)
            .cloned(),
    }
    .unwrap_or_default()
}
fn begin_edit(a: &mut App, k: K) {
    let text = if let Some(d) = &a.draft {
        draft_value(d, d.row)
    } else {
        values(&a.view().plan.defaults)[a.param - 2].to_string()
    };
    a.edit = Some(FieldEdit {
        cursor: text.len(),
        text,
        pristine: true,
    });
    if matches!(k, K::Char('0'..='9')) {
        edit_key(a, k)
    }
}
fn edit_key(a: &mut App, k: K) {
    let edit = a.edit.as_mut().unwrap();
    let numeric = a.draft.as_ref().is_none_or(|d| d.row <= 4);
    match k {
        K::Esc => a.edit = None,
        K::Enter | K::Tab | K::BackTab | K::Up | K::Down => {
            let input = edit.text.clone();
            if let Err(e) = commit(a, &input) {
                a.message = e.to_string();
                return;
            }
            a.edit = None;
            if k != K::Enter {
                let delta = if matches!(k, K::Tab | K::Down) { 1 } else { -1 };
                if let Some(d) = &mut a.draft {
                    d.row = d
                        .row
                        .saturating_add_signed(delta)
                        .min(5 + d.test.param_options().len())
                } else {
                    move_param(a, delta)
                }
            }
        }
        K::Left | K::Right | K::Home | K::End => {
            edit.pristine = false;
            edit.cursor = match k {
                K::Left => edit.cursor.saturating_sub(1),
                K::Home => 0,
                K::Right => (edit.cursor + 1).min(edit.text.len()),
                _ => edit.text.len(),
            }
        }
        K::Backspace | K::Delete | K::Char(_) => {
            if let K::Char(c) = k {
                if !c.is_ascii_digit() && (numeric || !c.is_ascii_alphabetic()) {
                    return;
                }
            }
            if edit.pristine {
                edit.text.clear();
                edit.cursor = 0;
                edit.pristine = false
            }
            match k {
                K::Char(c) if edit.text.len() < 16 => {
                    edit.text.insert(edit.cursor, c);
                    edit.cursor += 1
                }
                K::Backspace if edit.cursor > 0 => {
                    edit.cursor -= 1;
                    edit.text.remove(edit.cursor);
                }
                K::Delete if edit.cursor < edit.text.len() => {
                    edit.text.remove(edit.cursor);
                }
                _ => {}
            }
        }
        _ => {}
    }
}
fn commit(a: &mut App, value: &str) -> anyhow::Result<()> {
    if let Some(d) = &mut a.draft {
        let mut t = d.test.clone();
        if d.row <= 4 {
            let n = if value.is_empty() {
                None
            } else {
                Some(seconds(value, d.row - 1)?)
            };
            let o = &mut t.settings;
            match d.row {
                1 => o.node = n,
                2 => o.dc = n,
                3 => o.pause_between_phases = n,
                _ => o.pause_between_tests = n,
            }
        } else {
            let key = t.param_options()[d.row - 5].0;
            if value.is_empty() {
                t.params.remove(key);
            } else {
                t.params.insert(key.into(), value.into());
            }
            t.args()?;
        }
        d.test = t
    } else {
        let n = seconds(value, a.param - 2)?;
        let field = a.param;
        let s = &mut a.view_mut().plan.defaults;
        match field {
            2 => s.node = n,
            3 => s.dc = n,
            4 => s.pause_between_phases = n,
            _ => s.pause_between_tests = n,
        }
    }
    Ok(())
}
fn seconds(s: &str, row: usize) -> anyhow::Result<u32> {
    let min = u32::from(row < 2);
    s.parse()
        .ok()
        .filter(|n| (min..=100000).contains(n))
        .ok_or_else(|| anyhow::anyhow!("Допустимо: {min}..100000 с"))
}
