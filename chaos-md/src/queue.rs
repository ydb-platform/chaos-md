//! Общая очередь для терминального и пакетного запуска.
use crate::{catalog::Scope, plan::Plan};
use anyhow::{ensure, Context, Result};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Run,
    Teardown,
    Pause,
}

#[derive(Clone, Debug)]
pub struct Step {
    pub test_idx: usize,
    pub scenario: String,
    pub number: String,
    pub kind: Kind,
    pub seconds: u32,
    pub scope: Option<Scope>,
    /// Аргументы bash, включая относительный путь к скрипту. Паузы не передают команд.
    pub args: Vec<String>,
    pub stop_args: Vec<String>,
    pub label: String,
}

impl Step {
    pub fn teardown(&self) -> Option<Self> {
        if self.stop_args.is_empty() {
            return None;
        }
        Some(Self {
            kind: Kind::Teardown,
            args: self.stop_args.clone(),
            stop_args: Vec::new(),
            seconds: 0,
            label: format!("Снятие: {}", self.label),
            ..self.clone()
        })
    }

    fn pause(test_idx: usize, seconds: u32, label: &str) -> Self {
        Self {
            test_idx,
            scenario: String::new(),
            number: String::new(),
            kind: Kind::Pause,
            seconds,
            scope: None,
            args: Vec::new(),
            stop_args: Vec::new(),
            label: label.into(),
        }
    }
}

pub fn build(plan: &Plan, selected: &[bool]) -> Result<Vec<Step>> {
    ensure!(
        plan.tests.len() == selected.len(),
        "Выбор не соответствует плану"
    );
    let mut steps = Vec::new();
    let mut next_pause = None;
    for (test_idx, t) in plan.tests.iter().enumerate() {
        if !selected[test_idx] || !t.enabled {
            continue;
        }
        t.validate(&plan.defaults).with_context(|| t.label())?;
        let timing = t.effective(&plan.defaults);
        if let Some(pause) = next_pause.take() {
            steps.push(pause)
        }
        let phases = if t.entry.scopes.is_empty() {
            vec![None]
        } else {
            timing.scope.iter().copied().map(Some).collect()
        };
        for (i, scope) in phases.into_iter().enumerate() {
            if i > 0 && timing.pause_between_phases > 0 {
                steps.push(Step::pause(
                    test_idx,
                    timing.pause_between_phases,
                    "Пауза между фазами",
                ));
            }
            let duration = if scope == Some(Scope::Node) {
                timing.node
            } else {
                timing.dc
            };
            let mut args = vec![format!("./{}", t.entry.file)];
            if let Some(scope) = scope {
                args.push(scope.flag().into())
            }
            args.extend(t.args()?);
            let mut stop_args = args.clone();
            stop_args.push("-D".into());
            args.extend(["-t".into(), duration.to_string()]);
            if t.entry.nemesis == "blade" {
                args.extend(["-T".into(), duration.to_string()])
            }
            let step = Step {
                test_idx,
                scenario: t.entry.id.clone(),
                number: t.number.clone(),
                kind: Kind::Run,
                seconds: duration
                    .checked_mul(t.repetitions)
                    .context("Слишком большая длительность")?,
                scope,
                args,
                stop_args,
                label: t.label(),
            };
            // Перед переходом к следующей фазе снять только своё воздействие.
            // Сетевые сценарии сами выполняют teardown внутри окна.
            let cleanup = if t.entry.nemesis == "blade" {
                step.teardown()
            } else {
                None
            };
            steps.push(step);
            steps.extend(cleanup);
        }
        if timing.pause_between_tests > 0 {
            next_pause = Some(Step::pause(
                test_idx,
                timing.pause_between_tests,
                "Пауза между тестами",
            ));
        }
    }
    Ok(steps)
}
