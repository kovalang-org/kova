use std::io::{self, Read, Write};

fn main() -> io::Result<()> {
    let mut source = String::new();
    io::stdin().read_to_string(&mut source)?;
    let mut options = comrak::Options::default();
    options.render.r#unsafe = true;
    io::stdout().write_all(comrak::markdown_to_html(&source, &options).as_bytes())
}
