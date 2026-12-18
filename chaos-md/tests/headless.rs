//! CLI исполняет только локальные заглушки в отдельном корне. Запуск настоящих
//! сценариев или чтение локального env.sh для этих проверок не нужны.
use chaos_md::catalog::Catalog;
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::atomic::{AtomicUsize, Ordering},
};

struct Fixture(PathBuf);

impl Fixture {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let source = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap();
        let dir = Path::new(env!("CARGO_TARGET_TMPDIR")).join(format!(
            "headless-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&dir).unwrap();
        fs::create_dir(dir.join("plans")).unwrap();
        for path in [
            "catalog.tsv",
            "plans/methodology-v1.yaml",
            "plans/methodology-v2.yaml",
        ] {
            fs::copy(source.join(path), dir.join(path)).unwrap();
        }
        fs::write(dir.join("env.sh"), "DEFAULT_CHAOS_TIMEOUT=33\n").unwrap();
        for entry in Catalog::load(&dir).unwrap().entries {
            let path = dir.join(entry.file);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(
                path,
                r#"printf '%s %s\n' "${0##*/}" "$*" >> calls
printf '%s %s\n' "$CHAOS_HYPOTHESIS" "$CHAOS_SCENARIO" >> identities
if [[ -f fail ]]; then exit 17; fi
"#,
            )
            .unwrap();
        }
        Self(dir)
    }

    fn cli(&self, args: &[&str], ok: bool) -> String {
        let out = Command::new(env!("CARGO_BIN_EXE_chaos-md"))
            .current_dir(&self.0)
            .arg("--root")
            .arg(&self.0)
            .args(args)
            .env_remove("BASH_ENV")
            .output()
            .unwrap();
        let text = format!(
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        assert_eq!(out.status.success(), ok, "{args:?}: {text}");
        text
    }

    fn no_calls(&self) {
        assert!(
            !self.0.join("calls").exists(),
            "Выполнена команда вместо предпросмотра"
        );
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn cargo_run_finds_parent_catalog_unless_root_is_explicit() {
    let f = Fixture::new();
    let dir = f.0.join("chaos-md");
    fs::create_dir(&dir).unwrap();
    fs::write(dir.join("Cargo.toml"), "").unwrap();
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_chaos-md"));
    cmd.current_dir(&dir).args([
        "--validate",
        "--plan",
        "plans/methodology-v2.yaml",
        "--tests",
        "13",
    ]);
    let result = cmd.output().unwrap();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert!(String::from_utf8_lossy(&result.stdout).contains("net-drop.sh -4"));

    let explicit = cmd.args(["--root", "."]).output().unwrap();
    assert!(!explicit.status.success());
    assert!(String::from_utf8_lossy(&explicit.stderr).contains("catalog.tsv"));
    f.no_calls();
}

#[test]
fn validate_and_dry_run_do_not_execute_even_a_local_script() {
    let f = Fixture::new();
    let result = f.cli(&["--plan", "plans/methodology-v2.yaml", "--validate"], true);
    for id in [
        "disk-replace-smaller",
        "dc-partition",
        "storage-rolling-restart",
    ] {
        assert!(result.contains(id), "{result}");
    }
    let dry = f.cli(
        &[
            "--plan",
            "plans/methodology-v2.yaml",
            "--run",
            "--dry-run",
            "--tests",
            "13,03",
        ],
        true,
    );
    assert!(dry.find("disk-fail.sh").unwrap() < dry.find("net-drop.sh -4").unwrap());
    assert!(dry.contains("net-drop.sh -4"));
    assert!(!dry.contains("dc-plus-node-kill"));
    let legacy = f.cli(&["--headless", "--tests", "13", "--dry-run"], true);
    assert!(legacy.contains("dc-plus-node-kill.sh -t 33"), "{legacy}");
    let by_name = f.cli(
        &["--run", "--dry-run", "--tests", "dc-plus-node-kill"],
        true,
    );
    assert_eq!(legacy, by_name);
    let all = f.cli(&["--headless", "--dry-run"], true);
    assert!(!all.contains("dc-plus-node-kill.sh"));
    assert!(all.find("proc-kill.sh").unwrap() < all.find("net-drop.sh -4").unwrap());
    let old = f.cli(&["--headless", "--tests", "09,08", "-d"], true);
    assert!(old.contains("proc-freeze.sh -1") && old.contains("proc-kill.sh -1"));
    assert!(!old.contains(" -4 "));
    f.no_calls();
}

#[test]
fn legacy_isolation_numbers_keep_their_targets_and_order() {
    let f = Fixture::new();
    for (ids, expected, excluded) in [
        ("06", "-1", "-4"),
        ("11", "-4", "-1"),
        ("11,cpu-load", "-4", "-1"),
        ("06,mem-load", "-1", "-4"),
    ] {
        let out = f.cli(&["--validate", "--tests", ids], true);
        assert!(out.contains(&format!("net-drop.sh {expected}")), "{out}");
        assert!(!out.contains(&format!("net-drop.sh {excluded}")), "{out}");
    }
    let out = f.cli(&["--validate", "--tests", "11,07,06"], true);
    let middle = out.find("net-bw.sh").unwrap();
    assert!(out.find("net-drop.sh -1").unwrap() < middle);
    assert!(out.find("net-drop.sh -4").unwrap() > middle);
    f.no_calls();
}

#[test]
fn missing_hook_blocks_entire_run_before_first_action() {
    let f = Fixture::new();
    let result = f.cli(
        &[
            "--plan",
            "plans/methodology-v2.yaml",
            "--run",
            "--time-wait",
            "0",
        ],
        false,
    );
    assert!(result.contains("CHAOS_SMALL_DISK_HOOK"), "{result}");
    f.no_calls();
}

#[test]
fn builtin_scenarios_require_explicit_targets_before_any_action() {
    let f = Fixture::new();
    let args = [
        "--plan",
        "plans/methodology-v2.yaml",
        "--tests",
        "04,09,15",
        "--run",
        "--time-wait",
        "0",
    ];
    let mut env = String::from("CHAOS_SMALL_DISK_HOOK=builtin\nCHAOS_DC_PARTITION_HOOK=builtin\nCHAOS_STORAGE_HEALTH_HOOK=builtin\nDC_HOSTS=(a)\nDC_ALT_HOSTS=(b)\nCHAOS_STORAGE_ROLLING_HOSTS=(a b)\n");
    for (name, value) in [
        ("CHAOS_SMALL_DISK_DEVICE", "extra"),
        (
            "CHAOS_SMALL_DISK_PARTUUID",
            "aaaa1111-bbbb-2222-cccc-333333333333",
        ),
        (
            "CHAOS_ORIGINAL_DISK_PARTUUID",
            "bbbb2222-cccc-3333-dddd-444444444444",
        ),
        ("CHAOS_DC_THIRD_HOST", "c"),
    ] {
        fs::write(f.0.join("env.sh"), &env).unwrap();
        assert!(f.cli(&args, false).contains(name));
        f.no_calls();
        env.push_str(&format!("{name}={value}\n"));
    }
    fs::write(f.0.join("env.sh"), env).unwrap();
    f.cli(&args, true);
    let calls = fs::read_to_string(f.0.join("calls")).unwrap();
    assert_eq!(calls.lines().count(), 3);
}

#[test]
fn invalid_plan_and_unknown_numbers_fail_before_any_process() {
    let f = Fixture::new();
    fs::write(
        f.0.join("bad.yaml"),
        r#"name: bad
tests:
  - {number: "1", scenario: net-delay}
  - {number: "2", scenario: net-loss, params: {delay_ms: 10}}
"#,
    )
    .unwrap();
    for mode in ["--validate", "--run"] {
        let diagnostic = f.cli(&["--plan", "bad.yaml", mode], false);
        assert!(diagnostic.contains("delay_ms"), "{diagnostic}");
    }
    f.cli(
        &[
            "--plan",
            "plans/methodology-v1.yaml",
            "--run",
            "--tests",
            "03,13",
        ],
        false,
    );
    f.cli(&["--headless", "--tests", "01,unknown"], false);
    f.no_calls();
}

#[test]
fn real_run_uses_requested_phases_and_stops_on_first_failure() {
    let f = Fixture::new();
    fs::write(
        f.0.join("check.yaml"),
        r#"name: check
defaults:
  scope: [node]
  pause_between_tests: 0
tests:
  - {number: "B", scenario: net-delay, duration: 10, params: {delay_ms: 11}}
  - {number: "A", scenario: net-delay, scope: [dc], params: {delay_ms: 20}}
"#,
    )
    .unwrap();
    let args = ["--plan", "check.yaml", "--run", "--time-test", "4"];
    f.cli(&args, true);
    let calls = f.0.join("calls");
    assert_eq!(
        fs::read_to_string(&calls).unwrap(),
        "net-delay.sh -1 -d 11 -t 4\nnet-delay.sh -4 -d 20 -t 4\n"
    );
    assert_eq!(
        fs::read_to_string(f.0.join("identities")).unwrap(),
        "B net-delay\nA net-delay\n"
    );
    fs::write(&calls, "").unwrap();
    fs::write(f.0.join("fail"), "").unwrap();
    f.cli(&args, false);
    let after = fs::read_to_string(calls).unwrap();
    assert!(after.contains("net-delay.sh -1 -d 11 -t 4"));
    assert!(!after.contains("net-delay.sh -4"));
}

#[test]
fn invalid_catalog_cannot_redirect_a_command_or_reuse_a_number() {
    let f = Fixture::new();
    let path = f.0.join("catalog.tsv");
    let header = "id\tgroup\tlegacy\tscopes\tnemesis\ttitle";
    let first = "cpu-load\tresource\t01\tnode,dc\tblade\tCPU";
    for row in [
        "../cpu-load\tresource\t02\tnode\tblade\tCPU",
        "cpu-load\tresource\t02\tdc\tblade\tCPU",
        "mem-load\tresource\t01\tdc\tblade\tRAM",
        "mem-load\tresource\t02\tnode,dc,dc\tblade\tRAM",
        "mem-load\tresource\t02\tunknown\tblade\tRAM",
        "mem-load\tresource\t02\tnode",
    ] {
        fs::write(&path, format!("{header}\n{first}\n{row}\n")).unwrap();
        let text = f.cli(&["--run", "--tests", "01"], false);
        assert!(text.contains("catalog.tsv:3"), "{text}");
    }
    f.no_calls();
}
