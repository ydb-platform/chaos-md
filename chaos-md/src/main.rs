use anyhow::{bail, ensure, Context, Result};
use chaos_md::ansi::LogParser;
use chaos_md::app::{App, CheckDialog, CurrentEvent, Dialog, RunnerStatus};
use chaos_md::catalog::Scope;
use chaos_md::input::{self, KeyOutcome};
use chaos_md::queue::{Kind, Step};
use chaos_md::runner::{describe, spawn_step, RunnerEvent, Running};
use chaos_md::watcher::{self, TimelineLine, WatcherEvent};
use chaos_md::{state, theme as col, ui};
use chrono::Local;
use clap::Parser;
use crossterm::event::{Event, EventStream, KeyEventKind};
use crossterm::SynchronizedUpdate;
use futures::StreamExt;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::Terminal;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

enum CheckLine {
    Text(String),
    Done,
}
#[derive(Parser, Debug)]
#[command(name = "chaos-md", version, about = "Диспетчер хаос-тестов")]
struct Cli {
    #[arg(long)]
    root: Option<PathBuf>,
    /// План YAML вместо каталога.
    #[arg(long)]
    plan: Option<PathBuf>,
    /// Проверить план и показать очередь без запуска.
    #[arg(long, conflicts_with = "run")]
    validate: bool,
    /// Выполнить очередь без интерфейса.
    #[arg(long, alias = "headless")]
    run: bool,
    /// Номера гипотез плана или идентификаторы каталога через запятую.
    #[arg(long)]
    tests: Option<String>,
    /// Длительность каждой фазы в секундах.
    #[arg(short = 't', long, alias = "time")]
    time_test: Option<u32>,
    /// Пауза между тестами в секундах.
    #[arg(short = 'p', long, alias = "pause")]
    time_wait: Option<u32>,
    #[arg(long)]
    node: bool,
    #[arg(long)]
    dc: bool,
    /// Только показать очередь и аргументы команд, без сетевых вызовов.
    #[arg(short = 'd', long)]
    dry_run: bool,
}

fn project_root(explicit: Option<&Path>) -> Result<PathBuf> {
    if let Some(path) = explicit {
        return path
            .canonicalize()
            .with_context(|| format!("Корень проекта: {}", path.display()));
    }
    let cwd = std::env::current_dir()?;
    // cargo run из подкаталога Rust не меняет рабочий каталог процесса.
    if !cwd.join("catalog.tsv").exists()
        && cwd.ends_with("chaos-md")
        && cwd.join("Cargo.toml").is_file()
    {
        if let Some(parent) = cwd.parent().filter(|p| p.join("catalog.tsv").is_file()) {
            return Ok(parent.to_owned());
        }
    }
    Ok(cwd)
}

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();
    let root = project_root(cli.root.as_deref())?;
    let plan = cli
        .plan
        .as_ref()
        .map(|p| if p.exists() { p.clone() } else { root.join(p) });
    let mut app = App::new(root, plan.as_deref())?;
    let batch = cli.run || cli.validate;
    if !batch {
        if let Err(e) = state::load(&mut app, plan.is_some() || cli.tests.is_some()) {
            app.message = format!("Ошибка чтения отметок: {e}")
        }
    }
    app.force_dry = cli.dry_run;
    app.dry_run = cli.dry_run || !batch || cli.validate;
    let v = app.view_mut();
    // Старые команды с номерами не должны расширять воздействие с узла на весь ЦОД.
    let ids = cli
        .tests
        .as_deref()
        .map(|csv| csv.split(',').map(str::trim).collect::<Vec<_>>());
    let legacy = v.path.is_none()
        && ids.as_ref().map_or(batch && !cli.validate, |ids| {
            ids.iter().all(|id| id.bytes().all(|c| c.is_ascii_digit()))
        });
    if legacy {
        for t in &mut v.plan.tests {
            if matches!(t.entry.id.as_str(), "proc-freeze" | "proc-kill") {
                t.settings.scope = Some(vec![Scope::Node]);
            }
        }
        if batch {
            // В прежней очереди узел и ЦОД запускались в разных местах (06 и 11).
            if let Some(node) = v.plan.tests.iter_mut().find(|t| t.entry.id == "net-drop") {
                node.settings.scope = Some(vec![Scope::Node]);
                let mut dc = node.clone();
                dc.entry.legacy = "11".into();
                dc.settings.scope = Some(vec![Scope::Dc]);
                v.plan.tests.push(dc);
                v.selected.push(false);
            }
            v.plan
                .tests
                .sort_by_key(|t| t.entry.legacy.parse::<u8>().unwrap_or(u8::MAX));
        }
    }
    if let Some(ids) = ids {
        v.selected.fill(false);
        for &key in &ids {
            ensure!(!key.is_empty(), "Пустой идентификатор теста");
            // В каталоге остаётся одна строка даже при выборе обоих старых номеров.
            if v.path.is_none() && !(legacy && batch) && matches!(key, "06" | "11") {
                let pos = v
                    .plan
                    .tests
                    .iter()
                    .position(|t| t.entry.id == "net-drop")
                    .context("Нет сценария net-drop")?;
                let scopes = [("06", Scope::Node), ("11", Scope::Dc)]
                    .into_iter()
                    .filter_map(|(id, scope)| ids.contains(&id).then_some(scope))
                    .collect();
                v.plan.tests[pos].settings.scope = Some(scopes);
                v.selected[pos] = true;
                continue;
            }
            let pos = v
                .plan
                .tests
                .iter()
                .position(|t| {
                    if v.path.is_some() {
                        t.number == key
                    } else {
                        t.entry.id == key || t.entry.legacy == key
                    }
                })
                .with_context(|| format!("Неизвестный тест: {key}"))?;
            ensure!(v.plan.tests[pos].enabled, "Тест {key} отключён в плане");
            v.selected[pos] = true;
        }
    } else if batch {
        v.select_enabled();
        // Старый --headless без списка не должен включать новые отказы автоматически.
        if v.path.is_none() && !cli.validate {
            for (s, t) in v.selected.iter_mut().zip(&mut v.plan.tests) {
                *s = matches!(t.entry.legacy.parse::<u8>(), Ok(1..=12));
            }
        }
    }
    if let Some(t) = cli.time_test {
        ensure!(
            (1..=100000).contains(&t),
            "Допустимая длительность: 1..100000 с"
        );
        v.plan.defaults.node = t;
        v.plan.defaults.dc = t;
        for test in &mut v.plan.tests {
            test.settings.node = None;
            test.settings.dc = None
        }
    }
    if let Some(p) = cli.time_wait {
        ensure!(p <= 100000, "Пауза больше 100000 с");
        v.plan.defaults.pause_between_tests = p;
        for test in &mut v.plan.tests {
            test.settings.pause_between_tests = None
        }
    }
    if cli.node || cli.dc {
        let allowed = |s: &Scope| match s {
            Scope::Node => cli.node,
            Scope::Dc => cli.dc,
            Scope::DcAlt => false,
        };
        for (on, test) in v.selected.iter_mut().zip(&mut v.plan.tests) {
            let phases: Vec<_> = test
                .effective(&v.plan.defaults)
                .scope
                .into_iter()
                .filter(allowed)
                .filter(|s| test.entry.scopes.contains(s))
                .collect();
            if phases.is_empty() {
                *on = false
            } else {
                test.settings.scope = Some(phases)
            }
        }
        v.plan.defaults.scope.retain(allowed);
    }
    if batch {
        return run_headless(&app, cli.validate).await;
    }
    let mut terminal = ratatui::try_init()?;
    let result = event_loop(&mut terminal, &mut app).await;
    ratatui::restore();
    result?;
    state::save(&app)
}

enum Update {
    Terminal(Option<io::Result<Event>>),
    Timeline(TimelineLine),
    Process(Option<RunnerEvent>),
    Check(Option<CheckLine>),
}

async fn event_loop<B: ratatui::backend::Backend>(
    term: &mut Terminal<B>,
    app: &mut App,
) -> Result<()> {
    let mut log_parser = LogParser::new();
    let (wtx, mut wrx) = mpsc::unbounded_channel::<WatcherEvent>();
    let _watcher_handle = watcher::spawn(app.timeline_path.clone(), wtx)?;
    let mut running: Option<Running> = None;
    let mut rx = None;
    let mut check_rx = None;
    let mut events = EventStream::new();
    let mut tick = tokio::time::interval(Duration::from_millis(150));
    term.hide_cursor()?;
    loop {
        io::stdout().sync_update(|_| {
            if app.force_redraw {
                app.force_redraw = false;
                term.clear()?;
            }
            let area = term.draw(|f| ui::draw(f, app))?.area;
            // Некоторые терминалы подсвечивают строку даже у скрытого курсора.
            term.set_cursor_position((area.x, area.bottom().saturating_sub(1)))
        })??;
        if app.should_quit {
            return Ok(());
        }
        let update = tokio::select! {
            evt = events.next() => Update::Terminal(evt),
            Some(WatcherEvent::Line(tl)) = wrx.recv() => Update::Timeline(tl),
            evt = recv_runner(&mut rx) => Update::Process(evt),
            evt = recv_check(&mut check_rx) => Update::Check(evt),
            _ = tick.tick() => continue,
        };
        match update {
            Update::Terminal(evt) => match evt {
                Some(Ok(Event::Key(k))) if k.kind == KeyEventKind::Press => {
                    let size = term.size()?;
                    if size.width < 80 || size.height < 23 {
                        if k.code == crossterm::event::KeyCode::Char('q') && !app.is_running() {
                            app.should_quit = true
                        }
                        continue;
                    }
                    if input::on_key(app, k) == KeyOutcome::StartQueue {
                        app.log_lines.clear();
                        app.log_scroll = 0;
                        app.timeline_lines.clear();
                        app.timeline_scroll = 0;
                        app.queue_scroll = 0;
                        if app.dry_run {
                            for s in app.queue.clone() {
                                push_local_log(
                                    app,
                                    format!("{}  {}", describe(&s), s.args.join(" ")),
                                )
                            }
                            app.runner = RunnerStatus::Finished {
                                ok: true,
                                at: Instant::now(),
                            };
                        } else {
                            app.focus = chaos_md::app::Focus::Start;
                            launch(app, 0, &mut running, &mut rx, term)?;
                        }
                    }
                    if let Some(i) = app.pending_check.take() {
                        open_check_dialog(app, i, &mut check_rx)
                    }
                    if app.stop_requested
                        && app
                            .running_step()
                            .is_some_and(|(s, _)| s.kind != Kind::Teardown)
                    {
                        if let Some(r) = &mut running {
                            if let Err(e) = r.kill() {
                                app.message = format!("Не удалось остановить процесс: {e}")
                            }
                        }
                    }
                }
                None | Some(Err(_)) => {
                    if let Some(mut r) = running.take() {
                        let _ = r.kill();
                        if let Some(s) = app.running_step().and_then(|(s, _)| s.teardown()) {
                            execute(&app.repo_root, &s).await?;
                        }
                    }
                    bail!("Терминал недоступен")
                }
                _ => {}
            },
            Update::Timeline(tl) => push_timeline_event(app, tl),
            Update::Process(evt) => {
                let ok = matches!(evt, Some(RunnerEvent::Exited { ok: true, .. }));
                if evt.is_none_or(|e| handle_runner_event(app, &mut log_parser, e)) {
                    running = None;
                    rx = None;
                    if matches!(app.dialog, Some(Dialog::Stop | Dialog::Quit)) {
                        app.dialog = None
                    }
                    let idx = app.step_count().0 - 1;
                    app.current_event = None;
                    if app.stop_requested {
                        app.stop_requested = false;
                        if let Some(cleanup) = app.queue[idx].teardown() {
                            app.stop_teardown_running = true;
                            app.queue = vec![cleanup];
                            launch(app, 0, &mut running, &mut rx, term)?;
                        } else {
                            finish_stop(app, ok || app.queue[idx].kind == Kind::Pause)
                        }
                    } else if app.stop_teardown_running {
                        finish_stop(app, ok)
                    } else if ok && idx + 1 < app.queue.len() {
                        launch(app, idx + 1, &mut running, &mut rx, term)?
                    } else {
                        app.runner = RunnerStatus::Finished {
                            ok,
                            at: Instant::now(),
                        };
                        if !ok {
                            push_local_log(
                                app,
                                "Ошибка. Очередь остановлена, проверьте восстановление.".into(),
                            )
                        }
                    }
                }
            }
            Update::Check(evt) => match evt {
                Some(CheckLine::Text(line)) => {
                    if let Some(d) = &mut app.check_dialog {
                        d.lines.push(line)
                    }
                }
                _ => {
                    if let Some(d) = &mut app.check_dialog {
                        d.loading = false
                    }
                    check_rx = None
                }
            },
        }
    }
}
fn finish_stop(app: &mut App, ok: bool) {
    app.stop_teardown_running = false;
    app.runner = RunnerStatus::Idle;
    app.queue.clear();
    app.should_quit = app.quit_after_stop && ok;
    app.quit_after_stop = false;
    push_local_log(
        app,
        if ok {
            "Прогон остановлен"
        } else {
            "Не удалось снять воздействие!"
        }
        .into(),
    )
}
fn launch<B: ratatui::backend::Backend>(
    app: &mut App,
    idx: usize,
    running: &mut Option<Running>,
    rx: &mut Option<mpsc::UnboundedReceiver<RunnerEvent>>,
    term: &Terminal<B>,
) -> Result<()> {
    let size = term.size()?;
    let st = &app.queue[idx];
    let label = describe(st);
    let result = spawn_step(
        &app.repo_root,
        st,
        size.width.saturating_sub(65).max(25),
        size.height.saturating_sub(14).max(8),
    );
    push_local_log(app, label);
    match result {
        Ok((r, ch)) => {
            *running = Some(r);
            *rx = Some(ch);
            app.runner = RunnerStatus::Running {
                step_idx: idx,
                started_at: Instant::now(),
                started_wall: Local::now(),
            };
        }
        Err(e) => {
            app.stop_teardown_running = false;
            app.quit_after_stop = false;
            app.runner = RunnerStatus::Finished {
                ok: false,
                at: Instant::now(),
            };
            push_local_log(app, format!("Ошибка запуска: {e}"))
        }
    }
    Ok(())
}
async fn recv_runner(rx: &mut Option<mpsc::UnboundedReceiver<RunnerEvent>>) -> Option<RunnerEvent> {
    match rx {
        Some(r) => r.recv().await,
        None => std::future::pending::<Option<RunnerEvent>>().await,
    }
}

async fn recv_check(rx: &mut Option<mpsc::UnboundedReceiver<CheckLine>>) -> Option<CheckLine> {
    match rx {
        Some(r) => r.recv().await,
        None => std::future::pending::<Option<CheckLine>>().await,
    }
}

// =============================================================================
fn handle_runner_event(app: &mut App, parser: &mut LogParser, evt: RunnerEvent) -> bool {
    match evt {
        RunnerEvent::Bytes(b) => {
            let upd = parser.feed(&b);
            for line in upd.new_lines {
                push_log_line(app, line);
            }
            if let Some(ref cur) = upd.current_line {
                if cur.contains('⏱') && app.chaos_started_at.is_none() {
                    app.chaos_started_at = Some(Instant::now());
                }
            }
            app.log_current = upd.current_line;
            false
        }
        RunnerEvent::Exited { ok, code } => {
            push_local_log(
                app,
                format!(
                    "[exit code={}{}]",
                    code.map(|c| c.to_string()).unwrap_or_else(|| "?".into()),
                    if ok { "" } else { ", FAIL" },
                ),
            );
            *parser = LogParser::new();
            app.log_current = None;
            app.chaos_started_at = None;
            true
        }
    }
}

fn push_log_line(app: &mut App, line: Line<'static>) {
    if app.log_lines.len() >= app.log_max {
        app.log_lines.pop_front();
    }
    app.log_lines.push_back(line.into());
}

fn push_local_log(app: &mut App, text: String) {
    let line = Line::from(Span::styled(
        text,
        Style::default().fg(col::DIM).add_modifier(Modifier::ITALIC),
    ));
    push_log_line(app, line);
}

fn push_timeline_event(app: &mut App, tl: TimelineLine) {
    use ratatui::style::Color;
    let color = match tl.kind.as_str() {
        "CHAOS_START" => Color::Green,
        "CHAOS_END" => Color::Cyan,
        "CHAOS_CANCEL" => Color::Red,
        _ => Color::White,
    };
    let line = Line::from(vec![
        Span::raw(
            tl.started_wall
                .map(|d| d.format("%H:%M:%S ").to_string())
                .unwrap_or_else(|| "?? ".to_string()),
        ),
        Span::styled(
            format!("{:14}", tl.kind),
            Style::default().fg(color).add_modifier(Modifier::BOLD),
        ),
        Span::raw(" "),
        Span::raw(tl.details.clone()),
    ]);

    if app.timeline_lines.len() >= app.timeline_max {
        app.timeline_lines.pop_front();
    }
    app.timeline_lines.push_back(line.into());

    if tl.kind == "CHAOS_START" {
        let ev: CurrentEvent = tl.to_current_event();
        app.current_event = Some(ev);
    } else if tl.kind.starts_with("CHAOS_END") || tl.kind == "CHAOS_CANCEL" {
        app.current_event = None;
    }
}

// =============================================================================
// Check dialog
fn open_check_dialog(
    app: &mut App,
    test_idx: usize,
    check_rx: &mut Option<mpsc::UnboundedReceiver<CheckLine>>,
) {
    let entry = app.view().plan.tests[test_idx].entry.clone();
    app.check_dialog = Some(CheckDialog {
        title: format!("Проверка: {} {}", entry.id, entry.title),
        lines: Vec::new(),
        scroll: 0,
        loading: true,
    });

    let (tx, rx) = mpsc::unbounded_channel::<CheckLine>();
    *check_rx = Some(rx);

    let file = format!("./{}", entry.file);
    let root = app.repo_root.clone();

    tokio::task::spawn_blocking(move || {
        use std::process::{Command, Stdio};
        let out = Command::new("bash")
            .arg(&file)
            .arg("-C")
            .current_dir(&root)
            .env("TERM", "dumb")
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output();

        match out {
            Err(e) => {
                let _ = tx.send(CheckLine::Text(format!("Ошибка запуска: {e}")));
            }
            Ok(output) => {
                let combined =
                    [output.stdout, b"\n--- stderr ---\n".to_vec(), output.stderr].concat();
                for line in String::from_utf8_lossy(&combined).lines() {
                    if tx.send(CheckLine::Text(line.to_string())).is_err() {
                        return;
                    }
                }
            }
        }
        let _ = tx.send(CheckLine::Done);
    });
}

// =============================================================================
async fn execute(root: &Path, st: &Step) -> Result<()> {
    let (_running, mut rx) = spawn_step(root, st, 120, 30)?;
    while let Some(evt) = rx.recv().await {
        match evt {
            RunnerEvent::Bytes(bytes) => {
                let _ = io::stdout().write_all(&bytes);
            }
            RunnerEvent::Exited { ok, code } => {
                ensure!(ok, "{}: код {code:?}", st.label);
                return Ok(());
            }
        }
    }
    bail!("Потеряно соединение с процессом")
}
async fn run_headless(app: &App, validate: bool) -> Result<()> {
    let q = app.view().queue()?;
    println!(
        "{}. Тестов: {}, шагов: {}",
        app.view().plan.name,
        app.view().count(),
        q.len()
    );
    for (i, s) in q.iter().enumerate() {
        println!("{}. {}  {}", i + 1, describe(s), s.args.join(" "))
    }
    if validate && q.is_empty() {
        return Ok(());
    }
    app.preflight(&q)?;
    if validate || app.dry_run {
        return Ok(());
    }
    for st in &q {
        println!("=== {} ===", describe(st));
        let (mut child, mut rx) = spawn_step(&app.repo_root, st, 120, 30)?;
        loop {
            let evt = tokio::select! {
                _ = tokio::signal::ctrl_c(), if st.kind != Kind::Teardown => {
                    child.kill()?;
                    while let Some(e) = rx.recv().await {
                        if matches!(e, RunnerEvent::Exited { .. }) { break; }
                    }
                    if let Some(undo) = st.teardown() {
                        execute(&app.repo_root, &undo).await?;
                    }
                    bail!("Остановлено оператором")
                }
                evt = rx.recv() => evt,
            };
            match evt {
                Some(RunnerEvent::Bytes(bytes)) => {
                    let _ = io::stdout().write_all(&bytes);
                }
                Some(RunnerEvent::Exited { ok: true, .. }) => break,
                _ => bail!(
                    "{}: ошибка, очередь остановлена. Проверьте восстановление.",
                    st.label
                ),
            }
        }
    }
    Ok(())
}
