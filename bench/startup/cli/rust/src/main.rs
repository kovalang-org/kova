use std::{env, fs, io, process};

fn main() -> io::Result<()> {
    let mut lines = false;
    let mut words = false;
    let mut path = None;
    let mut positional = false;
    for arg in env::args_os().skip(1) {
        match arg.to_str() {
            Some("-l") if !positional => lines = true,
            Some("-w") if !positional => words = true,
            Some("--") if !positional => positional = true,
            Some(arg) if !positional && arg.starts_with('-') => usage(),
            _ if path.is_none() => path = Some(arg),
            _ => usage(),
        }
    }
    let Some(path) = path else { usage() };
    let text = fs::read_to_string(path)?;
    if !lines && !words {
        (lines, words) = (true, true);
    }
    match (lines, words) {
        (true, true) => println!(
            "lines={} words={}",
            text.lines().count(),
            text.split_whitespace().count()
        ),
        (true, false) => println!("lines={}", text.lines().count()),
        _ => println!("words={}", text.split_whitespace().count()),
    }
    Ok(())
}

fn usage() -> ! {
    eprintln!("usage: startup_cli [-l] [-w] PATH");
    process::exit(2);
}
