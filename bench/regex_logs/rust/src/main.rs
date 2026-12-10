use regex::bytes::Regex;
use std::{collections::HashMap, env, fs, process::ExitCode, thread};

const LINE: &str = r#"\A[!-~]+ [!-~]+ [!-~]+ \[[0-9]{2}/[A-Za-z]{3}/[0-9]{4}:(?P<hour>[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9] [+-][0-9]{4}\] "[!#$%&'*+.^_\x60|~0-9A-Za-z-]+ (?P<path>(?:[!#-\x5b\x5d-~]|\\[!-~])+) HTTP/[0-9]+\.[0-9]+" (?P<class>[1-5])[0-9]{2} (?P<bytes>[0-9]{1,10}|-) "(?:[ -!#-\x5b\x5d-~]|\\[ -~])*" "(?P<agent>(?:[ -!#-\x5b\x5d-~]|\\[ -~])*)"\z"#;
const BOT: &str = r"(?i)bot|crawler|spider";

#[derive(Default)]
struct Totals<'a> {
    requests: [u64; 6],
    bytes: [u64; 6],
    hours: [u64; 24],
    paths: HashMap<&'a str, u64>,
    bots: u64,
    malformed: u64,
}

struct Fields {
    class: usize,
    hour: usize,
    bytes: usize,
    path: usize,
    agent: usize,
}

impl Fields {
    fn resolve(re: &Regex) -> Self {
        let index = |name| re.capture_names().position(|n| n == Some(name)).unwrap();
        Self {
            class: index("class"),
            hour: index("hour"),
            bytes: index("bytes"),
            path: index("path"),
            agent: index("agent"),
        }
    }
}

fn scan<'a>(mut data: &'a [u8], line: Regex, bot: Regex, f: &Fields) -> Totals<'a> {
    let mut t = Totals::default();
    let mut captures = line.capture_locations();
    while !data.is_empty() {
        let text;
        if let Some(end) = data.iter().position(|&b| b == b'\n') {
            let first = &data[..end];
            text = first.strip_suffix(b"\r").unwrap_or(first);
            data = &data[end + 1..];
        } else {
            text = data;
            data = &[];
        }
        if line.captures_read(&mut captures, text).is_none() {
            t.malformed += 1;
            continue;
        }
        // These named groups accept only ASCII.
        let capture = |group| {
            let (start, end) = captures.get(group).unwrap();
            std::str::from_utf8(&text[start..end]).unwrap()
        };
        let class: usize = capture(f.class).parse().unwrap();
        let hour: usize = capture(f.hour).parse().unwrap();
        t.requests[class] += 1;
        t.bytes[class] += capture(f.bytes).parse().unwrap_or(0);
        t.hours[hour] += 1;
        *t.paths.entry(capture(f.path)).or_default() += 1;
        if bot.is_match(capture(f.agent).as_bytes()) {
            t.bots += 1;
        }
    }
    t
}

impl<'a> Totals<'a> {
    fn merge(&mut self, part: Self) {
        for i in 1..self.requests.len() {
            self.requests[i] += part.requests[i];
            self.bytes[i] += part.bytes[i];
        }
        for (total, n) in self.hours.iter_mut().zip(part.hours) {
            *total += n;
        }
        for (path, n) in part.paths {
            *self.paths.entry(path).or_default() += n;
        }
        self.bots += part.bots;
        self.malformed += part.malformed;
    }

    fn report(self) {
        for i in 1..self.requests.len() {
            println!("status {i}xx {} {}", self.requests[i], self.bytes[i]);
        }
        let mut paths: Vec<_> = self.paths.into_iter().collect();
        paths.sort_unstable_by(|(a, x), (b, y)| y.cmp(x).then_with(|| a.cmp(b)));
        for (path, n) in paths.into_iter().take(20) {
            println!("path {path} {n}");
        }
        for (hour, n) in self.hours.into_iter().enumerate() {
            println!("hour {hour} {n}");
        }
        println!("bots {}\nmalformed {}", self.bots, self.malformed);
    }
}

fn analyse(data: &[u8], workers: usize) -> Totals<'_> {
    let line = Regex::new(LINE).unwrap();
    let bot = Regex::new(BOT).unwrap();
    let fields = &Fields::resolve(&line);
    if workers == 1 {
        return scan(data, line, bot, fields);
    }
    thread::scope(|scope| {
        let mut start = 0;
        let mut parts = Vec::new();
        for i in 1..=workers {
            let mut end = i * data.len() / workers;
            while end > 0 && end < data.len() && data[end - 1] != b'\n' {
                end += 1;
            }
            if end > start {
                let chunk = &data[start..end];
                let (line, bot) = (line.clone(), bot.clone());
                parts.push(scope.spawn(move || scan(chunk, line, bot, fields)));
                start = end;
            }
        }
        let mut total = Totals::default();
        for part in parts {
            total.merge(part.join().unwrap());
        }
        total
    })
}

fn main() -> ExitCode {
    let args: Vec<_> = env::args_os().collect();
    if args.len() != 2 {
        eprintln!("usage: regex_logs FILE");
        return ExitCode::from(2);
    }
    let workers = if let Some(value) = env::var_os("REGEX_LOGS_WORKERS") {
        match value
            .to_str()
            .filter(|s| s.bytes().all(|b| b.is_ascii_digit()))
            .and_then(|s| s.parse().ok())
        {
            Some(n @ 1..=65536) => n,
            _ => {
                eprintln!("REGEX_LOGS_WORKERS must be in 1..65536");
                return ExitCode::from(2);
            }
        }
    } else {
        thread::available_parallelism().map_or(1, |n| n.get())
    };
    match fs::read(&args[1]) {
        Ok(data) => analyse(&data, workers).report(),
        Err(err) => {
            eprintln!("regex_logs: {err}");
            return ExitCode::FAILURE;
        }
    }
    ExitCode::SUCCESS
}
