use alacritty_terminal::event::VoidListener;
use alacritty_terminal::grid::Dimensions;
use alacritty_terminal::index::{Column, Line};
use alacritty_terminal::term::cell::Flags;
use alacritty_terminal::term::{Config, Term};
use alacritty_terminal::vte::ansi::Processor;
use std::fmt::Write as _;
use std::io::{Read, Write};

struct Size(usize, usize);
impl Dimensions for Size {
    fn total_lines(&self) -> usize { self.1 }
    fn screen_lines(&self) -> usize { self.1 }
    fn columns(&self) -> usize { self.0 }
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let (cols, rows) = (a[1].parse().unwrap(), a[2].parse().unwrap());
    let flag = a.get(4).map_or("", |s| s.as_str());
    let mut file = std::fs::File::open(&a[3]).unwrap();
    // scrolling_history is 10,000 by default.
    let mut term = Term::new(Config::default(), &Size(cols, rows), VoidListener);
    let mut parser: Processor = Processor::new();
    let mut buf = vec![0u8; 65536];
    loop {
        let n = file.read(&mut buf).unwrap();
        if n == 0 { break }
        parser.advance(&mut term, &buf[..n]);
    }
    if parser.sync_bytes_count() > 0 { parser.stop_sync(&mut term) }
    if flag == "-q" { return }
    let mut out = String::new();
    for r in 0..rows {
        let row = &term.grid()[Line(r as i32)];
        let mut text = String::new();
        for x in 0..cols {
            let c = &row[Column(x)];
            if c.flags.contains(Flags::WIDE_CHAR_SPACER) { continue }
            let ch = if c.c == '\t' || c.c == '\0' { ' ' } else { c.c }; // a tab stays in the cell it started in, drawn as a blank
            text.push(ch);
            text.extend(c.zerowidth().unwrap_or(&[]));
        }
        out.push_str(text.trim_end_matches(' '));
        out.push('\n');
    }
    let p = term.grid().cursor.point;
    writeln!(out, "cursor {} {}", p.line.0, p.column.0).unwrap();
    std::io::stdout().write_all(out.as_bytes()).unwrap();
}
