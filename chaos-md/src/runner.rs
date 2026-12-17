//! Каждый процесс получает отдельный PTY. Аргументы передаются без интерпретации оболочкой.
use crate::queue::{Kind, Step};
use anyhow::{ensure, Result};
use portable_pty::{native_pty_system, CommandBuilder, PtySize};
use std::{io::Read, path::Path};
use tokio::sync::mpsc;

pub enum RunnerEvent {
    Bytes(Vec<u8>),
    Exited { ok: bool, code: Option<i32> },
}
pub struct Running {
    _master: Box<dyn portable_pty::MasterPty + Send>,
    killer: Box<dyn portable_pty::ChildKiller + Send + Sync>,
}
impl Running {
    pub fn kill(&mut self) -> Result<()> {
        self.killer.kill()?;
        Ok(())
    }
}

pub fn describe(step: &Step) -> String {
    if step.kind == Kind::Pause {
        return format!("{} · {} с", step.label, step.seconds);
    }
    format!(
        "{} · {} · {} · {} с",
        step.label,
        step.scenario,
        step.scope.map(|s| s.label()).unwrap_or("dc_plus_node"),
        step.seconds
    )
}
pub fn spawn_step(
    root: &Path,
    step: &Step,
    cols: u16,
    rows: u16,
) -> Result<(Running, mpsc::UnboundedReceiver<RunnerEvent>)> {
    let (tx, rx) = mpsc::unbounded_channel();
    let pair = native_pty_system().openpty(PtySize {
        rows,
        cols,
        pixel_width: 0,
        pixel_height: 0,
    })?;
    let mut cmd = if step.kind == Kind::Pause {
        let mut c = CommandBuilder::new("sleep");
        c.arg(step.seconds.to_string());
        c
    } else {
        ensure!(!step.args.is_empty(), "Отсутствует команда");
        let mut c = CommandBuilder::new("bash");
        c.args(&step.args);
        c
    };
    cmd.cwd(root);
    cmd.env("CHAOS_SCENARIO", &step.scenario);
    cmd.env("CHAOS_HYPOTHESIS", &step.number);
    cmd.env("TERM", "xterm-256color");
    cmd.env("FORCE_COLOR", "1");
    cmd.env("COLORTERM", "truecolor");
    let mut reader = pair.master.try_clone_reader()?;
    let mut child = pair.slave.spawn_command(cmd)?;
    drop(pair.slave);
    let killer = child.clone_killer();
    let bytes = tx.clone();
    let reader_thread = std::thread::spawn(move || {
        let mut buf = [0; 8192];
        loop {
            match reader.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    if bytes.send(RunnerEvent::Bytes(buf[..n].to_vec())).is_err() {
                        break;
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
    });
    std::thread::spawn(move || {
        let code = child.wait().ok().map(|s| s.exit_code() as i32);
        // Дать PTY передать последние строки, но не зависать на унаследованном дескрипторе.
        for _ in 0..20 {
            if reader_thread.is_finished() {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(5))
        }
        let _ = tx.send(RunnerEvent::Exited {
            ok: code == Some(0),
            code,
        });
    });
    Ok((
        Running {
            _master: pair.master,
            killer,
        },
        rx,
    ))
}
