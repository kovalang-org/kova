use std::path::Path;

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub enum Lang {
    C,
    Cpp,
    Go,
    Rust,
    Zig,
    Python,
    JavaScript,
    TypeScript,
    Java,
    Kova,
    Shell,
    Markdown,
    Json,
    Yaml,
    Toml,
    Html,
    Css,
    Lua,
    Ruby,
    Sql,
}

impl Lang {
    pub fn of(path: &Path) -> Option<Self> {
        use Lang::*;
        Some(match path.extension()?.to_str()? {
            "c" | "h" => C,
            "cpp" | "cc" | "cxx" | "hpp" | "hh" | "hxx" => Cpp,
            "go" => Go,
            "rs" => Rust,
            "zig" => Zig,
            "py" | "pyw" => Python,
            "js" | "mjs" | "cjs" | "jsx" => JavaScript,
            "ts" | "mts" | "cts" | "tsx" => TypeScript,
            "java" => Java,
            "kova" => Kova,
            "sh" | "bash" | "zsh" => Shell,
            "md" | "markdown" => Markdown,
            "json" => Json,
            "yaml" | "yml" => Yaml,
            "toml" => Toml,
            "html" | "htm" => Html,
            "css" => Css,
            "lua" => Lua,
            "rb" => Ruby,
            "sql" => Sql,
            _ => return None,
        })
    }

    pub fn name(self) -> &'static str {
        use Lang::*;
        match self {
            C => "C",
            Cpp => "C++",
            Go => "Go",
            Rust => "Rust",
            Zig => "Zig",
            Python => "Python",
            JavaScript => "JavaScript",
            TypeScript => "TypeScript",
            Java => "Java",
            Kova => "Kova",
            Shell => "Shell",
            Markdown => "Markdown",
            Json => "JSON",
            Yaml => "YAML",
            Toml => "TOML",
            Html => "HTML",
            Css => "CSS",
            Lua => "Lua",
            Ruby => "Ruby",
            Sql => "SQL",
        }
    }

    fn rules(self) -> Rules {
        use Lang::*;
        match self {
            C | Cpp | JavaScript | TypeScript | Java => Rules {
                line: b"//",
                open: b"/*",
                close: b"*/",
                ..Rules::default()
            },
            Go => Rules {
                line: b"//",
                open: b"/*",
                close: b"*/",
                quotes: b"\"'`",
                ..Rules::default()
            },
            Rust => Rules {
                line: b"//",
                open: b"/*",
                close: b"*/",
                nested: true,
                ..Rules::default()
            },
            Zig => Rules {
                line: b"//",
                ..Rules::default()
            },
            Kova => Rules {
                line: b"//",
                triple: b"\"",
                ..Rules::default()
            },
            Python | Toml => Rules {
                line: b"#",
                triple: b"\"'",
                ..Rules::default()
            },
            Yaml | Ruby => Rules {
                line: b"#",
                ..Rules::default()
            },
            Shell => Rules {
                line: b"#",
                quotes: b"\"'`",
                ..Rules::default()
            },
            Html => Rules {
                open: b"<!--",
                close: b"-->",
                ..Rules::default()
            },
            Markdown => Rules {
                open: b"<!--",
                close: b"-->",
                quotes: b"`",
                ..Rules::default()
            },
            Json => Rules {
                quotes: b"\"",
                ..Rules::default()
            },
            Css => Rules {
                open: b"/*",
                close: b"*/",
                ..Rules::default()
            },
            Lua => Rules {
                line: b"--",
                ..Rules::default()
            },
            Sql => Rules {
                line: b"--",
                open: b"/*",
                close: b"*/",
                nested: true,
                ..Rules::default()
            },
        }
    }

    fn hash_boundary(self, line: &[u8], i: usize) -> bool {
        if i == 0 {
            return true;
        }
        match self {
            Lang::Shell => space(line[i - 1]) || b";|&()<>".contains(&line[i - 1]),
            Lang::Yaml => space(line[i - 1]),
            _ => true,
        }
    }
}

struct Rules {
    line: &'static [u8],
    open: &'static [u8],
    close: &'static [u8],
    quotes: &'static [u8],
    triple: &'static [u8],
    nested: bool,
}

impl Default for Rules {
    fn default() -> Self {
        Self {
            line: b"",
            open: b"",
            close: b"",
            quotes: b"\"'",
            triple: b"",
            nested: false,
        }
    }
}

#[derive(Debug, Default, Eq, PartialEq)]
pub struct Counts {
    pub files: u64,
    pub blank: u64,
    pub comment: u64,
    pub code: u64,
}

impl Counts {
    pub fn add(&mut self, src: &Self) {
        self.files += src.files;
        self.blank += src.blank;
        self.comment += src.comment;
        self.code += src.code;
    }
}

#[derive(Default)]
struct Lexer {
    raw_end: Vec<u8>,
    depth: usize,
    width: usize,
    long_width: usize,
    quote: u8,
    escapes: bool,
    across_lines: bool,
    in_tag: bool,
}

fn space(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\r' | 11 | 12)
}

fn at(line: &[u8], i: usize, marker: &[u8]) -> bool {
    !marker.is_empty() && line[i..].starts_with(marker)
}

fn lua_delimiter(line: &[u8], start: usize, bracket: u8) -> Option<usize> {
    if line.get(start) != Some(&bracket) {
        return None;
    }
    let mut i = start + 1;
    while line.get(i) == Some(&b'=') {
        i += 1;
    }
    (line.get(i) == Some(&bracket)).then_some(i - start + 1)
}

fn directive(line: &[u8], marker: &[u8]) -> bool {
    line.strip_prefix(marker)
        .is_some_and(|rest| rest.is_empty() || space(rest[0]))
}

fn triplet(line: &[u8], i: usize) -> bool {
    i + 2 < line.len() && line[i] == line[i + 1] && line[i] == line[i + 2]
}

impl Lexer {
    // Return the length of the raw opener, or zero. Build the closing marker once.
    fn raw_open(&mut self, lang: Lang, line: &[u8], start: usize) -> usize {
        if lang == Lang::Rust && line[start] == b'r' {
            let mut end = start + 1;
            while line.get(end) == Some(&b'#') {
                end += 1;
            }
            if line.get(end) == Some(&b'"') {
                self.raw_end.push(b'"');
                self.raw_end.extend_from_slice(&line[start + 1..end]);
                return end - start + 1;
            }
        } else if lang == Lang::Cpp && at(line, start, br#"R""#) {
            let name = start + 2;
            for end in name..line.len().min(name + 17) {
                let b = line[end];
                if b == b'(' {
                    self.raw_end.push(b')');
                    self.raw_end.extend_from_slice(&line[name..end]);
                    self.raw_end.push(b'"');
                    return end - start + 1;
                }
                if space(b) || matches!(b, b')' | b'\\') {
                    break;
                }
            }
        }
        0
    }

    fn scan_line(&mut self, row: &mut Counts, lang: Lang, r: &Rules, line: &[u8]) {
        use Lang::*;
        if lang == Ruby && self.quote == 0 {
            if self.depth > 0 {
                row.comment += 1;
                if directive(line, b"=end") {
                    self.depth = 0;
                }
                return;
            }
            if directive(line, b"=begin") {
                self.depth = 1;
                row.comment += 1;
                return;
            }
        }
        let mut code = self.quote != 0
            || !self.raw_end.is_empty()
            || (self.long_width != 0 && self.depth == 0);
        let mut comment = self.depth != 0;
        let mut continued = false;
        let mut i = 0;
        while i < line.len() {
            let b = line[i];
            if !self.raw_end.is_empty() {
                if at(line, i, &self.raw_end) {
                    i += self.raw_end.len();
                    self.raw_end.clear();
                } else {
                    i += 1;
                }
                continue;
            }
            if self.long_width != 0 {
                if lua_delimiter(line, i, b']') == Some(self.long_width) {
                    i += self.long_width;
                    self.long_width = 0;
                    self.depth = 0;
                } else {
                    i += 1;
                }
                continue;
            }
            if self.depth > 0 {
                if at(line, i, r.close) {
                    self.depth -= 1;
                    i += r.close.len();
                } else if r.nested && at(line, i, r.open) {
                    self.depth += 1;
                    i += r.open.len();
                } else {
                    i += 1;
                }
                continue;
            }
            if self.quote != 0 {
                if self.escapes && b == b'\\' {
                    if i + 1 == line.len() {
                        continued = true;
                        break;
                    }
                    i += 2;
                } else if b == self.quote && (self.width == 1 || triplet(line, i)) {
                    i += self.width;
                    self.quote = 0;
                } else {
                    i += 1;
                }
                continue;
            }
            if at(line, i, r.open) {
                comment = true;
                self.depth = 1;
                i += r.open.len();
                continue;
            }
            if at(line, i, r.line) && lang.hash_boundary(line, i) {
                comment = true;
                if lang == Lua {
                    if let Some(width) = lua_delimiter(line, i + 2, b'[') {
                        self.long_width = width;
                        self.depth = 1;
                        i += 2 + width;
                        continue;
                    }
                }
                break;
            }
            if space(b) {
                i += 1;
                continue;
            }
            code = true;
            let raw = self.raw_open(lang, line, i);
            if raw != 0 {
                i += raw;
                continue;
            }
            if lang == Lua && b == b'[' {
                if let Some(width) = lua_delimiter(line, i, b'[') {
                    self.long_width = width;
                    i += width;
                    continue;
                }
            }
            if lang == Zig && at(line, i, br"\\") {
                break;
            }
            if lang == Html {
                if b == b'<' {
                    self.in_tag = true;
                }
                if b == b'>' {
                    self.in_tag = false;
                }
            }
            let template = b == b'`' && matches!(lang, JavaScript | TypeScript);
            let lifetime = lang == Rust
                && b == b'\''
                && !(i + 2 < line.len() && (line[i + 2] == b'\'' || line[i + 1] == b'\\'));
            if (r.quotes.contains(&b) || template) && !lifetime && (lang != Html || self.in_tag) {
                self.quote = b;
                self.width =
                    if (r.triple.contains(&b) || (lang == Java && b == b'"')) && triplet(line, i) {
                        3
                    } else {
                        1
                    };
                self.escapes = !(lang == Go && b == b'`')
                    && !(matches!(lang, Shell | Toml) && b == b'\'')
                    && !matches!(lang, Html | Sql);
                self.across_lines = self.width == 3
                    || template
                    || (lang == Go && b == b'`')
                    || matches!(lang, Html | Shell | Sql | Ruby)
                    || (lang == Rust && b == b'"');
                i += self.width;
            } else if lang == Shell && b == b'\\' && i + 1 < line.len() {
                i += 2;
            } else {
                i += 1;
            }
        }
        if !self.across_lines && !continued {
            self.quote = 0;
        }
        if code {
            row.code += 1;
        } else if comment {
            row.comment += 1;
        } else {
            row.blank += 1;
        }
    }
}

pub fn count(lang: Lang, input: &[u8]) -> Counts {
    let mut row = Counts {
        files: 1,
        ..Counts::default()
    };
    let mut lexer = Lexer::default();
    let r = lang.rules();
    for chunk in input.split_inclusive(|&b| b == b'\n') {
        let line = match chunk.strip_suffix(b"\n") {
            Some(l) => l.strip_suffix(b"\r").unwrap_or(l),
            None => chunk,
        };
        lexer.scan_line(&mut row, lang, &r, line);
    }
    row
}
