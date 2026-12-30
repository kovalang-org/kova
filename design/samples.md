# Samples

Part of the [design brief](README.md). The examples below come from runnable cases. The fences are tagged `rust` for highlighting.

## Owned values: an expression calculator

The [calculator case](../tests/cases/programs/calc/) shows how to parse and evaluate expressions using owned values. For C entry points, see [`export c fn` and `c fn`](c-abi.md#being-called-from-c).

## Handle maps and handles: an LRU cache

The [LRU case](../tests/cases/programs/lru/) is a cache whose entries are a list linked by handles in a `std::HandleMap`, found by key through a `Map`. Its tests cover a hit, a miss, the order of eviction and an update.

## Tasks and effects

Fetch the pages concurrently, then resize the images in parallel. If a fetch fails, `try spawn` cancels the other fetches. An HTTP 404 is a response, not a task failure.

```rust
import std
import std::http
import gallery::images

fn fetch_all(urls: []String, client: http::Client, io: std::Io) List<Page>!std::IoError {
    var pages = List<Page>.new()
    taskgroup (io) {  // an I/O task for each fetch
        for url in urls {
            pages->push(try spawn fetch(url, client, io))  // spawn borrows url and client until the group ends
        }
    }  // wait for all tasks, then return the first error or push the pages in spawn order
    return pages
}

fn thumbnails(urls: []String, client: http::Client, io: std::Io) List<images::Image>!std::IoError {
    let photos: List<Page> = try fetch_all(urls, client, io)  // network: runs on io
    let cpu: std::Cpu = io.cpu()
    var thumbs = List<images::Image>.new()
    taskgroup (cpu) {  // at most cpu.parallelism() tasks run at once
        for photo in photos {
            if photo.status == 200 {  // skip missing pages and other non-200 responses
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

fn fetch(url: String, client: http::Client, io: std::Io) Page!std::IoError {
    let io_request: std::Io = io.within(5s)  // five seconds from here, for the head and the body
    let request = http::ClientRequest.new(http::Method.Get, url.clone())
    var response: http::ClientResponse = try client.send(request, io_request)  // returns at the head
    let body: String = try response.body->read_all(1024 * 1024, io_request)
    return Page{ url: url.clone(), status: response.status, body: own body }
}
```

The [gallery case](../tests/cases/concurrency/spawn_borrows_gallery/src/main.kova) exercises `fetch_all`, `thumbnails` and `fetch` with a stand-in `images` module. It serves the pages it fetches with `http::serve` ([HTTP](http.md)), at 127.0.0.1.

## Strings: a column-aligned report

```rust
import std::math
import std::unicode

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
        name_w = math::max(name_w, unicode::width(row.name))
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

The [report case](../tests/cases/tooling/report/) tests the table with both narrow and wide names. Like interpolation, [`unicode::width`](unicode.md) counts terminal columns, not bytes or code points. The headers and decimal digits are ASCII, so their byte counts suffice.
