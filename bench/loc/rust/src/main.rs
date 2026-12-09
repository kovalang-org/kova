mod count;

use count::{count, Counts, Lang};
use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::fs;
use std::io::{self, BufWriter, Write};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::{mpsc, Mutex};
use std::thread;

type Job = (PathBuf, Lang);
type Totals = HashMap<Lang, Counts>;
type Row = (&'static str, Counts);

fn root_name(path: &OsStr) -> &Path {
    let bytes = path.as_bytes();
    let end = bytes
        .iter()
        .rposition(|&b| b != b'/')
        .map_or(bytes.len().min(1), |i| i + 1);
    Path::new(OsStr::from_bytes(&bytes[..end]))
}

fn walk(dir: &Path, jobs: &mpsc::SyncSender<Job>) -> io::Result<()> {
    let mut entries = fs::read_dir(dir)?.collect::<io::Result<Vec<_>>>()?;
    entries.sort_by_cached_key(fs::DirEntry::file_name);
    for entry in entries {
        let name = entry.file_name();
        if name.as_bytes().starts_with(b".") {
            continue;
        }
        let kind = entry.file_type()?;
        if kind.is_dir() {
            if !matches!(name.as_bytes(), b"node_modules" | b"target" | b"zig-out") {
                walk(&entry.path(), jobs)?;
            }
        } else if kind.is_file() {
            if let Some(lang) = Lang::of(Path::new(&name)) {
                jobs.send((entry.path(), lang))
                    .expect("workers remain until the walk ends");
            }
        }
    }
    Ok(())
}

fn walk_roots(roots: &[OsString], jobs: &mpsc::SyncSender<Job>) -> io::Result<()> {
    for root in roots {
        let dir = root_name(root);
        let info = fs::symlink_metadata(dir)?;
        if !info.is_symlink() {
            walk(dir, jobs)?;
        }
    }
    Ok(())
}

fn worker(jobs: &Mutex<mpsc::Receiver<Job>>) -> io::Result<Totals> {
    let mut totals = Totals::new();
    let mut error = None;
    loop {
        // Release the lock before reading or counting. Keep draining after an I/O error.
        let Ok((path, lang)) = jobs.lock().unwrap().recv() else {
            break;
        };
        match fs::read(&path) {
            Ok(bytes) => totals.entry(lang).or_default().add(&count(lang, &bytes)),
            Err(err) => {
                error.get_or_insert_with(|| {
                    io::Error::new(err.kind(), format!("{}: {err}", path.display()))
                });
            }
        }
    }
    error.map_or(Ok(totals), Err)
}

fn collect(roots: &[OsString]) -> io::Result<Vec<Row>> {
    let workers = thread::available_parallelism().map_or(1, |n| n.get());
    let (send, recv) = mpsc::sync_channel(256);
    let jobs = Mutex::new(recv);
    let totals: Totals = thread::scope(|scope| {
        let handles: Vec<_> = (0..workers)
            .map(|_| scope.spawn(|| worker(&jobs)))
            .collect();
        let walked = walk_roots(roots, &send);
        drop(send);
        walked?;
        let mut totals = Totals::new();
        for handle in handles {
            for (lang, c) in handle.join().unwrap()? {
                totals.entry(lang).or_default().add(&c);
            }
        }
        Ok::<_, io::Error>(totals)
    })?;
    let mut total = Counts::default();
    let mut rows: Vec<_> = totals
        .into_iter()
        .map(|(lang, c)| {
            total.add(&c);
            (lang.name(), c)
        })
        .collect();
    rows.sort_unstable_by(|a, b| b.1.code.cmp(&a.1.code).then_with(|| a.0.cmp(b.0)));
    rows.push(("Total", total));
    Ok(rows)
}

fn render(mut w: impl Write, rows: &[Row], json: bool) -> io::Result<()> {
    if json {
        write!(w, "[")?;
        for (i, (name, c)) in rows.iter().enumerate() {
            if i != 0 {
                write!(w, ",")?;
            }
            // These names come from the language enum, never from user input.
            write!(
                w,
                "{{\"language\":\"{name}\",\"files\":{},\"blank\":{},\"comment\":{},\"code\":{}}}",
                c.files, c.blank, c.comment, c.code
            )?;
        }
        writeln!(w, "]")?;
    } else {
        writeln!(w, "Language\tFiles\tBlank\tComment\tCode")?;
        for (name, c) in rows {
            writeln!(
                w,
                "{name}\t{}\t{}\t{}\t{}",
                c.files, c.blank, c.comment, c.code
            )?;
        }
    }
    w.flush()
}

fn main() -> ExitCode {
    let mut json = false;
    let mut roots = Vec::new();
    for arg in std::env::args_os().skip(1) {
        if arg == "--json" {
            json = true;
        } else {
            roots.push(arg);
        }
    }
    if roots.is_empty() {
        eprintln!("usage: loc [--json] DIR…");
        return ExitCode::from(2);
    }
    match collect(&roots).and_then(|rows| render(BufWriter::new(io::stdout().lock()), &rows, json))
    {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("loc: {err}");
            ExitCode::FAILURE
        }
    }
}
