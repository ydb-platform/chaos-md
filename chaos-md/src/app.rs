use crate::{
    catalog::{Catalog, Scope},
    plan::{Plan, Test},
    queue::{self, Step},
};
use anyhow::{ensure, Context, Result};
use chrono::{DateTime, Local};
use ratatui::text::Line;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::time::Instant;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Focus {
    Tests,
    Params,
    Start,
    Log,
    Queue,
    Timeline,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Row {
    Group(String),
    Test(usize),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Dialog {
    Help,
    Settings,
    Description,
    Plans,
    Start,
    Stop,
    Quit,
    Edit,
}

pub struct FieldEdit {
    pub text: String,
    pub cursor: usize,
    pub pristine: bool,
}
pub struct Draft {
    pub test: Test,
    pub row: usize,
}

pub struct View {
    pub path: Option<PathBuf>,
    pub plan: Plan,
    pub selected: Vec<bool>,
    pub cursor: usize,
    pub folded: HashSet<String>,
}
impl View {
    pub fn new(path: Option<PathBuf>, plan: Plan) -> Self {
        let len = plan.tests.len();
        let cursor = usize::from(path.is_none() && len > 0);
        Self {
            path,
            plan,
            selected: vec![false; len],
            cursor,
            folded: HashSet::new(),
        }
    }
    pub fn rows(&self) -> Vec<Row> {
        let mut rows = vec![];
        let mut prev = None;
        for (i, t) in self.plan.tests.iter().enumerate() {
            if self.path.is_none() {
                let g = &t.entry.group;
                if prev != Some(g) {
                    rows.push(Row::Group(g.clone()));
                    prev = Some(g)
                }
                if self.folded.contains(g) {
                    continue;
                }
            }
            rows.push(Row::Test(i));
        }
        rows
    }
    pub fn index(&self) -> Option<usize> {
        match self.rows().get(self.cursor) {
            Some(Row::Test(i)) => Some(*i),
            _ => None,
        }
    }
    pub fn key(&self) -> String {
        self.path
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default()
    }
    pub fn count(&self) -> usize {
        self.selected.iter().filter(|v| **v).count()
    }
    pub fn queue(&self) -> Result<Vec<Step>> {
        queue::build(&self.plan, &self.selected)
    }
}

#[derive(Debug, Clone)]
pub enum RunnerStatus {
    Idle,
    /// step_idx — индекс в queue; started_at — когда начался текущий шаг.
    Running {
        step_idx: usize,
        started_at: Instant,
        started_wall: DateTime<Local>,
    },
    /// Результат отображается до следующего действия.
    Finished {
        ok: bool,
        at: Instant,
    },
}

#[derive(Debug, Default, Clone)]
pub struct CurrentEvent {
    pub kind: String, // "CHAOS_START"
    pub started_wall: Option<DateTime<Local>>,
    pub raw_details: String, // "net delay  scope=dc  hosts=4  delay=50ms  timeout=600s"
    pub timeout_s: Option<u32>, // спарсенный timeout=
    pub scope: Option<String>,
    pub hosts: Option<u32>,
}

/// Состояние диалогового окна Check (-C).
pub struct CheckDialog {
    pub title: String,
    pub lines: Vec<String>,
    pub scroll: usize, // визуальные строки (после wrap), 0 = top
    pub loading: bool,
}

// Записи не меняются после добавления. Повторно считаем переносы только при смене ширины.
pub struct LogLine {
    pub text: Line<'static>,
    pub(crate) wrapped: std::cell::Cell<(u16, usize)>,
}

impl<T: Into<Line<'static>>> From<T> for LogLine {
    fn from(text: T) -> Self {
        Self {
            text: text.into(),
            wrapped: Default::default(),
        }
    }
}

/// Число видимых строк зависит от размера терминала и переноса текста.
#[derive(Default)]
pub struct Viewport {
    pub dialog_max: std::cell::Cell<usize>,
    pub queue_max: std::cell::Cell<usize>,
    pub log_max: std::cell::Cell<usize>,
}

pub struct App {
    pub viewport: Viewport,
    pub repo_root: PathBuf,
    pub timeline_path: PathBuf,
    pub views: Vec<View>,
    pub active: usize,
    pub last_plan: usize,
    pub focus: Focus,
    pub param: usize,
    pub scope_column: usize,
    pub dialog: Option<Dialog>,
    pub draft: Option<Draft>,
    pub edit: Option<FieldEdit>,
    pub picker: usize,
    pub scroll: usize,
    pub yes: bool,
    pub message: String,
    pub queue_scroll: usize,
    pub env_config: HashMap<String, String>,
    pub force_redraw: bool,
    pub stop_teardown_running: bool,
    pub stop_requested: bool,
    pub quit_after_stop: bool,
    pub should_quit: bool,
    pub dry_run: bool,
    pub force_dry: bool,
    pub check_dialog: Option<CheckDialog>,
    pub pending_check: Option<usize>,
    pub runner: RunnerStatus,
    pub queue: Vec<Step>,
    pub log_lines: VecDeque<LogLine>,
    pub log_current: Option<String>,
    pub log_scroll: usize,
    pub log_max: usize,
    pub timeline_lines: VecDeque<LogLine>,
    pub timeline_scroll: usize,
    pub timeline_max: usize,
    pub current_event: Option<CurrentEvent>,
    pub chaos_started_at: Option<Instant>,
}

impl App {
    pub fn new(root: PathBuf, explicit: Option<&Path>) -> Result<Self> {
        let catalog = Catalog::load(&root)?;
        let env_config = parse_env_sh(&root.join("env.sh"));
        let mut base = Plan::catalog(&catalog);
        if let Some(t) = env_config
            .get("DEFAULT_CHAOS_TIMEOUT")
            .and_then(|v| v.parse().ok())
            .filter(|v| (1..=100000).contains(v))
        {
            base.defaults.node = t;
            base.defaults.dc = t;
        }
        let settings = base.defaults.clone();
        let mut views = vec![View::new(None, base)];
        let mut paths = Vec::new();
        let folder = root.join("plans");
        if folder.is_dir() {
            for f in std::fs::read_dir(folder)? {
                let path = f?.path();
                if matches!(
                    path.extension().and_then(|s| s.to_str()),
                    Some("yaml" | "yml")
                ) {
                    paths.push(path)
                }
            }
        }
        let explicit = explicit
            .map(|p| {
                p.canonicalize()
                    .with_context(|| format!("План {}", p.display()))
            })
            .transpose()?;
        if let Some(p) = &explicit {
            paths.push(p.clone())
        }
        paths.sort();
        paths.dedup();
        let mut active = 0;
        let mut warnings = VecDeque::new();
        for p in paths {
            let requested = Some(&p) == explicit.as_ref();
            match Plan::load_with_defaults(&p, &catalog, settings.clone()) {
                Ok(plan) => {
                    if requested {
                        active = views.len()
                    }
                    views.push(View::new(Some(p), plan))
                }
                Err(e) if requested => return Err(e).with_context(|| p.display().to_string()),
                Err(e) => warnings
                    .push_back(Line::raw(format!("План {} недоступен: {e:#}", p.display())).into()),
            }
        }
        let hosts = env_config
            .get("CHAOS_STORAGE_ROLLING_HOSTS")
            .map_or(0, |s| s.split_whitespace().count());
        if hosts >= 2 {
            for v in &mut views {
                for t in &mut v.plan.tests {
                    if t.entry.id == "storage-rolling-restart" {
                        t.repetitions = hosts as u32
                    }
                }
            }
        }
        let mut app = Self {
            viewport: Viewport::default(),
            timeline_path: root.join("logs/timeline.log"),
            repo_root: root,
            env_config,
            views,
            active,
            last_plan: active.max(1),
            focus: Focus::Tests,
            param: 0,
            scope_column: 0,
            dialog: None,
            draft: None,
            edit: None,
            picker: 0,
            scroll: 0,
            yes: false,
            message: String::new(),
            queue_scroll: 0,
            force_redraw: false,
            stop_teardown_running: false,
            stop_requested: false,
            quit_after_stop: false,
            should_quit: false,
            dry_run: true,
            force_dry: false,
            check_dialog: None,
            pending_check: None,
            runner: RunnerStatus::Idle,
            queue: vec![],
            log_lines: warnings,
            log_current: None,
            log_scroll: 0,
            log_max: 10000,
            timeline_lines: VecDeque::new(),
            timeline_scroll: 0,
            timeline_max: 5000,
            current_event: None,
            chaos_started_at: None,
        };
        if explicit.is_some() {
            app.view_mut().select_enabled();
        }
        Ok(app)
    }
    pub fn view(&self) -> &View {
        &self.views[self.active]
    }
    pub fn view_mut(&mut self) -> &mut View {
        &mut self.views[self.active]
    }
    pub fn change_view(&mut self, i: usize) {
        if self.is_running() {
            return;
        }
        if i >= self.views.len() {
            self.message = "Нет доступных планов".into();
            return;
        }
        self.active = i;
        if i > 0 {
            self.last_plan = i
        }
        self.focus = Focus::Tests;
        self.queue_scroll = 0;
        self.queue.clear();
        self.runner = RunnerStatus::Idle;
    }
    pub fn current(&self) -> Option<&Test> {
        self.view().index().map(|i| &self.view().plan.tests[i])
    }
    pub fn stand(&self) -> String {
        let hosts = self
            .env("CLUSTER_HOSTS")
            .split_whitespace()
            .collect::<Vec<_>>();
        let name = [
            self.env("STAND_NAME"),
            hosts.first().copied().unwrap_or_default(),
            self.env("SINGLE_HOST"),
        ]
        .into_iter()
        .map(str::trim)
        .find(|s| !s.is_empty())
        .unwrap_or("Стенд не указан");
        if hosts.is_empty() {
            name.into()
        } else {
            format!("{name} (узлов: {})", hosts.len())
        }
    }
    pub fn env(&self, key: &str) -> &str {
        self.env_config
            .get(key)
            .map(|s| s.as_str())
            .unwrap_or_default()
    }
    pub fn open(&mut self, d: Dialog) {
        self.dialog = Some(d);
        self.yes = false;
        self.scroll = 0;
    }
    pub fn step_count(&self) -> (usize, usize) {
        match self.runner {
            RunnerStatus::Running { step_idx, .. } => (step_idx + 1, self.queue.len()),
            _ => (0, self.queue.len()),
        }
    }
    pub fn is_running(&self) -> bool {
        matches!(self.runner, RunnerStatus::Running { .. })
    }
    pub fn running_step(&self) -> Option<(&Step, Instant)> {
        if let RunnerStatus::Running {
            step_idx,
            started_at,
            ..
        } = self.runner
        {
            self.queue.get(step_idx).map(|s| (s, started_at))
        } else {
            None
        }
    }
    pub fn preflight(&self, queue: &[Step]) -> Result<()> {
        ensure!(!queue.is_empty(), "Нет фаз для запуска");
        if !self.dry_run {
            ensure!(self.repo_root.join("env.sh").is_file(), "Нет env.sh")
        }
        for st in queue {
            let e = &self.view().plan.tests[st.test_idx].entry;
            ensure!(
                self.repo_root.join(&e.file).is_file(),
                "Нет скрипта {}",
                e.file
            );
            if self.dry_run {
                continue;
            }
            if e.id == "rolling-upgrade" {
                let path = match self.env("ROLLING_UPGRADE_DIST") {
                    "" => "dist/ydbd-package.tar.xz",
                    path => path,
                };
                ensure!(
                    self.repo_root.join(path).is_file(),
                    "Обновление YDB: нет архива {path}"
                );
            }
            let keys: &[&str] = match e.id.as_str() {
                "dc-partition" => &["CHAOS_DC_PARTITION_HOOK"],
                "disk-replace-smaller" => &["CHAOS_SMALL_DISK_HOOK"],
                "storage-rolling-restart" => {
                    &["CHAOS_STORAGE_ROLLING_HOSTS", "CHAOS_STORAGE_HEALTH_HOOK"]
                }
                _ => &[],
            };
            for &k in keys {
                let value = self.env(k);
                ensure!(!value.is_empty(), "{}: не задано {k}", e.id);
                if k == "CHAOS_STORAGE_ROLLING_HOSTS" {
                    ensure!(
                        value.split_whitespace().count() >= 2,
                        "Нужны два узла для последовательного перезапуска"
                    )
                } else if value == "builtin" {
                    let required: &[&str] = match k {
                        "CHAOS_SMALL_DISK_HOOK" => &[
                            "CHAOS_SMALL_DISK_DEVICE",
                            "CHAOS_SMALL_DISK_PARTUUID",
                            "CHAOS_ORIGINAL_DISK_PARTUUID",
                        ],
                        "CHAOS_DC_PARTITION_HOOK" => {
                            &["DC_HOSTS", "DC_ALT_HOSTS", "CHAOS_DC_THIRD_HOST"]
                        }
                        "CHAOS_STORAGE_HEALTH_HOOK" => &["DC_HOSTS", "DC_ALT_HOSTS"],
                        _ => unreachable!(),
                    };
                    for key in required {
                        ensure!(!self.env(key).is_empty(), "{}: не задано {key}", e.id);
                    }
                } else {
                    ensure!(value.starts_with('/'), "Для {k} нужен абсолютный путь")
                }
            }
        }
        Ok(())
    }
}
impl View {
    pub fn select_enabled(&mut self) {
        self.selected = self.plan.tests.iter().map(|t| t.enabled).collect()
    }
}
pub fn scope_name(scope: Scope) -> &'static str {
    match scope {
        Scope::Node => "Узел",
        Scope::Dc => "ЦОД",
        Scope::DcAlt => "ЦОД 2",
    }
}
pub fn duration(s: u64) -> String {
    format!("{:02}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60)
}
/// Читает env.sh и возвращает map KEY → value.
/// Поддерживает простые присвоения и bash-массивы (join через пробел).
pub fn parse_env_sh(path: &Path) -> HashMap<String, String> {
    let mut map = HashMap::new();
    let Ok(text) = std::fs::read_to_string(path) else {
        return map;
    };

    let mut iter = text.lines().peekable();
    while let Some(line) = iter.next() {
        let trimmed = line.trim();
        // Пропускаем комментарии, пустые строки и команды
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }

        // Убираем необязательный префикс export
        let trimmed = trimmed.strip_prefix("export ").unwrap_or(trimmed);

        let Some(eq_pos) = trimmed.find('=') else {
            continue;
        };
        let key = trimmed[..eq_pos].trim().to_string();
        if key.contains(' ') || key.is_empty() {
            continue;
        }
        let val_part = trimmed[eq_pos + 1..].trim();
        if key.contains("TOKEN") || key.contains("PASSWORD") || key.contains("SECRET") {
            continue;
        }

        // Массив: KEY=( или KEY=(item...
        if val_part.starts_with('(') {
            let mut items: Vec<String> = Vec::new();
            let first_line = val_part.trim_start_matches('(');
            let done = collect_array_items(first_line, &mut items);
            if !done {
                for cont in iter.by_ref() {
                    let done = collect_array_items(cont.trim(), &mut items);
                    if done {
                        break;
                    }
                }
            }
            map.insert(key, items.join(" "));
            continue;
        }

        // Простое значение (возможно в кавычках)
        let value = strip_quotes(val_part.split(" #").next().unwrap_or("").trim())
            .trim()
            .to_string();
        map.insert(key, value);
    }
    map
}

fn collect_array_items(s: &str, items: &mut Vec<String>) -> bool {
    let s = s.split('#').next().unwrap_or("").trim();
    // Есть закрывающая скобка?
    let (body, done) = if let Some(pos) = s.find(')') {
        (&s[..pos], true)
    } else {
        (s, false)
    };
    for token in body.split_whitespace() {
        let t = token.trim_matches(|c| c == '"' || c == '\'');
        if !t.is_empty() && !t.starts_with('#') {
            items.push(t.to_string());
        }
    }
    done
}

fn strip_quotes(s: &str) -> &str {
    if s.len() < 2 {
        return s;
    }
    if (s.starts_with('"') && s.ends_with('"')) || (s.starts_with('\'') && s.ends_with('\'')) {
        &s[1..s.len() - 1]
    } else {
        s
    }
}
