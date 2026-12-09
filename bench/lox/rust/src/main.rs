mod heap;
mod interpreter;
mod parser;
mod resolver;
mod scanner;
mod symbols;

use interpreter::{Fault, Machine};
use std::{
    env, fs,
    io::{self, BufRead, Write},
    process::ExitCode,
};

fn run(out: &mut Machine<impl Write>, source: &[u8]) -> u8 {
    let source = String::from_utf8_lossy(source);
    let (tokens, mut errors) = scanner::scan(&source);
    let (body, parse_errors) = parser::parse(&tokens, &mut out.symbols);
    errors.extend(parse_errors);
    if errors.is_empty() {
        errors = resolver::resolve(&body);
    }
    if !errors.is_empty() {
        for error in errors {
            eprintln!("{error}");
        }
        return 65;
    }
    match out.run(&body) {
        Ok(()) => 0,
        Err(Fault::Runtime { line, message }) => {
            eprintln!("{message}\n[line {line}]");
            70
        }
        Err(Fault::Output(err)) => {
            if err.kind() == io::ErrorKind::BrokenPipe {
                0
            } else {
                74
            }
        }
    }
}

fn cli() -> u8 {
    let mut args = env::args_os().skip(1);
    let Some(path) = args.next() else {
        let mut machine = Machine::new(io::stdout());
        let mut input = io::stdin().lock();
        let mut line = Vec::new();
        loop {
            if write!(io::stdout(), "> ")
                .and_then(|_| io::stdout().flush())
                .is_err()
            {
                return 74;
            }
            match input.read_until(b'\n', &mut line) {
                Ok(0) => return 0,
                Ok(_) => {
                    run(&mut machine, &line);
                    line.clear();
                }
                Err(_) => return 74,
            }
        }
    };
    if args.next().is_some() {
        println!("Usage: jlox [script]");
        return 64;
    }
    match fs::read(&path) {
        Ok(source) => run(&mut Machine::new(io::stdout()), &source),
        Err(_) => {
            eprintln!("Cannot read '{}'.", path.to_string_lossy());
            74
        }
    }
}

fn main() -> ExitCode {
    ExitCode::from(cli())
}
