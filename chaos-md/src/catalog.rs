//! Реестр доступных сценариев. Номера старых скриптов не определяют порядок запуска.
use anyhow::{bail, ensure, Context, Result};
use serde::{Deserialize, Serialize};
use std::{fmt, fs, path::Path};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Scope {
    Node,
    Dc,
    DcAlt,
}

impl Scope {
    pub fn flag(self) -> &'static str {
        match self {
            Scope::Node => "-1",
            Scope::Dc => "-4",
            Scope::DcAlt => "-A",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Scope::Node => "node",
            Scope::Dc => "dc",
            Scope::DcAlt => "dc_alt",
        }
    }
}

impl fmt::Display for Scope {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.label())
    }
}

#[derive(Clone, Debug)]
pub struct TestEntry {
    pub id: String,
    pub group: String,
    pub legacy: String,
    pub file: String,
    pub title: String,
    pub nemesis: String,
    /// Пусто, если сценарий сам собирает составную группу узлов.
    pub scopes: Vec<Scope>,
}

impl TestEntry {
    pub fn group_title(&self) -> &'static str {
        match self.group.as_str() {
            "resource" => "Ресурсы",
            "disk" => "Диски",
            "network" => "Сеть",
            "process" => "Процессы",
            "maintenance" => "Обслуживание",
            "infrastructure" => "Инфраструктура",
            _ => "Прочее",
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct Catalog {
    pub entries: Vec<TestEntry>,
}

fn slug(s: &str) -> bool {
    s.starts_with(|c: char| c.is_ascii_lowercase())
        && s.bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
}

impl Catalog {
    pub fn load(root: &Path) -> Result<Self> {
        let path = root.join("catalog.tsv");
        let text =
            fs::read_to_string(&path).with_context(|| format!("Чтение {}", path.display()))?;
        let mut lines = text.lines();
        ensure!(
            lines.next() == Some("id\tgroup\tlegacy\tscopes\tnemesis\ttitle"),
            "Неверный заголовок catalog.tsv"
        );
        let mut entries: Vec<TestEntry> = Vec::new();
        for (index, line) in lines.enumerate() {
            let at = index + 2;
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let fields: Vec<_> = line.split('\t').collect();
            let [id, group, legacy, scopes, nemesis, title] = fields[..] else {
                bail!("catalog.tsv:{at}: нужны шесть колонок")
            };
            ensure!(
                slug(id)
                    && slug(group)
                    && slug(nemesis)
                    && !title.trim().is_empty()
                    && !title.contains(char::is_control),
                "catalog.tsv:{at}: неверное имя или идентификатор"
            );
            ensure!(
                legacy == "-" || (legacy.len() == 2 && legacy.bytes().all(|c| c.is_ascii_digit())),
                "catalog.tsv:{at}: неверный номер legacy"
            );
            ensure!(
                !entries
                    .iter()
                    .any(|e| e.id == id || (legacy != "-" && e.legacy == legacy)),
                "catalog.tsv:{at}: повторяется id или legacy"
            );
            if entries.last().is_some_and(|e| e.group != group) {
                ensure!(
                    !entries.iter().any(|e| e.group == group),
                    "catalog.tsv:{at}: строки группы {group} должны идти подряд"
                );
            }
            let mut parsed = Vec::new();
            if scopes != "-" {
                for s in scopes.split(',') {
                    let scope = match s {
                        "node" => Scope::Node,
                        "dc" => Scope::Dc,
                        "dc_alt" => Scope::DcAlt,
                        _ => bail!("catalog.tsv:{at}: неизвестная фаза {s}"),
                    };
                    ensure!(
                        !parsed.contains(&scope),
                        "catalog.tsv:{at}: повторяется фаза {scope}"
                    );
                    parsed.push(scope);
                }
            }
            entries.push(TestEntry {
                id: id.into(),
                group: group.into(),
                title: title.into(),
                nemesis: nemesis.into(),
                legacy: if legacy == "-" {
                    String::new()
                } else {
                    legacy.into()
                },
                file: format!("scenarios/{group}/{id}.sh"),
                scopes: parsed,
            });
        }
        ensure!(!entries.is_empty(), "Пустой каталог сценариев");
        Ok(Self { entries })
    }
}
