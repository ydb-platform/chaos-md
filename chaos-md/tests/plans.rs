use chaos_md::{
    catalog::{Catalog, Scope},
    plan::{Plan, Settings},
    queue::{build, Kind},
};
use std::path::Path;

fn root() -> &'static Path {
    Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap()
}

fn catalog() -> Catalog {
    Catalog::load(root()).unwrap()
}

fn parse(records: &str) -> Plan {
    let source = format!("name: Пример\ntests:\n{records}");
    Plan::parse(&source, &catalog(), Settings::default()).unwrap()
}

#[test]
fn shipped_plans_resolve_slugs_not_legacy_numbers() {
    let c = catalog();
    for (version, count) in [(1, 12), (2, 15)] {
        let p = Plan::load(
            &root().join(format!("plans/methodology-v{version}.yaml")),
            &c,
        )
        .unwrap();
        assert_eq!(p.tests.len(), count);
        let q = build(&p, &vec![true; count]).unwrap();
        let isolation: Vec<_> = q
            .iter()
            .filter(|s| s.scenario == "net-drop")
            .map(|s| {
                (
                    s.number.as_str(),
                    s.args[1].as_str(),
                    s.stop_args[1].as_str(),
                )
            })
            .collect();
        let (node, dc) = if version == 1 {
            ("06", "11")
        } else {
            ("07", "13")
        };
        assert_eq!(isolation, [(node, "-1", "-1"), (dc, "-4", "-4")]);
        assert_eq!(q.last().unwrap().kind, Kind::Run);
        assert!(p.tests.iter().all(|t| t.entry.id != "dc-plus-node-kill"));
        if version == 2 {
            for (i, id) in [
                (4, "disk-replace-smaller"),
                (9, "dc-partition"),
                (13, "net-drop"),
                (15, "storage-rolling-restart"),
            ] {
                assert_eq!(p.tests[i - 1].entry.id, id);
                assert_eq!(p.tests[i - 1].number, format!("{i:02}"));
            }
            assert_eq!(q.last().unwrap().seconds, 2400);
        }
    }
}

#[test]
fn documentation_maps_both_plan_numbers_to_the_right_scenario() {
    let index = std::fs::read_to_string(root().join("docs/README.md")).unwrap();
    for version in [1, 2] {
        let path = root().join(format!("plans/methodology-v{version}.yaml"));
        let plan = Plan::load(&path, &catalog()).unwrap();
        let rows: Vec<_> = index
            .lines()
            .filter(|s| s.contains("](../scenarios/"))
            .filter_map(|s| {
                let number = s.split('|').nth(version)?.trim();
                (number != "-").then_some((number, s))
            })
            .collect();
        assert_eq!(rows.len(), plan.tests.len());
        for ((number, row), test) in rows.into_iter().zip(plan.tests) {
            assert_eq!(number, test.number);
            assert!(row.contains(&format!("](../{})", test.entry.file)), "{row}");
            assert!(row.contains(&format!("]({}.md)", test.entry.id)), "{row}");
        }
    }
}

#[test]
fn combined_failure_has_no_implicit_scope_or_duplicate_execution() {
    let p = parse("- number: '13'\n  scenario: dc-plus-node-kill\n  params: { restart: true }");
    let q = build(&p, &[true]).unwrap();
    assert_eq!(q.len(), 1);
    assert_eq!(q[0].scope, None);
    assert_eq!(q[0].args[1..], ["-r", "-t", "1200"]);
    assert_eq!(q[0].stop_args.last().unwrap(), "-D");
}

#[test]
fn phase_selection_uses_yaml_order_and_inherits_each_duration() {
    let p = Plan::parse(
        r#"
name: Plan
defaults:
  scope: [dc, node]
  duration: { node: 18 }
  pause_between_phases: 6
  pause_between_tests: 15
tests:
  - number: "11"
    name: Замедление
    scenario: net-delay
    params: { delay_ms: 40 }
    pause_between_tests: 7
  - number: "04а"
    scenario: net-delay
    scope: [node]
    duration: 11
    params: { delay_ms: 110 }
  - number: "disabled"
    scenario: disk-fail
    enabled: false
"#,
        &catalog(),
        Settings {
            dc: 20,
            ..Settings::default()
        },
    )
    .unwrap();
    assert_eq!(p.tests[0].label(), "11 Замедление");
    assert_eq!(p.tests[1].name, p.tests[1].entry.title);
    let q = build(&p, &[true, true, true]).unwrap();
    assert_eq!(
        q.iter().map(|s| s.seconds).collect::<Vec<_>>(),
        [20, 6, 18, 7, 11]
    );
    assert_eq!(q[0].scope, Some(Scope::Dc));
    assert_eq!(q[0].args[1..], ["-4", "-d", "40", "-t", "20"]);
    assert_eq!(q[4].args[1..], ["-1", "-d", "110", "-t", "11"]);
    assert!(q[1].teardown().is_none());
    assert_eq!(build(&p, &[false, true, false]).unwrap().len(), 1);
}

#[test]
fn blade_teardown_is_scoped_and_precedes_each_pause() {
    let p=parse("- number: '01'\n  scenario: cpu-load\n  scope: [dc_alt,node]\n  duration: {dc: 60}\n  pause_between_phases: 12");
    let q = build(&p, &[true]).unwrap();
    assert_eq!(q.len(), 5);
    assert_eq!(q[0].args[1..], ["-A", "-t", "60", "-T", "60"]);
    assert_eq!(q[1].kind, Kind::Teardown);
    assert_eq!(q[1].args[1..], ["-A", "-D"]);
    assert_eq!(q[2].kind, Kind::Pause);
    assert_eq!(q[4].args[1..], ["-1", "-D"]);
}

#[test]
fn disk_scope_filters_inherited_phases_and_preserves_mode_on_stop() {
    let p = parse("- number: '03'\n  scenario: disk-fail\n  params: {restart_mode: pdisk}");
    let q = build(&p, &[true]).unwrap();
    assert_eq!(q.len(), 1);
    assert_eq!(
        q[0].teardown().unwrap().args[1..],
        ["-1", "--restart-mode", "pdisk", "-D"]
    );
}

#[test]
fn invalid_plans_fail_before_execution() {
    let c = catalog();
    for row in [
        "scenario: disk-fail, scope: [dc]",
        "scenario: cpu-load, scope: [node,node]",
        "scenario: cpu-load, scope: []",
        "scenario: cpu-load, scope: null",
        "scenario: cpu-load, enabled: null",
        "scenario: cpu-load, duration: null",
        "scenario: cpu-load, duration: {node: 20, dc: null}",
        "scenario: proc-kill, scope: [offsite]",
        "scenario: net-bw, params: {rate_mbit: '1; echo bad'}",
        "scenario: cpu-load, params: {cpu_percent: 101}",
        "scenario: mem-load, params: {cpu_percent: 80}",
        "scenario: proc-kill, params: {restart: maybe}",
        "scenario: disk-fail, params: {restart_mode: unknown}",
        "scenario: net-drop, params: {mode: accept}",
        "scenario: net-drop, params: {mode: drop, mode: reject}",
        "scenario: net-loss, params: {args: [-D]}",
        "scenario: cpu-load, duration: 0",
        "scenario: cpu-load, duration: {wrong: 30}",
        "scenario: cpu-load, duration: {dc: 100001}",
        "scenario: cpu-load, time: 600",
        "scenario: cpu-load, pause_between_tests: -1",
        "scenario: unknown",
        "scenario: ../net-delay",
        "scenario: '07'",
    ] {
        let yaml = format!("name: Check\ntests:\n  - {{number: '1', {row}}}");
        assert!(
            Plan::parse(&yaml, &c, Settings::default()).is_err(),
            "accepted {row}"
        );
    }
    let repeated="name: Bad\ntests:\n  - {number: '01', scenario: cpu-load}\n  - {number: '01', scenario: mem-load}";
    assert!(Plan::parse(repeated, &c, Settings::default()).is_err());
}

#[test]
fn catalog_matches_scripts_docs_and_legacy_wrappers() {
    let c = catalog();
    for entry in c.entries {
        for file in [entry.file, format!("docs/{}.md", entry.id)] {
            assert!(root().join(&file).is_file(), "Нет файла {file}");
        }
        if !entry.legacy.is_empty() {
            assert!(root()
                .join(format!("{}-{}.sh", entry.legacy, entry.id))
                .is_file());
        }
    }
}

#[test]
fn documented_examples_are_valid_and_match_duration() {
    let c = catalog();
    let path = root().join("plans/README.md");
    let text = std::fs::read_to_string(path).unwrap();
    let mut plans = Vec::new();
    for block in text.split("```yaml\n").skip(1) {
        let yaml = block.split_once("\n```").unwrap().0;
        plans.push(Plan::parse(yaml, &c, Settings::default()).unwrap());
    }
    assert!(plans.len() >= 2);
    let q = build(&plans[1], &[true, true, true]).unwrap();
    assert_eq!(
        q.iter().map(|step| step.seconds).collect::<Vec<_>>(),
        [300, 60, 600, 1200, 180]
    );
}
