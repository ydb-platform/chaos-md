//! Файл плана хранит только ссылки на сценарии. Пути и возможные аргументы
//! командной строки определяются каталогом и кодом, но не содержимым YAML.
use crate::catalog::{Catalog, Scope, TestEntry};
use anyhow::{bail, ensure, Context, Result};
use serde::{Deserialize, Serialize};
use serde_yaml_ng::Mapping;
use std::{
    collections::{BTreeMap, HashSet},
    fs,
    path::Path,
};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Settings {
    pub scope: Vec<Scope>,
    pub node: u32,
    pub dc: u32,
    pub pause_between_phases: u32,
    pub pause_between_tests: u32,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            scope: vec![Scope::Node, Scope::Dc],
            node: 1200,
            dc: 1200,
            pause_between_phases: 0,
            pause_between_tests: 600,
        }
    }
}

impl Settings {
    pub fn validate(&self) -> Result<()> {
        ensure!(!self.scope.is_empty(), "Не выбраны фазы");
        for (i, s) in self.scope.iter().enumerate() {
            ensure!(!self.scope[..i].contains(s), "Повторяется фаза {s}");
        }
        ensure!(
            (1..=100_000).contains(&self.node) && (1..=100_000).contains(&self.dc),
            "Длительность должна быть от 1 до 100000 секунд"
        );
        ensure!(
            self.pause_between_phases <= 100_000 && self.pause_between_tests <= 100_000,
            "Пауза должна быть от 0 до 100000 секунд"
        );
        Ok(())
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Overrides {
    pub scope: Option<Vec<Scope>>,
    pub node: Option<u32>,
    pub dc: Option<u32>,
    pub pause_between_phases: Option<u32>,
    pub pause_between_tests: Option<u32>,
}

impl Overrides {
    pub fn apply(&self, defaults: &Settings) -> Settings {
        Settings {
            scope: self.scope.as_ref().unwrap_or(&defaults.scope).clone(),
            node: self.node.unwrap_or(defaults.node),
            dc: self.dc.unwrap_or(defaults.dc),
            pause_between_phases: self
                .pause_between_phases
                .unwrap_or(defaults.pause_between_phases),
            pause_between_tests: self
                .pause_between_tests
                .unwrap_or(defaults.pause_between_tests),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Test {
    pub number: String,
    pub name: String,
    pub entry: TestEntry,
    pub enabled: bool,
    pub settings: Overrides,
    pub params: BTreeMap<String, String>,
    /// Для последовательного обслуживания время наблюдения задано на один узел.
    pub repetitions: u32,
}

#[derive(Debug, Clone)]
pub struct Plan {
    pub name: String,
    pub description: String,
    pub defaults: Settings,
    pub tests: Vec<Test>,
}

// Пропущенное поле наследуется. Явное пустое значение не должно незаметно
// расширять область воздействия или включать отключённую гипотезу.
fn specified<'de, T: Deserialize<'de>, D: serde::Deserializer<'de>>(
    input: D,
) -> Result<Option<T>, D::Error> {
    T::deserialize(input).map(Some)
}

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum Duration {
    Both(u32),
    ByScope {
        #[serde(default, deserialize_with = "specified")]
        node: Option<u32>,
        #[serde(default, deserialize_with = "specified")]
        dc: Option<u32>,
    },
}

#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct Timing {
    #[serde(default, deserialize_with = "specified")]
    scope: Option<Vec<Scope>>,
    #[serde(default, deserialize_with = "specified")]
    duration: Option<Duration>,
    #[serde(default, deserialize_with = "specified")]
    pause_between_phases: Option<u32>,
    #[serde(default, deserialize_with = "specified")]
    pause_between_tests: Option<u32>,
}

impl Timing {
    fn overrides(self) -> Result<Overrides> {
        let (node, dc) = match self.duration {
            None => (None, None),
            Some(Duration::Both(t)) => (Some(t), Some(t)),
            Some(Duration::ByScope { node, dc }) => {
                ensure!(node.is_some() || dc.is_some(), "Пустой duration");
                (node, dc)
            }
        };
        Ok(Overrides {
            scope: self.scope,
            node,
            dc,
            pause_between_phases: self.pause_between_phases,
            pause_between_tests: self.pause_between_tests,
        })
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Hypothesis {
    number: String,
    name: Option<String>,
    scenario: String,
    #[serde(default, deserialize_with = "specified")]
    enabled: Option<bool>,
    #[serde(default)]
    params: Mapping,
    #[serde(flatten)]
    timing: Timing,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Document {
    name: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    defaults: Timing,
    tests: Vec<Hypothesis>,
}

fn valid_name(s: &str) -> bool {
    !s.trim().is_empty() && !s.contains(char::is_control)
}

impl Plan {
    pub fn catalog(catalog: &Catalog) -> Self {
        Self {
            name: "Каталог".into(),
            description: String::new(),
            defaults: Settings::default(),
            tests: catalog.entries.iter().map(Test::new).collect(),
        }
    }

    pub fn load(path: &Path, catalog: &Catalog) -> Result<Self> {
        Self::load_with_defaults(path, catalog, Settings::default())
    }

    pub fn load_with_defaults(path: &Path, catalog: &Catalog, defaults: Settings) -> Result<Self> {
        let text =
            fs::read_to_string(path).with_context(|| format!("Чтение {}", path.display()))?;
        Self::parse(&text, catalog, defaults).with_context(|| format!("План {}", path.display()))
    }

    pub fn parse(text: &str, catalog: &Catalog, defaults: Settings) -> Result<Self> {
        let doc: Document = serde_yaml_ng::from_str(text)?;
        ensure!(valid_name(&doc.name), "Не задано название плана");
        ensure!(!doc.tests.is_empty(), "План не содержит гипотез");
        let defaults = doc.defaults.overrides()?.apply(&defaults);
        defaults.validate()?;
        let mut numbers = HashSet::new();
        let mut tests = Vec::new();
        for row in doc.tests {
            ensure!(
                valid_name(&row.number)
                    && !row.number.contains([',', ' '])
                    && !matches!(row.number.as_str(), "null" | "~" | "true" | "false"),
                "Неверный номер гипотезы: {:?}",
                row.number
            );
            ensure!(
                numbers.insert(row.number.clone()),
                "Повтор номера гипотезы {}",
                row.number
            );
            let entry = catalog
                .entries
                .iter()
                .find(|e| e.id == row.scenario)
                .with_context(|| {
                    format!(
                        "Гипотеза {}: неизвестный сценарий {}",
                        row.number, row.scenario
                    )
                })?;
            let mut t = Test::new(entry);
            t.number = row.number;
            if let Some(name) = row.name {
                ensure!(valid_name(&name), "Гипотеза {}: пустое название", t.number);
                t.name = name;
            }
            t.enabled = row.enabled.unwrap_or(true);
            t.settings = row.timing.overrides()?;
            for (k, v) in row.params {
                let Some(key) = k.as_str() else {
                    bail!("Гипотеза {}: ключ params должен быть строкой", t.number)
                };
                use serde_yaml_ng::Value;
                let value = match v {
                    Value::Number(n) => n.to_string(),
                    Value::Bool(b) => b.to_string(),
                    Value::String(s) => s,
                    _ => bail!("Гипотеза {}: недопустимое значение params.{key}", t.number),
                };
                t.params.insert(key.into(), value);
            }
            t.validate(&defaults)
                .with_context(|| format!("Гипотеза {} ({})", t.number, entry.id))?;
            tests.push(t);
        }
        Ok(Self {
            name: doc.name,
            description: doc.description,
            defaults,
            tests,
        })
    }
}

// Ключ YAML, допустимые значения для редактора и соответствующий флаг Bash.
type Param = (&'static str, &'static str, &'static str);

impl Test {
    fn new(entry: &TestEntry) -> Self {
        Self {
            number: String::new(),
            name: entry.title.clone(),
            entry: entry.clone(),
            enabled: true,
            settings: Overrides::default(),
            params: BTreeMap::new(),
            repetitions: if entry.id == "storage-rolling-restart" {
                2
            } else {
                1
            },
        }
    }

    pub fn label(&self) -> String {
        if self.number.is_empty() {
            self.name.clone()
        } else {
            format!("{} {}", self.number, self.name)
        }
    }

    pub fn effective(&self, defaults: &Settings) -> Settings {
        let mut settings = self.settings.apply(defaults);
        if self.settings.scope.is_none() {
            settings.scope.retain(|s| self.entry.scopes.contains(s));
        }
        settings
    }

    pub fn validate(&self, defaults: &Settings) -> Result<()> {
        let settings = self.settings.apply(defaults);
        settings.validate()?;
        if let Some(scopes) = &self.settings.scope {
            for scope in scopes {
                ensure!(
                    self.entry.scopes.contains(scope),
                    "{} не поддерживает фазу {scope}",
                    self.entry.id
                );
            }
        }
        if self.enabled && !self.entry.scopes.is_empty() {
            ensure!(
                !self.effective(defaults).scope.is_empty(),
                "Нет подходящей фазы для {}",
                self.entry.id
            );
        }
        self.args()?;
        Ok(())
    }

    fn schema(&self) -> &'static [Param] {
        match self.entry.id.as_str() {
            "cpu-load" => &[("cpu_percent", "1..100", "-p")],
            "mem-load" => &[
                ("mem_percent", "1..100", "-m"),
                ("rate_mb", "1..1000000", "-R"),
            ],
            "disk-fail" => &[("restart_mode", "storage|pdisk|none", "--restart-mode")],
            "net-delay" => &[("delay_ms", "1..100000", "-d")],
            "net-loss" => &[("loss_percent", "1..100", "-l")],
            "net-bw" => &[
                ("rate_mbit", "1..1000000", "-r"),
                ("burst_bytes", "1..2147483647", "-b"),
            ],
            "net-drop" => &[("mode", "reject|drop", "--drop")],
            "proc-kill" | "dc-plus-node-kill" => &[("restart", "true|false", "-r")],
            _ => &[],
        }
    }

    pub fn param_options(&self) -> Vec<(&'static str, &'static str)> {
        self.schema()
            .iter()
            .map(|&(name, options, _)| (name, options))
            .collect()
    }

    pub fn args(&self) -> Result<Vec<String>> {
        let mut args = Vec::new();
        for (key, value) in &self.params {
            let &(_, options, flag) = self
                .schema()
                .iter()
                .find(|(k, _, _)| k == key)
                .with_context(|| format!("{}: неизвестный параметр {key}", self.entry.id))?;
            if let Some((min, max)) = options.split_once("..") {
                let range = min.parse::<u32>()?..=max.parse::<u32>()?;
                let number = value
                    .parse::<u32>()
                    .ok()
                    .filter(|n| range.contains(n))
                    .with_context(|| {
                        format!("{key}: ожидается целое число в диапазоне {options}")
                    })?;
                args.extend([flag.into(), number.to_string()]);
            } else {
                ensure!(
                    options.split('|').any(|choice| choice == value),
                    "{key}: допустимы {options}"
                );
                match key.as_str() {
                    "mode" | "restart" => {
                        if value == "drop" || value == "true" {
                            args.push(flag.into())
                        }
                    }
                    _ => args.extend([flag.into(), value.clone()]),
                }
            }
        }
        Ok(args)
    }
}
