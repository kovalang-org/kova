use serde::{Deserialize, Serialize};
use std::{env, error::Error, fs::File};

const BUFFER: usize = 65536;

#[derive(Deserialize)]
struct City {
    #[serde(rename = "Population")]
    population: Option<i64>,
    #[serde(rename = "Latitude")]
    latitude: f64,
}

#[derive(Deserialize)]
struct Play {
    offscore: i64,
    defscore: i64,
}

#[derive(Deserialize, Serialize)]
struct Item<'a> {
    id: i64,
    status: &'a str,
    name: &'a str,
    note: &'a str,
    unit: &'a str,
    amount: i64,
}

#[derive(Deserialize, Serialize)]
struct OwnedItem {
    id: i64,
    status: String,
    name: String,
    note: String,
    unit: String,
    amount: i64,
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<_> = env::args().skip(1).collect();
    let (lane, op, path) = (args[0].as_str(), args[1].as_str(), &args[2]);
    let mut rows = 0usize;
    let mut total = 0i64;
    if op.starts_with("write") {
        let file = File::create(path)?;
        let pairs = args[3].parse::<usize>()?;
        let header = &args[4..10];
        let data = [&args[10..16], &args[16..22]];
        if op == "write-struct" {
            let items = data.map(|r| OwnedItem {
                id: r[0].parse().unwrap(),
                status: r[1].clone(),
                name: r[2].clone(),
                note: r[3].clone(),
                unit: r[4].clone(),
                amount: r[5].parse().unwrap(),
            });
            let mut w = csv::WriterBuilder::new()
                .buffer_capacity(BUFFER)
                .from_writer(file);
            for _ in 0..pairs {
                for item in &items {
                    w.serialize(item)?;
                    rows += 1;
                    total += item.id + item.amount;
                }
            }
            w.flush()?;
        } else if lane == "csv" {
            let data = data.map(csv::ByteRecord::from);
            let mut w = csv::WriterBuilder::new()
                .buffer_capacity(BUFFER)
                .from_writer(file);
            w.write_record(header)?;
            for _ in 0..pairs {
                for cells in &data {
                    w.write_byte_record(cells)?;
                    rows += 1;
                    total += cells.len() as i64;
                }
            }
            w.flush()?;
        } else {
            let mut w = simd_csv::WriterBuilder::new()
                .buffer_capacity(BUFFER)
                .from_writer(file);
            w.write_record(header)?;
            for _ in 0..pairs {
                for cells in data {
                    w.write_record(cells)?;
                    rows += 1;
                    total += cells.len() as i64;
                }
            }
            w.flush()?;
        }
    } else if op == "struct" {
        let mut reader = csv::ReaderBuilder::new()
            .buffer_capacity(BUFFER)
            .from_path(path)?;
        macro_rules! read_structs {
            ($headers:ident, $record:ident, $read:ident) => {{
                let header = reader.$headers()?.clone();
                let mut record = csv::$record::new();
                while reader.$read(&mut record)? {
                    total += match args[3].as_str() {
                        "cities" => {
                            let city: City = record.deserialize(Some(&header))?;
                            city.population.unwrap_or(0) + (city.latitude * 1000.0) as i64
                        }
                        "nfl" => {
                            let play: Play = record.deserialize(Some(&header))?;
                            play.offscore + play.defscore
                        }
                        _ if lane.ends_with("owned") => {
                            let item: OwnedItem = record.deserialize(Some(&header))?;
                            item.id + item.amount
                        }
                        _ => {
                            let item: Item = record.deserialize(Some(&header))?;
                            item.id + item.amount
                        }
                    };
                    rows += 1;
                }
            }};
        }
        if lane.starts_with("bytes") {
            read_structs!(byte_headers, ByteRecord, read_byte_record);
        } else {
            read_structs!(headers, StringRecord, read_record);
        }
    } else {
        let file = File::open(path)?;
        let filter = op == "filter";
        macro_rules! read_rows {
            ($lib:ident) => {{
                let mut reader = $lib::ReaderBuilder::new()
                    .buffer_capacity(BUFFER)
                    .from_reader(file);
                let mut record = $lib::ByteRecord::new();
                let col = if filter {
                    reader
                        .byte_headers()?
                        .iter()
                        .position(|s| s == args[3].as_bytes())
                        .unwrap()
                } else {
                    0
                };
                while reader.read_byte_record(&mut record)? {
                    rows += 1;
                    total += if filter {
                        i64::from(&record[col] == args[4].as_bytes())
                    } else if op == "lengths" {
                        record.iter().map(|s| s.len() as i64).sum()
                    } else {
                        record.len() as i64
                    };
                }
            }};
        }
        match lane {
            "csv" => read_rows!(csv),
            "simd" => read_rows!(simd_csv),
            "zero" => {
                let mut reader = simd_csv::ZeroCopyReaderBuilder::new()
                    .buffer_capacity(BUFFER)
                    .from_reader(file);
                let col = if filter {
                    reader
                        .byte_headers()?
                        .iter()
                        .position(|s| s == args[3].as_bytes())
                        .unwrap()
                } else {
                    0
                };
                while let Some(record) = reader.read_byte_record()? {
                    rows += 1;
                    total += if filter {
                        i64::from(record.unescape(col).unwrap().as_ref() == args[4].as_bytes())
                    } else if op == "lengths" {
                        (0..record.len())
                            .map(|i| record.unescape(i).unwrap().len() as i64)
                            .sum()
                    } else {
                        record.len() as i64
                    };
                }
            }
            _ => unreachable!(),
        }
    }
    println!("{rows} {total}");
    Ok(())
}
