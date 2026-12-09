use super::{EXIT_USAGE, fail};
use crate::Result;
use crate::task::quote;

/// Flags are a command's flags: each a boolean or takes a value, all unset (false, "") until parse_args.
pub struct Flags {
    flags: Vec<Flag>,
}

struct Flag {
    name: &'static str,
    boolean: bool,
    value: String,
}

impl Flags {
    /// new declares flags by name; bools take no value (`-force`, `-force=false`), the rest one (`-m msg`).
    pub fn new(values: &[&'static str], bools: &[&'static str]) -> Flags {
        let flag = |boolean| {
            move |&name| Flag {
                name,
                boolean,
                value: String::new(),
            }
        };
        Flags {
            flags: values
                .iter()
                .map(flag(false))
                .chain(bools.iter().map(flag(true)))
                .collect(),
        }
    }

    /// get is a value flag's value, "" if not given.
    pub fn get(&self, name: &str) -> &str {
        self.flags
            .iter()
            .find(|f| f.name == name)
            .map_or("", |f| &f.value)
    }

    /// is_set is a bool flag's value.
    pub fn is_set(&self, name: &str) -> bool {
        self.get(name) == "true"
    }

    fn lookup(&mut self, name: &str) -> Option<&mut Flag> {
        self.flags.iter_mut().find(|f| f.name == name)
    }

    /// set parses one flag argument (`-k`, `--k=v`) and, for a value flag without `=v`, its value from rest.
    fn set(
        &mut self,
        arg: &str,
        rest: &mut std::vec::IntoIter<&String>,
    ) -> std::result::Result<(), String> {
        let name = arg
            .strip_prefix("--")
            .or_else(|| arg.strip_prefix('-'))
            .unwrap_or(arg);
        let (name, value) = match name.split_once('=') {
            Some((name, value)) => (name, Some(value)),
            None => (name, None),
        };
        let Some(f) = self.lookup(name) else {
            return Err("flag: help requested".to_string()); // only -h and --help are flags not in the set
        };
        f.value = match (f.boolean, value) {
            (true, None) => "true".to_string(),
            (true, Some(v)) => match v {
                "1" | "t" | "T" | "TRUE" | "true" | "True" => "true".to_string(),
                "0" | "f" | "F" | "FALSE" | "false" | "False" => "false".to_string(),
                _ => {
                    return Err(format!(
                        "invalid boolean value {} for -{name}: parse error",
                        quote(v)
                    ));
                }
            },
            (false, Some(v)) => v.to_string(),
            (false, None) => rest
                .next()
                .ok_or(format!("flag needs an argument: -{name}"))?
                .clone(),
        };
        Ok(())
    }

    /// is_flag reports whether a is a flag: -name, --name, -name=v or --name=v for one of these flags, or -h/--help.
    /// The second value says whether it takes the next argument as its value.
    fn is_flag(&self, a: &str) -> Option<bool> {
        if a == "-h" || a == "--help" {
            return Some(false);
        }
        let name = a.strip_prefix("--").or_else(|| a.strip_prefix('-'))?;
        let (name, has_value) = match name.split_once('=') {
            Some((name, _)) => (name, true),
            None => (name, false),
        };
        let f = self.flags.iter().find(|f| f.name == name)?;
        Some(!f.boolean && !has_value)
    }
}

/// parse_args parses args with flags and returns the positionals. Flags may come after positionals (`ape new x
/// --kind bug`); "--" ends flags. Only an argument naming one of the flags (or -h, --help) is a flag, so a summary
/// like "-20% p95" is a positional. A bad flag value is an EXIT_USAGE error naming usage.
pub fn parse_args(flags: &mut Flags, args: &[String], usage: &str) -> Result<Vec<String>> {
    let mut given = Vec::new();
    let mut pos = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        if a == "--" {
            pos.extend(it.by_ref().cloned());
        } else if let Some(takes_value) = flags.is_flag(a) {
            given.push(a);
            // A value flag (-k v, not -k=v) takes the next arg as its value, wherever it stands.
            if takes_value && let Some(v) = it.next() {
                given.push(v);
            }
        } else {
            pos.push(a.clone());
        }
    }
    let mut it = given.into_iter();
    while let Some(a) = it.next() {
        flags
            .set(a, &mut it)
            .map_err(|err| usage_err(usage, &err))?;
    }
    Ok(pos)
}

/// usage_err is an EXIT_USAGE error: what's wrong, then the right form.
pub fn usage_err(usage: &str, msg: &str) -> crate::Error {
    fail(EXIT_USAGE, format!("{msg}; usage: {usage}"))
}

/// one_line collapses whitespace (newlines included) to single spaces, as a header value or commit subject needs.
pub fn one_line(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}
