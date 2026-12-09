use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;

use super::args::{Flags, one_line, parse_args, usage_err};
use super::common::{ape_repo, rel_path, subject, take_lock, tasks_dir};
use super::set::{apply_labels, parse_labels};
use super::{EXIT_USAGE, Env, fail};
use crate::Result;
use crate::fsx;
use crate::task::{self, Field, quote};

const NEW_USAGE: &str = r#"ape new <slug> [--title "…"] [k=v…] (keys as ape set; body on stdin)"#;

/// new runs `ape new` with its arguments (after the subcommand name). See SPEC.md.
pub fn new(env: &mut Env<'_>, args: &[String]) -> Result<()> {
    // --kind, --from = kind=…, from=…: the forms before labels
    let mut flags = Flags::new(&["kind", "from", "title"], &[]);
    let pos = parse_args(&mut flags, args, NEW_USAGE)?;
    let (kvs, slugs): (Vec<String>, Vec<String>) = pos.into_iter().partition(|a| a.contains('='));
    let [slug] = slugs.as_slice() else {
        return Err(usage_err(
            NEW_USAGE,
            &format!("want one slug, got {} arguments", slugs.len()),
        ));
    };
    if !task::valid_slug(slug) {
        let msg = format!(
            "bad slug {}; use lowercase letters and digits, words joined by single dashes",
            quote(slug)
        );
        return Err(fail(EXIT_USAGE, msg));
    }
    let mut labels = Vec::new();
    for key in ["kind", "from"] {
        if !flags.get(key).is_empty() {
            labels.push(Field::new(key, flags.get(key)));
        }
    }
    labels.extend(parse_labels(&kvs, NEW_USAGE)?);
    let mut title = one_line(flags.get("title"));
    if title.is_empty() {
        title = slug.replace('-', " ");
    }
    let mut text = format!("---\nstatus: new\n---\n# {title}\n\n").into_bytes();
    if let Some(input) = env.input.as_mut() {
        // before the lock: a slow writer mustn't hold up other ape commands
        let mut body = Vec::new();
        input.read_to_end(&mut body)?;
        let body = trim_newlines(&body);
        if !String::from_utf8_lossy(body).trim().is_empty() {
            text.extend_from_slice(body);
            text.push(b'\n');
        }
    }

    let _lock = take_lock(env)?;
    let n = next_number(env)?;
    let path = tasks_dir(env).join(task::file_name(n, slug));
    let mut c = task::parse(&path, &text)?;
    apply_labels(env, &mut c, &labels)?;
    // Unlike set, which builds a task up one label at a time, new files it whole: no CHECK problem.
    let ps = c.check();
    if !ps.is_empty() {
        let msg = format!(
            "{}; give the labels it lacks, or file it as status new",
            ps.join(", ")
        );
        return Err(fail(EXIT_USAGE, msg));
    }
    fsx::create_dir_all(&tasks_dir(env))?;
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o644)
        .open(&path)?
        .write_all(&c.bytes())?;
    fsx::write_atomic(&next_path(env), format!("{}\n", n + 1).as_bytes(), 0o644)?;
    ape_repo(env).commit(
        &subject("new", n, &title),
        &[rel_path(env, &path), ".next".to_string()],
    )?;
    let _ = writeln!(env.out, "{}", path.display());
    Ok(())
}

/// trim_newlines drops the leading and trailing "\r" and "\n" bytes of body.
fn trim_newlines(body: &[u8]) -> &[u8] {
    let newline = |b: &u8| *b == b'\r' || *b == b'\n';
    let start = body.iter().position(|b| !newline(b)).unwrap_or(body.len());
    let end = body
        .iter()
        .rposition(|b| !newline(b))
        .map_or(start, |i| i + 1);
    &body[start..end]
}

fn next_path(env: &Env<'_>) -> PathBuf {
    env.ape_dir.join(".next")
}

/// next_number is the number for a new task: .next, or without it 1 + the highest number in tasks/ or ever in the
/// ape repo's history. Never below 1 + the highest in tasks/, so a stale .next can't make a duplicate.
fn next_number(env: &Env<'_>) -> Result<u64> {
    let mut top = 0;
    match fs::read_dir(tasks_dir(env)) {
        Err(err) if err.kind() == ErrorKind::NotFound => {}
        entries => {
            for e in entries? {
                top = top.max(leading_num(&e?.file_name().to_string_lossy()));
            }
        }
    }
    match fs::read(next_path(env)) {
        Ok(data) => {
            let data = String::from_utf8_lossy(&data);
            let data = data.trim();
            return match data.parse::<i64>().map(u64::try_from) {
                Ok(Ok(v)) if v >= 1 => Ok(v.max(top + 1)),
                _ => {
                    let msg = format!(
                        "{} holds {}, not a number; delete it and ape recomputes it",
                        next_path(env).display(),
                        quote(data)
                    );
                    Err(fail(EXIT_USAGE, msg))
                }
            };
        }
        Err(err) if err.kind() == ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }
    for p in ape_repo(env).paths_ever_touched("tasks")? {
        top = top.max(leading_num(p.rsplit('/').next().unwrap_or(&p)));
    }
    Ok(top + 1)
}

/// leading_num is the number a file name starts with ("T12-x.md" → 12), 0 if none. Lenient on purpose, as
/// task::parse_id: a misnamed task ("12-x.md", "t012-x.md") still holds its number.
fn leading_num(name: &str) -> u64 {
    let id = name.split_once('-').map_or(name, |(id, _)| id);
    task::parse_id(id).unwrap_or(0)
}
