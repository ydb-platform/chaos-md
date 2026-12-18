//! Сохраняются только вид и отметки. Параметры запуска не переписывают план.
use crate::app::{App, View};
use anyhow::Result;
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, fs};

#[derive(Serialize, Deserialize, Default)]
struct Saved {
    active: String,
    last_plan: String,
    marks: BTreeMap<String, Vec<(String, String)>>,
}
fn keys(view: &View) -> impl Iterator<Item = (String, String)> + '_ {
    view.plan.tests.iter().map(|t| {
        // Старая отметка изоляции одного узла не должна включить изоляцию ЦОД.
        let key = if view.path.is_none() && t.entry.id == "net-drop" {
            t.effective(&view.plan.defaults)
                .scope
                .iter()
                .map(|s| s.label())
                .collect::<Vec<_>>()
                .join(",")
        } else {
            t.number.clone()
        };
        (key, t.entry.id.clone())
    })
}
fn read(app: &App) -> Result<Saved> {
    let path = app.repo_root.join(".chaos-md-views.json");
    if !path.exists() {
        return Ok(Saved::default());
    }
    Ok(serde_json::from_slice(&fs::read(path)?)?)
}
pub fn save(app: &App) -> Result<()> {
    let mut s = read(app)?;
    s.active = app.view().key();
    s.last_plan = app
        .views
        .get(app.last_plan)
        .map(View::key)
        .unwrap_or_default();
    for v in &app.views {
        s.marks.insert(
            v.key(),
            keys(v)
                .zip(&v.selected)
                .filter_map(|(k, on)| on.then_some(k))
                .collect(),
        );
    }
    let path = app.repo_root.join(".chaos-md-views.json");
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    fs::write(&tmp, serde_json::to_vec_pretty(&s)?)?;
    fs::rename(tmp, path)?;
    Ok(())
}
pub fn load(app: &mut App, explicit: bool) -> Result<()> {
    let state = read(app)?;
    for (i, v) in app.views.iter_mut().enumerate() {
        let key = v.key();
        if !explicit {
            if key == state.active {
                app.active = i
            }
            if i > 0 && key == state.last_plan {
                app.last_plan = i
            }
        }
        if let Some(marks) = state.marks.get(&key) {
            v.selected = keys(v)
                .zip(&v.plan.tests)
                .map(|(k, t)| t.enabled && marks.contains(&k))
                .collect::<Vec<_>>();
        }
    }
    Ok(())
}
