# Samples

Part of the [design brief](README.md). Illustrative only. The fences are tagged `rust` for highlighting.

## Owned values: an expression calculator

The [calculator case](../tests/cases/programs/calc/) shows how to parse and evaluate expressions using owned values. For C entry points, see [`export c fn` and `c fn`](c-abi.md#being-called-from-c).

## Handle maps and handles: an LRU cache

The [LRU case](../tests/cases/programs/lru/) is a cache whose entries are a list linked by handles in a `std::HandleMap`, found by key through a `Map`. Its tests cover a hit, a miss, the order of eviction and an update.

## Tasks and effects

```rust
import std
import std::http
import app::images

fn fetch_all(urls: []String, client: http::Client, io: std::Io) List<Page>!std::IoError {
    var pages = List<Page>.new()
    taskgroup (io) {  // a thread for each fetch
        for url in urls {
            pages->push(try spawn fetch(url, client, io))  // the task borrows url and client until the `}`: no clone
        }
    }  // the first error cancels the rest and returns; else the pages, in spawn order
    return pages
}

fn thumbnails(
    urls: []String,
    client: http::Client,
    io: std::Io,
) List<images::Image>!std::IoError {
    let photos: List<Page> = try fetch_all(urls, client, io)  // network: runs on io
    let cpu: std::Cpu = io.cpu()
    var thumbs = List<images::Image>.new()
    taskgroup (cpu) {  // compute: bounded to cpu.parallelism() running tasks
        for photo in photos {
            if photo.status == 200 {  // a status is data: a 404's body is no photo
                thumbs->push(spawn images::resize(photo.body))  // the task borrows the body; resize can't fail
            }
        }
    }
    return thumbs
}

// A page as `fetch` gives it: a 404 is a page too, and its status says so.
struct Page {
    url: String,
    status: u16,
    body: String,
}

// The page at `url`, its head and its body within five seconds.
fn fetch(url: String, client: http::Client, io: std::Io) Page!std::IoError {
    let io_request: std::Io = io.within(5s)  // five seconds from here, for the head and the body
    let request = http::ClientRequest.new(http::Method.Get, url.clone())
    var response: http::ClientResponse = try client.send(request, io_request)  // returns at the head
    let body: String = try response.body->read_all(1024 * 1024, io_request)
    return Page{ url: url.clone(), status: response.status, body: own body }
}

fn main(io: std::Io) !std::IoError {  // start-up gives io; compute derives io.cpu() where needed
    let client = http::Client.new(http::ClientConfig.standard())  // one for the program, borrowed by every fetch
    try run(client, io)
}
```

The case `tests/cases/concurrency/spawn_borrows_gallery` exercises `fetch_all`, `thumbnails` and `fetch` with a stand-in `images` module. It serves the pages it fetches with `http::serve` ([HTTP](http.md)), at 127.0.0.1.

## Strings: a column-aligned report

```rust
import std::math
import std::utf8

struct Row {
    name: String,
    qty: u32,
}

// The rows as a table: names on the left, counts on the right.
fn table(rows: []Row) String {
    let name_head = "item"
    let qty_head = "qty"
    var name_w: usize = name_head.len()  // each width starts at its header's and grows to the widest cell
    var qty_w: usize = qty_head.len()
    for row in rows {
        name_w = math::max(name_w, utf8::count(row.name))
        qty_w = math::max(qty_w, "${row.qty}".len())
    }
    var out = ""
    out->append("${name_head:<name_w$}  ${qty_head:>qty_w$}\n")  // a width is a name with `$`; the side is `<` or `>`
    for row in rows {
        out->append("${row.name:<name_w$}  ${row.qty:>qty_w$}\n")
    }
    return out
}
```

Like interpolation, `utf8::count` counts code points, not bytes or terminal columns. The headers and decimal digits are ASCII, so their byte counts suffice. See `tests/cases/tooling/report`.
