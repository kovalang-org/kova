---
id: csv-files
title: CSV files
section: recipes
summary: Read, filter and write CSV rows and flat structs with std::csv
aliases: [csv, tsv, spreadsheet, delimiter, separator, read_row, write_row]
---

# CSV files

`std::csv` reads one row at a time from a `std::Reader` and writes to a `std::Writer`. Give one separator byte: `','`, `';'`, `'\t'`. A quote, CR or LF panics. `try` passes on the same error type: handle file, read and write errors separately.

## Import

Check required names up front: `row.read` only checks when there's a row, and a renamed column with a default silently gets that default on every row. Match names exactly. Extra columns, even repeated ones, are ignored. Here a bad width or value costs one row; other read failures stop the import.

```kova
import std
import std::csv
import std::fs
import std::serde
import std::stderr
import std::time

struct Date implements serde::Deserialize {
    day: time::DateTime,
}

fn Date.deserialize(d: mut serde::Deserializer) Date!serde::DeserializeError {
    let text: String = try d->read_text()
    let day: ?time::DateTime = time::DateTime.parse("${text}T00:00:00Z")
    if day == null {
        return serde::invalid("expected YYYY-MM-DD")
    }
    return Date{ day: day }
}

enum Status implements serde::Deserialize {
    Paid #value("paid"),
    Due #value("due"),
}

struct Order implements serde::Deserialize {
    id: u64 #key("id"),
    customer: String #key("name"),
    date: Date #key("date"),
    status: Status #key("status"),
    amount: ?f64 #key("amount"),
    note: String = "" #key("note"),
}

fn main(args: []String, io: std::Io) u8!csv::ReadError {
    if args.len() < 2 {
        return 0
    }
    let file: fs::FileReader!std::IoError = fs::FileReader.open(args[1], io)
    if file.error != null {
        stderr::print("${file.error}\n", io)
        return 1
    }
    var rows = csv::Reader<fs::FileReader>.new(own file, ',')
    let header: csv::Header = try rows->read_header(io)
    for name in ["id", "name", "date", "status", "amount"] {
        try header.column(name)
    }
    for {
        let row: ?csv::Row!csv::ReadError = rows->read_row(io)
        if row.error != null {
            match row.error.fault {
                csv::Fault.Width => {
                    stderr::print("${row.error}\n", io)
                    continue
                }
                _ => return row.error
            }
        }
        if row == null {
            break
        }
        let order: Order!csv::ReadError = row.read<Order>(header)
        if order.error != null {
            stderr::print("${order.error}\n", io)
            continue
        }
        if order.id == 0 {
            stderr::print("line ${row.line()}: zero id\n", io)
            continue
        }
        stderr::print("${order.id}: ${order.customer}\n", io)
    }
    return 0
}
```

- Use flat structs. Custom scalars read one cell, as `Date` does. Struct text must be UTF-8 and the result owns it. An empty cell is null for `?T`, `""` for `String`, an error for numbers and `bool` (`true` or `false`). No trimming. Float fields use `f32.parse` or `f64.parse` on the cell text.
- The first nonblank row sets the width. `rows->accept_uneven_rows()` pads missing cells and drops extra cells only if all are empty. This can hide a truncated last row. Even strict reading can't detect a cut inside unquoted text.
- Errors give physical line and byte from one. A timeout or cancellation can resume with fresh `io`. Syntax and permanent stream errors repeat: don't retry them.

## Uploads and downloads

An HTTP request body is already a reader. Parse it directly rather than reading the upload into a string first. `decompress_body` limits the whole decoded upload to 1 MiB, even for plain CSV. Use one deadline for all rows. Answer 408 yourself when it expires: HTTP knows its own idle timeout, not the handler's deadline. Pass other body errors back to HTTP so an oversized upload gets a 413 rather than a CSV syntax error.

```kova
import std
import std::csv
import std::http

pub fn upload(
    req: own http::Request,
    timeout: std::Duration,
    io: std::Io,
) http::Response!std::IoError {
    try req->decompress_body(1 << 20)
    let io_upload: std::Io = io.within(timeout)
    var rows = csv::Reader<http::Body>.new(own req.body, ',')
    var count: usize = 0
    for {
        let row: ?csv::Row!csv::ReadError = rows->read_row(io_upload)
        if row.error != null {
            match row.error.fault {
                csv::Fault.Io => {
                    if row.error.fault.cause == std::IoError.TimedOut {
                        return http::Response.empty(408)
                    }
                    return row.error.fault.cause
                }
                _ => return http::Response.text(400, "Invalid CSV")
            }
        }
        if row == null {
            return http::Response.text(200, "rows: ${count}\n")
        }
        count += 1
    }
}
```

Test the two limits separately. The handler takes its timeout as the routes' application value.

```kova test
import std
import std::http
import std::httptest
import std::testing

test "CSV upload limits" (sim: testing::World) {
    var routes = http::Routes<std::Duration>.new()
    routes->add(http::Method.Post, "/", upload)
    let small = http::ClientRequest.text(http::Method.Post, "http://example.test/", "a,b\n")
    let large = http::ClientRequest.text(
        http::Method.Post,
        "http://example.test/",
        "x".repeat((1 << 20) + 1),
    )
    testing::expect((try httptest::call(routes, 30s, small, sim.io())).body == "rows: 1\n")
    testing::expect((try httptest::call(routes, 0s, small, sim.io())).status == 408)
    testing::expect((try httptest::call(routes, 30s, large, sim.io())).status == 413)
}
```

For CSV text you already have, give the string to `stream::MemoryReader`. To return a small CSV, write into a `stream::MemoryWriter` and finish the CSV writer before taking the bytes. The 1 MiB output limit includes quoting and line endings. A write past it can fail at `finish` when CSV flushes the last rows.

```kova
import std
import std::csv
import std::http
import std::stream

pub fn read_names(text: own String, io: std::Io) List<String>!csv::ReadError {
    let source = stream::MemoryReader.from_string(own text)
    var rows = csv::Reader<stream::MemoryReader>.new(own source, ',')
    let header: csv::Header = try rows->read_header(io)
    let column: usize = try header.column("name")
    var result = List<String>.new()
    for let row = try rows->read_row(io) {
        result->push(row.field(column).clone())
    }
    return result
}

pub fn download(names: []String, io: std::Io) http::Response!csv::WriteError {
    let sink = stream::MemoryWriter.new(1 << 20)
    var out = csv::Writer<stream::MemoryWriter>.new(own sink, ',')
    try out->write_row(["name"], io)
    for name in names {
        try out->write_row([name], io)
    }
    var body: stream::MemoryWriter = try (own out).finish(io)
    return http::Response.bytes(200, "text/csv", body->take_bytes())
}
```

## Filter

Look up a column once. `header.column` needs exactly one match. The header owns its names. A row borrows arbitrary bytes until the next read; clone a cell to keep it. Indices start at zero. Call `read_header` first: it fails with `NoHeader` on an empty file and panics after a row. Without a header, call `read_row` from the start.

```kova
import std
import std::csv
import std::fs
import std::stderr

fn main(io: std::Io) u8!csv::WriteError {
    var rows = csv::Reader<fs::FileReader>.new(fs::FileReader.stdin(io), ',')
    let header: csv::Header!csv::ReadError = rows->read_header(io)
    if header.error != null {
        if header.error.fault == csv::Fault.NoHeader {
            return 0
        }
        stderr::print("${header.error}\n", io)
        return 1
    }
    let status: usize!csv::ReadError = header.column("status")
    if status.error != null {
        stderr::print("${status.error}\n", io)
        return 1
    }
    var out = csv::Writer<fs::FileWriter>.new(fs::FileWriter.stdout(io), ',')
    try out->write_row(header.names(), io)
    for {
        let row: ?csv::Row!csv::ReadError = rows->read_row(io)
        if row.error != null {
            (own out).discard()
            stderr::print("${row.error}\n", io)
            return 1
        }
        if row == null {
            break
        }
        if row.field(status) == "paid" {
            for i in 0..<row.len() {
                try out->write_cell(row.field(i), io)
            }
            try out->end_row(io)
        }
    }
    try (own out).finish(io)
    return 0
}
```

`write_cell` borrows the cell only for the call and preserves its bytes, just like `write_row`. `end_row` checks the width. The writer holds the whole row in memory until it ends. End it before `write_row`, `write` or `finish`; `discard` can drop an unfinished row. A stop before a call accepts nothing: retry that call with fresh `io`. A stream error during a flush sticks: discard the writer, don't send the row again. This applies to `write_row` too.

LF and CRLF can mix; the final line end is optional. Blank lines are skipped; `""` is one empty cell. A lone CR outside quotes fails. Inside quotes, separators and line ends are data and `""` means one quote. `5" pipe` is text; `1, "Smith"` and `"a" x` fail. An initial UTF-8 mark is skipped; save UTF-16 as UTF-8 first. Limit: 16 MiB per row including 24 bytes per cell.

## Merge columns

Given matching rows from two readers, write the first row's columns followed by the second row's. Neither row needs a copy. Write the combined header in the same order.

```kova
import std
import std::csv
import std::fs

pub fn merge(
    out: mut csv::Writer<fs::FileWriter>,
    left: csv::Row,
    right: csv::Row,
    io: std::Io,
) !csv::WriteError {
    for i in 0..<left.len() {
        try out->write_cell(left.field(i), io)
    }
    for i in 0..<right.len() {
        try out->write_cell(right.field(i), io)
    }
    try out->end_row(io)
}
```

## Export

Write names first, even for an empty export. `write` places fields by those names, not declaration order. `write_row` takes `[]String` in column order and can write headerless data. Zero cells, a change of width, a `write` before the first row or a key without exactly one matching column panics.

```kova
import std
import std::csv
import std::fs
import std::serde
import std::stderr

struct Order implements serde::Serialize {
    id: u64 #key("id"),
    customer: String #key("name"),
    amount: ?f64 #key("amount"),
}

fn write_orders(draft: own fs::Draft, orders: []Order, io: std::Io) fs::Draft!csv::WriteError {
    var out = csv::Writer<fs::Draft>.new(own draft, ',')
    try out->write_row(["name", "id", "amount"], io)
    for order in orders {
        try out->write(order, io)
    }
    return try (own out).finish(io)
}

fn main(args: []String, io: std::Io) u8!std::IoError {
    if args.len() < 2 {
        return 0
    }
    let orders: [_]Order = [Order{ id: 7, customer: "Lee, Jo", amount: null }]
    let draft: fs::Draft!csv::WriteError = write_orders(try fs::Draft.open(args[1], io), orders, io)
    if draft.error != null {
        stderr::print("${draft.error}\n", io)
        return 1
    }
    try (own draft).finish(io)
    return 0
}
```

The first `finish` flushes CSV and returns the draft. The second publishes the complete file in place of the old one. Before returning an exit status with an open writer, finish it or discard it (`(own out).discard().discard()` for a draft).

**Null, omitted fields and empty text all write an empty cell.** A bad value fails before writing the row. `write_row` preserves bytes. The writer quotes separators, quotes and line ends, doubles quotes and ends rows with LF.

**Spreadsheet formulas:** quoting doesn't stop a spreadsheet from running cells starting with `=`, `+`, `-` or `@`. CSV doesn't change them. Apply your own policy before exporting untrusted data.
