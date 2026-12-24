use std::io::{self, Read, Write};

use markdown::{to_html_with_options, CompileOptions, Options};

fn main() -> io::Result<()> {
    let mut source = String::new();
    io::stdin().read_to_string(&mut source)?;
    let options = Options {
        compile: CompileOptions {
            allow_dangerous_html: true,
            allow_dangerous_protocol: true,
            ..CompileOptions::default()
        },
        ..Options::default()
    };
    let html = to_html_with_options(&source, &options).expect("CommonMark has no syntax errors");
    io::stdout().write_all(html.as_bytes())
}
