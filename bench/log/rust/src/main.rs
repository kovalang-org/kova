use std::{env, io, thread};
use tracing::{Level, debug, info, info_span};
use tracing_microjson::JsonLayer;
use tracing_subscriber::{fmt::time::UtcTime, prelude::*};

fn main() {
    let args: Vec<_> = env::args().collect();
    let row = args[2].as_str();
    let n: usize = args[3].parse().unwrap();
    let timer = UtcTime::new(time::macros::format_description!(
        "[year]-[month]-[day]T[hour]:[minute]:[second].[subsecond digits:3]Z"
    ));
    if args[1] == "microjson" {
        tracing_subscriber::registry()
            .with(tracing_subscriber::filter::LevelFilter::INFO)
            .with(
                JsonLayer::new(io::stderr)
                    .with_timer(timer)
                    .with_target(false),
            )
            .init();
    } else {
        let sub = tracing_subscriber::fmt()
            .with_max_level(Level::INFO)
            .with_writer(io::stderr)
            .with_target(false)
            .with_timer(timer);
        if row == "text" {
            sub.with_ansi(false).init();
        } else {
            sub.json().with_span_list(false).init();
        }
    }
    let _span =
        (row == "shared").then(|| info_span!("request", service = "api", shard = 7).entered());
    let run = |start, end| {
        for id in start..end {
            let ms = id as f64 + 0.25;
            if row == "skip" {
                debug!(path = "/items", id, ms, "served");
            } else {
                info!(path = "/items", id, ms, "served");
            }
        }
    };
    if row == "many" {
        thread::scope(|s| {
            for i in 0..8 {
                s.spawn(move || run(i * n / 8, (i + 1) * n / 8));
            }
        });
    } else {
        run(0, n);
    }
}
