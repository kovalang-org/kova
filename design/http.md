# HTTP

Part of the [design brief](README.md). Related: [Effects](effects.md) (`std::Io`, streams, `net`, cleanup and the `unfinished-writer` rule), [Security](security.md) (TLS), [Concurrency](concurrency.md) (tasks, `std::Stop`, limits), [Generics](generics.md) (function values), [Tooling](tooling.md) (tests).

## The server

```rust
struct App {
    items: std::Mutex<Items>,
    feed: Feed,
    shutdown: std::Stop,  // a handler that waits a long time watches this
}

fn main(io: std::Io) !std::IoError {
    var listener = try net::Listener.open("0.0.0.0:8080", io)
    let app = App.new(std::Stop.on([std::Signal.Interrupt, std::Signal.Terminate], io))
    http::serve(mut listener, routes(), app, http::Limits{ .. }, app.shutdown, http::report_faults_to_stderr, io)
}

fn routes() http::Routes<App> {
    var table = http::Routes<App>.new()
    table->add(http::Method.Get, "/items/{id}", get_item)
    table->add(http::Method.Post, "/items", post_item)
    table->add(http::Method.Get, "/events", events)
    return table
}

// Decided, then returned: std sends it. Reads the request only, and does no I/O of its own.
fn get_item(req: http::Request, app: App, _: std::Io) http::Response!std::IoError {
    let item = app.find(req.parameter("id"))
    if item == null {
        return http::Response.empty(404)
    }
    return http::Response.json(200, item)  // a serde::Serialize, written as JSON
}

// Reads the body, so the request is `mut`.
fn post_item(req: mut http::Request, app: App, io: std::Io) http::Response!std::IoError {
    let item = try req->read_json<Item>(64 * 1024, io)  // not JSON 415, over the limit 413, a fault 400
    if item.name.len() == 0 {
        return http::Response.text(422, "an item needs a name")
    }
    return http::Response.json(201, app.add(own item))
}

// Produced over time: a stream opened on the request, which it uses up, so the request is `own`.
fn events(req: own http::Request, app: App, io: std::Io) http::Response!std::IoError {
    let feed = app.feed.subscribe()
    var out = try http::Stream.open(own req, 200, event_stream_headers(), io)  // the 200 goes out here
    let io_live = io.until(app.shutdown)  // `io` itself stops once the client has gone
    for {
        let io_wait = io_live.within(15s)
        let event = feed.receive(io_wait)
        if event == null && io_wait.timed_out() {
            try out->write(": ping\n\n", io)
            continue
        }
        if event == null {
            return try (own out).finish(io)  // shutdown, or the feed closed
        }
        try out->write("data: ${event}\n\n", io)
    }
}

test "an unknown id is 404" (sim: testing::World) {
    let io: std::Io = sim.io()
    let request = http::ClientRequest.new(http::Method.Get, "http://shop.test/items/7")
    let got = try httptest::call(routes(), App.new(std::Stop.new()), request, io)
    testing::expect(got.status == 404)
}
```

- **`std` has HTTP.** With no package ecosystem, HTTP outside `std` means HTTP written by hand in each program. In the dry run, the pipeline's writer called `http::get` without being asked, then wrote a 60-line HTTP peer for its tests, twice. A parser in every program is a whole class of bugs: request smuggling, headers with no limit, a slow client that holds a task. Go ships `net/http` for the same reason.
- **HTTP/1.1. The server speaks plain HTTP; the client also speaks `https://`.** A server sits behind a proxy that handles TLS, and the client fetches over `std::tls` ([Security](security.md#tls)). **Nothing in the API names the connection**, so HTTP/2 can come in underneath with no change to programs, as it did in Go 1.6. HTTP/3 is not planned for `std`, because QUIC is a transport of its own.
- **A handler is a declared function, `fn(own http::Request, A, std::Io) http::Response!std::IoError`, where `A` is the program's app type. It declares the request in the mode it uses:** `req: http::Request` to read the head, `mut` to read the body, `own` to open a stream, and `_: std::Io` when it does no I/O. The table accepts all of them, because a function that borrows a parameter can stand where the function type says `own` ([Generics](generics.md)). A reviewer can tell a streaming handler from its signature, and `unused-own` and `unused-parameter` keep the signature honest.
- **When the answer is decided first and then delivered, the handler returns it as a value and `std` sends it.** The constructors are `http::Response.empty(404)`, `.text(status, text)`, `.json(status, value)` and `.bytes(status, type, bytes)`. Every exit shows its outcome on a `return` line, and a function returns once, so there is exactly one answer. The handler couldn't do anything about a failed delivery, so no `try` or `io` appears at an exit. axum, Flask and the fetch standard work the same way.
- **An answer produced over time is a stream opened on the request: `http::Stream.open(own req, status, headers, io)`.** Opening it sends the status and headers and uses up the request, so a second answer can't start and no header can be set after the body has begun. `out->write(bytes, io)` sends one piece. It isn't a body returned for `std` to run later: a struct can't hold a borrow ([Memory](memory.md)) and a `std::Stop` has no `clone`, so such a body could see neither the app nor the shutdown. Every framework built on returned values eventually added "a function that is given a writer" for this case (Rack 3, Hummingbird 2, Haskell's WAI). Kova has no stored closures, so that function is the handler itself. A handler reads and clones what it needs from the request before `open`. Reading the body after `open` waits for websockets.
- **A stream can leave its scope in only three ways, and the compiler checks every path.** `return try (own out).finish(io)` completes the answer. `return (own out).discard()` gives up, and the client sees an answer that is cut short. The third way is an error, through `try` or `return`. `finish` and `discard` each give the `http::Response` to return, and that value can't be dropped. So neither `return http::Response.empty(500)` after `open` nor `finish` on a line of its own compiles (`unfinished-writer`, [Effects](effects.md#cleanup)). A writer around the stream, a `std::BufferedWriter` or a compressing one, gives it back from both its `finish` and its `discard`, so `return (own out).discard().discard()` gives up through one. Only `std`'s source can mark a type this way. One case is caught only at run time: a handler that binds `finish`'s result and returns a different response. `std` records that as a server fault.
- **`http::serve(mut listener, routes, app, limits, shutdown, record, io)` owns the loop:** accepting connections, one task per connection, keep-alive, the limits and the shutdown. At shutdown it stops accepting and closes idle connections. Exchanges still in progress get the grace period, and whatever is left after it is cancelled. The hand-written servers went wrong in exactly this loop, and HTTP/2 couldn't come in underneath a loop each program writes itself.
- **Every read and write `std` makes on the connection runs under `http::Limits`.** These cover a head's time and size, the idle time in a body read, the time for each write, and the grace period. The limits are always passed, never assumed: `http::Limits{ .. }` takes the declared defaults, and `http::Limits{ grace: 30s, .. }` overrides one of them ([Control flow](control-flow.md)). **There is no limit on the whole exchange.** A narrowed `io` can't be widened, so such a limit would end every stream and every long transfer; Go added `ResponseController` in 1.20 so a handler could push its server's limit back. A handler that wants an overall limit writes `io.within(d)` on the line it bounds.
- **The handler's `io` is its context: it stops when the client has gone and when the grace period ends.** So a long poll ends when its client leaves, the way Go cancels a request's context. There is no separate context object. The shutdown's `std::Stop` is a field of the app ([Concurrency](concurrency.md)), so a handler that waits a long time waits through `io.until(app.shutdown)` and ends at once rather than at the end of the grace period.
- **If a handler fails before anything is sent, its status comes from what `std` knows about the request, never from the error's kind.** A body read past its limit gives 413, bad framing gives 400, and `std`'s own idle limit gives 408. Any other failure gives 500 and is recorded as a server fault. If something was already sent, the exchange is aborted. The error's kind isn't used because it can't say whose limit ran out: a handler's own `io.within(5s)` around a slow backend fails with `TimedOut`, and a 408 would tell the client it was the slow one. A browser answers a 408 by sending the request again, even a POST.
- **If EOF cuts a request head short, `std` tries to send 400 Bad Request, then closes the connection.** The client sent an incomplete request, not an idle close. EOF before a request starts, or a timeout or reset while reading the head, closes the connection without a reply. Failure to deliver the 400 is not a server fault.
- **Only a `std::IoError` passes through `try` in a handler.** A failure of the program's own is mapped to a status on a line a reviewer can read, or, in the middle of a stream, to `return (own out).discard()`.
- **The body is a `std::Reader`, `req.body`, and its limit is given at the read:** `req.body->read_all(limit, io)`, or `read(mut buf, io)` in a loop for an upload. `std` answers `100 Continue` at the first read, so a body whose `content-length` is already over the limit is refused before the client sends it. `read_all(limit, io)` is the one signature for every whole read, `fs::FileReader`'s included ([Effects](effects.md)): it returns all the bytes or `TooLarge`, never a prefix. It is defined on each type that can read a whole body, not on `std::Reader`, so a program's own reader doesn't have to provide it.
- **On either side, only a whole `read_all` of a body with a checked `content-length` reserves room for the rest, and only after receiving at least 1/32 of the bytes to return, including any saved from an interrupted read.** This avoids repeated copying on large uploads and responses without trusting the length alone.
- **A compressed body nobody dealt with fails every read, on both sides; `body->keep_compressed()` takes the bytes as they were sent.** Compressed is a `content-encoding` that names anything but `identity`, in any case and in any of its lines, on a body whose framing allows it bytes: a length over 0, chunks, or an answer that ends with the connection. `std` undoes it only where a line asks (below). Handed over silently, a gzipped upload is stored under a plain name by a handler whose author tested with plain data, a gzipped document is reported as bad JSON, and most short gzipped forms parse, as one pair with a nonsense name.
  - A request's read fails with `Unsupported`, before `100 Continue`, and is answered 415 with `accept-encoding: identity`, by which RFC 9110 tells a refused coding from a refused media type. Clients that compress by default send the body again plain on it. `read_json` and `read_form` check the media type first; its 415 has no such line.
  - An answer's read fails with `Unsupported`, not `BadResponse`: the service did nothing wrong.
  - `keep_compressed` is for a proxy, which passes the header on with the bytes, a signature over what was sent, a file kept as the server has it, or a decoder of the program's own: `gzip::Reader<http::Body>` ([Encoding](encoding.md)). `read_json` and `read_form` refuse after it too, as they would misread the bytes. It comes before the first read and panics after one, for a plain body as well, so a test with plain data finds a call in the wrong place. No panic may depend on what a peer sends, so after a read that failed, for its coding or anything else, it does nothing and the failure stands. For the same reason `read_json` and `read_form` after a failed read give that failure again, where after a successful one they panic: a handler that tries a form when the JSON is bad would otherwise let a client stop the server.
  - Go, Node and the rest hand the bytes over. A proxy written for them breaks here on its first compressed request, loudly and with a one-line fix; the upload would have failed months later, when someone opens the file.
- **`try req->decompress_body(limit)` in a handler, and `request->accept_compressed(limit)` on a client's request, have a gzip or zstd body read as what it decodes to**, by every read. They are asked for because `limit` bounds what the peer can make the program hold (a few hundred bytes decode to megabytes), because a saved `.tar.gz` should stay one, and because a program with neither line links no decoder: the body holds it through function values that only these two calls set, as it holds TLS.
  - `limit` holds for the decoded bytes exactly, for a plain body too, and a read's own limit beside it; the smaller decides. The bytes sent may be `limit / 256 + 1 KiB` more, as data that doesn't compress grows a little: a part of exactly the limit must not pass plain and fail compressed.
  - The errors are `Unsupported` for another coding or several (415 with `accept-encoding: zstd, gzip`), `TooLarge` (413), and `Corrupt`, `UnexpectedEof`, or `Unsupported` for a dictionary or a zstd window over 8 MiB, RFC 9659's bound (400 with one line that says what is wrong). A coding or a `content-length` that can't pass is refused by `decompress_body` itself, before `100 Continue`. On a client `send` gives the answer, and its first read fails, so the status is never lost.
  - Decoded, a body has no `content-encoding` or `content-length` in its `headers`: they speak of other bytes. The rest stays as it came, a digest or an `etag` too. `Exchange.received` counts the bytes sent.
  - A body with no bytes gives none and no error, whatever its head names: a `HEAD`'s answer, a 204, a 304, `content-length: 0`, and chunks that end before the first. One that only the connection's end frames is the exception, as nothing says that its sender meant to send nothing. A coded 206 is `Unsupported`: a part of compressed data can't be decoded.
  - `decompress_body` twice, after a read or beside `keep_compressed` panics, for a plain body as well, so a test with plain data finds it. Where the body already failed, by a read or by the first call, it gives that failure again.
  - The client has one call for asking and decoding. As two lines they must agree, and the line people write by hand, `gzip, deflate, br`, works in tests and fails at the first server that picks `br`. It replaces a line of the program's, whichever came first, and beside a `range` it asks for `identity`. It asks for `zstd, gzip`, in that order: RFC 9110 gives order no meaning, but some servers take the first they know.
  - The connection goes back to the client with the last byte sent, though decoded ones are still to be read. The decoder is freed at the data's end, not with the body, so a handler that goes on for a while doesn't hold a window.
  - Memory follows what was decoded, up to `limit`: about 100 KiB for a gzip body read in pieces, and up to the 8 MiB window for a zstd one, about 10 MB with what the allocator keeps of the smaller buffers before it. A sender pays 262 bytes for that and can then stay silent for `body_idle`, so a small `limit` is the defence.
- **Routing is a table: `table->add(http::Method.Get, "/items/{id}", get_item)`.** As in Go 1.22's `ServeMux`, the more specific route wins regardless of order. Overlap without a winner panics at `add`. Each entry shows which requests it accepts:
  - **Each route names one method**, an enum so a typo won't compile. `HEAD` falls back to `GET`. For a known path without an `OPTIONS` handler, `std` answers `OPTIONS` with 204 and `Allow`.
  - **A slash never implies a subtree.** `/a/` matches only `/a/`, with no redirect from `/a`. A final `{rest...}` captures everything after the slash: `/a/{rest...}` matches `/a/` and `/a/b`, not `/a`. Repeated slashes keep empty segments. Only request segments are percent-decoded: `%61` in a pattern is literal text, not `a`.
  - **`{name}` captures one nonempty segment.** Names must be nonempty, distinct and free of braces. They need not be identifiers: `{$}` names a capture `$`, not an end marker. `req.parameter("id")` panics if the pattern lacks that name.
- **The app is one value that every connection's task borrows.** Its type must therefore be `std::AnyThread`, and anything a handler changes sits behind a `std::Mutex` ([Concurrency](concurrency.md)). A C handle is no exception ([C ABI](c-abi.md#a-c-handle)). **There is no middleware chain and no bag of values on the request.** A value a handler needs is either an argument or a call, as in `let user = app.user_of(req)`.
- **Nothing of a request outlives its handler.** The body borrows the connection. Work that continues after the answer goes through a channel to a task of `main`. A request that is sent away or stored panics when the handler returns, naming the route, because the language has no rule that can catch this at compile time.
- **Handlers are tested with `std::httptest`.** `httptest::call(routes, app, request, io)` runs the routing and the handler as `serve` would and returns the status, headers, body and the exchange record. The request is an `http::ClientRequest` with an `http://` URL; it is delivered to the routes and never dialed. A streaming handler returns only when its stream ends, so its test spawns `call` beside the task that publishes. `call_and_leave` reads part of the answer and then disconnects, for testing a handler that must notice a client leaving. The module is named `httptest`, not `http::testing`, because `http::testing` and `std::testing` would both be called `testing` at a call site (`import-alias`).

### Headers, queries, forms, cookies, the record of an exchange

```rust
fn create(incoming: own http::Request, app: App, io: std::Io) http::Response!std::IoError {
    var req = own incoming
    let user = app.signed_in(req)                    // the operation below needs a User
    if user == null {
        return http::Response.empty(401)
    }
    let form = try req->read_form(16 * 1024, io)     // urlencoded, else 415; past the limit 413
    let name = form.first("name").clone() ?? ""
    let item = app.add(user, own name)
    var answer = http::Response.json(201, item)
    answer.headers->put("location", "/items/${item.id}")
    answer.headers->add_cookie(http::Cookie{ name: "last", value: item.id_text(), max_age: 720h, .. })
    return answer
}

fn list(req: http::Request, app: App, _: std::Io) http::Response!std::IoError {
    let page = req.query.first("page") ?? "1"  // decoded; a bad `%` was a 400 before the handler
    for tag in req.query.values("tag") { … }
    …
}
```

- **A returned answer carries its headers in `pub headers: http::Headers`**, the same type that streams and client requests use, so every message has one type for its headers. `content-type` is one of them: the constructor sets it, and `put` changes it. `std` owns the framing headers. Headers need a place on returned answers because most servers set some: `location`, `www-authenticate` on a 401, CORS, caching.
- **`http::Headers` is an ordered list of lines.** `put` replaces every line with the name. `add` appends one more line. `first(name)` gives the first line's value. `values(name)` iterates every line in order and never joins them with commas. `entries()` and `remove(name)` complete the set. Names compare without regard to case. The lookup is called `first`, not `get`, because the name should say another line may follow, and that is how `set-cookie`, `vary` and `link` work.
- **Formatting hides the values of `Authorization`, `Proxy-Authorization`, `Cookie` and `Set-Cookie`, ignoring case.** A request or response printed for debugging could otherwise leave credentials in a log. Both `${x}` and `${x:?}` show `(hidden)` for those header values and for `http::Cookie.value`, even inside another value. The fields stay public and the bytes sent stay the same. A string read from a field prints as usual.
- **`put` and `add` never fail or panic. A header is checked where it is sent.** A bad name or value, a framing header or another reserved name is refused with `std::IoError.BadHeader` by the client's `send` and by both stream opens. If a handler returns an answer with a bad header, `std` replaces it with a 500 and records a server fault. So text from a client written into a header can't crash the server, and building headers needs no `try`. Until it is sent, `http::Headers` is data: `h->put("content-length", "12")` compiles, and `h.first("content-length")` gives `"12"`.
- **A request that repeats a field that must appear once** (`content-type`, `content-length`, `host`, `authorization`) gets a 400 from `std` before any handler runs. So `first` never has to choose between two values.
- **`http::Params` holds a query or a form: ordered, repeatable name/value pairs.** Its methods mirror `Headers`, but names compare exactly, because case matters in a query; that difference is why the two are separate types. `req.query` is decoded before the handler runs.
- **A form body is read with `try req->read_form(limit, io)`, which gives an `http::Params`.** The method is on the request rather than its body, because the media type comes from the head. Anything but `application/x-www-form-urlencoded` is refused with 415 before `100 Continue` is sent. Past `limit` the answer is 413, and bad encoding is 400. The query and the body are never merged.
- **Decoding has one way and is strict.** A `%` not followed by two hex digits gives a 400, in the path, the query or a form. So is a `.` or `..` path segment, raw or encoded. A lenient decoder can't promise that a proxy in front of the server reads the request the same way, and two readers of one request must never disagree on its meaning. Routes match decoded segments. `%2F` inside a segment is data, so `/items/a%2Fb` gives `{id}` the text `a/b` and doesn't match `/items/a/b`.
- **`req.parameter(name)` gives decoded text, and `req.escaped_path` gives the path exactly as the client sent it.** There is no decoded whole path. Rejoining decoded segments turns `/items/a%2Fb` and `/items/a/b` into one string for an access check or a log, even though they can reach different routes. A reverse proxy registers `"/{rest...}"` and forwards `req.escaped_path`.
- **Cookies are read with `req.cookie(name)` and sent with `answer.headers->add_cookie(http::Cookie{ … })`, the only way to send `set-cookie`.** `http::Cookie`'s defaults are the safe ones: `http_only` and `secure` true, `SameSite.Lax`, path `/`, the host only, a session cookie. `max_age` is a `std::Duration`, rounded up to whole seconds so that no positive duration becomes `Max-Age=0`, which would delete the cookie. The cookie gets a type because a hand-written `set-cookie` line is where `HttpOnly` and `Secure` go missing. Browsers treat `http://localhost` as secure, so the defaults hold in development too. `req.cookie` gives the first cookie of a name rather than an error, because a browser sends one per matching path, the most specific first, and an error over a stale cookie would lock its user out.
- **`serve` gives one record of each exchange to a function passed to it:**

  ```rust
  http::serve(mut listener, routes(), app, limits, shutdown, record, io)

  fn record(e: http::Exchange, app: App, _: std::Io) {
      app.count(e)  // a counter per pattern and status, behind the app's mutex
  }
  ```

  It is called once for every attempted exchange, after the answer, which it can't change. That includes `std`'s own 4xx answers and aborted streams. `http::Exchange` holds the method, path, pattern, status, byte counts and elapsed time. It also holds `complete`, which says whether the answer went out whole, and `server_fault`, the text of a handler's error or of a broken answer. A 500 sent whole is complete and a fault. A 200 whose client left is incomplete and no fault. `http::report_faults_to_stderr` is `std`'s ready-made record function: it writes each fault and never a client's 4xx or a disconnect. Besides that, `std` writes nothing of its own. The hook is on `serve`, not the table, because `std`'s own answers have no route. It is a parameter because where reports go belongs to the program, on the line that starts the server.
- **`Request.id` and `Exchange.id` are the same text**, so a handler's log lines can be found from the record of its exchange. The server draws a fresh random id for each request, even on a reused connection and even if the head never parses. Randomness keeps ids distinct across processes and restarts without a shared counter. In a simulated world the seed makes them repeatable, including in `httptest::call`. Starting a server or running a test call draws 16 bytes from the world, changing later random draws. Each connection then gets its own stream, so an extra request on one leaves the others alone. A client's request-id header is untrusted text: a client could reuse another request's id. It stays in `req.headers`, never becomes `req.id`, and can be logged separately. The server doesn't add the id to the answer. It's an identifier, not a secret.

- **An answer is compressed only where its own line says so: `return http::Response.json(200, items).compressed(req)`.** Forgetting it costs bytes, never a wrong answer. A switch for the whole server would compress a route added later, with a token in its answer beside text the client chose, whose size then tells of the token (BREACH); it would also end the 304s of handlers that compare a strong `etag`. And every server would link an encoder. ASP.NET Core and nginx leave it off for their users to turn on too.
- **`compressed` records what the request accepts, and `serve` compresses as it sends.** So the order of a handler's lines doesn't matter: a helper that puts `vary: origin` afterwards can't erase `vary: accept-encoding`, which would have a cache give gzip to a client that can't read it. A handler or a test that looks at the `Response` sees it plain. The record is a function value that only `compressed` sets, so a server that never calls it links no encoder.
- **What `serve` changes.** `vary: accept-encoding` is added to every answer the call was made on, plain ones and 304s too. A compressed one gets `content-encoding`, loses `accept-ranges`, and its strong `etag` goes out weak, as two sets of bytes may not share a strong tag. A `HEAD` is compressed as its `GET`, to give the same length. The body stays as it is under 1 KiB, where it doesn't get smaller, for a type compressed already (images but SVG, audio, video, web fonts, archives), and beside `content-encoding`, `content-range`, a 206 or a digest.
- **The request's weights choose the format, and zstd comes before gzip where they are equal.** No `accept-encoding`, or one that breaks the grammar, means plain: RFC 9110 would allow any format, but such a client would show the bytes.
- **Both formats are written at `std::CompressionLevel.Fast`.** Measured on x86-64, on pieces of GitHub's events (JSON) and of Python's documentation (HTML): 1 KiB takes gzip 60,000 cycles and zstd 33,000, 10 KiB 160,000 and 140,000, 100 KiB 1.1 and 0.8 million. zstd's bodies are 2 to 5% larger than gzip's up to 4 KiB (8 to 50 bytes), within 3% of them at 10 KiB and 7 to 8% smaller at 100 KiB. gzip at `Balanced` saves another 6 to 14% from 10 KiB on, for 1.6 to 2 times the cycles.
- **1 KiB is the smallest body compressed.** One that size costs a request about 14 µs with gzip and 6 with zstd, beside 17 for all the rest of serving it, and saves some 600 bytes. Below, the answer fits in one packet either way.
- **Compressing holds up the thread it runs on.** 1 MiB takes about 3 ms as gzip and 2 as zstd. With all connections on one thread and one of them asking for 1 MiB again and again, the others' small answers took 0.6 to 0.9 ms (median) where it went plain, 3.3 as gzip and 2.3 to 2.7 as zstd. A server uses a thread for each processor, so only that thread's connections wait. Longer answers belong in a stream. `serve` could move them to a CPU thread later, with no change to programs.
- **`http::Stream.open_compressed(own req, status, headers, io)` compresses a stream, and flushes every `write`,** so an event arrives when it is written and there is no `flush` to forget. The price is on small writes, which a `std::BufferedWriter` in front gathers. It is always gzip: 1,000 open streams hold 336 KiB each, where a zstd encoder alone would take 1.7 MB; a plain stream holds 25 to 31 KiB.
- **There is no guard on a route.** An operation that needs a signed-in user takes a `User`, as in `app.delete_item(user, id)`, and only the program's sign-in check produces one. The handler gets it in its first lines. A guard in the table would give the handler no user, so the handler would ask again, and a route added without its guard is as easy to miss as a handler without its check.

### JSON bodies

```rust
fn post_order(req: mut http::Request, app: App, io: std::Io) http::Response!std::IoError {
    let order = try req->read_json<Order>(64 * 1024, io)  // 415, 413, 400 recorded; try leaves
    return http::Response.json(201, app.add(own order))   // a serde::Serialize; failure = 500
}
```

The codec itself is [Encoding](encoding.md#stdjson)'s; these are its two doors on each side of HTTP.

- **`try req->read_json<T>(limit, io)` reads the whole body as one `T` using `json::deserialize<T>`, skipping unknown keys.** It has the same shape as `read_form`. The `content-type` must be `application/json` or `application/…+json`, or the request gets a 415 before `100 Continue`. Past `limit` the answer is 413. A document `T` can't read gets a 400 whose plain-text body is the fault, with its path and byte position, for example `lines[1].qty: expected an integer (byte 78)`. The text is escaped and capped. The media type is checked because a cross-site form can send `text/plain` without a CORS preflight, and that body can hold JSON. A server that reads JSON whatever the type is therefore open to CSRF. axum's `Json<T>` refuses in the same way.
- **The refusals reach the response the way `read_form`'s do.** The read fails with a `std::IoError`, and the body records the answer: the status, with the fault or the `accept-encoding` that goes with it. If the handler passes the error up with `try`, `std` sends that answer, and the exchange is not a server fault. A handler that tests the error answers for itself, but it sees only the error's kind. (Open question below.)
- **`http::Response.json(status, value)` takes a `serde::Serialize`.** If the value can't be written as JSON (a NaN, text that isn't UTF-8), the answer is a 500 with no body and `serve` records a server fault naming the route. There is no error result, so every exit stays a single `return` line; such a value is the program's bug, and the record reports it. JSON text built elsewhere goes out with `Response.bytes(status, "application/json", text)`. Passing a `String` to `json` is the `json-text` error, because `json` would write it as one quoted JSON string.
- **The client's doors are the server's turned around.** `http::ClientRequest.json(method, url, value)` takes a `serde::Serialize`. A value it can't write makes `send` fail with `std::IoError.BadBody` before a byte goes out. `try response->read_json<T>(limit, io)` reads a reply whole: past the limit it fails with `TooLarge`, a document it can't read fails with `BadResponse`, a compressed reply fails with `Unsupported` unless `accept_compressed` asked for it, and the reply's `content-type` isn't checked.

## The client

```rust
// One client for the program: made in main, borrowed by whatever fetches.
let client = http::Client.new(http::ClientConfig.standard())

// A GET read whole: one limit for the head and the body together.
fn get_once(url: String, client: http::Client, io: std::Io) Page!FetchError {
    let io_request = io.within(5s)
    let request = http::ClientRequest.new(http::Method.Get, url.clone())
    var response = client.send(request, io_request)  // returns at the head: the body is still on the wire
    if response.error != null {
        return FetchError.Io{ cause: response.error }
    }
    if response.status != 200 {
        return FetchError.Status{ code: response.status }  // a 404 or a 503 is a response, not an error
    }
    let body = response.body->read_all(1024 * 1024, io_request)  // a longer body: TooLarge, nothing cut
    if body.error != null {
        return FetchError.Io{ cause: body.error }
    }
    return Page{ status: response.status, body: own body }
}

// A large download: thirty seconds for each piece, no limit on the whole.
for let piece = try response.body->read(mut buf, io.within(30s)) {
    try to->write(piece, io)
}

// A body produced over time. A peer that refuses, as with a 413, is heard at a write.
var out = try http::ClientStream.open(client, http::ClientRequest.new(http::Method.Put, url.clone()), io.within(10s))
for let piece = try from->read(mut buf, io) {
    if try out->write(piece, io.within(30s)) == http::Upload.Refused {
        break
    }
}
let response = try (own out).finish(io.within(30s))

// Outside text in a URL: a path segment, then the query's pairs.
var search = http::ClientRequest.new(http::Method.Get, "${base}/users/${http::percent_encode(name)}/items")
var query = http::Params.new()
query->add("q", term)
search->set_query(query)
```

HTTP has two messages. Each side sends one and receives the other. An outgoing message is either a value, decided and then delivered, or a stream, produced over time. An incoming message is a head that has already been read and a body still on the wire. The client is the server's design turned around:

| | goes out as a value | goes out as a stream | comes in |
|---|---|---|---|
| server | `return http::Response.json(201, value)` | `http::Stream.open(req, 200, headers, io)` | `req.body->read_all(limit, io)` |
| client | `client.send(request, io)` | `http::ClientStream.open(client, request, io)` | `response.body->read_all(limit, io)` |

- **A client is a value, `http::Client.new(http::ClientConfig.standard())`, and every call goes through it.** Kept connections, TLS roots and later a proxy are state that outlives a call, and the language has no globals. Every library that started with a free `get(url)` later grew a client beside it and kept both (Go, `requests`, `reqwest`). Tasks share a client through a read-only borrow, and `client.clone()` is another handle on the same connections. The config holds what must be fixed before the first connection. It has a private field, so adding a field breaks no program. It holds no time limit.
- **One client keeps up to 64 idle connections across all origins.** That fits two groups of 32 workers without reserving sockets for either. Two per host (Go's default) makes one busy host reconnect between bursts. A large allowance per host can leave descriptors and TLS buffers at every host visited. A scan of more origins than fit can miss every time. This is not a limit on active requests.
- **Take the newest match for the scheme, host, port and world.** Check it for a close or unsolicited bytes before reuse. When full, replace the least recently returned connection. If socket allocation runs out of descriptors, release one idle connection and try the open once more, before sending any request. Search the short list under the lock, check and close sockets outside it. A simulated socket can only be closed in its own world, so replacement chooses the oldest in that world or declines the new connection if there is none.
- **Expire after 30 seconds idle.** This is a retention limit, not a prediction of when the peer will close. Node.js and Apache commonly allow 5 seconds, nginx 75, and Go's server falls back to its read timeout, which can be unlimited. Keep connections across short pauses without holding them for minutes of traffic to other hosts. Checkout reaps expired connections. Returning a connection also reclaims the oldest if it expired during the request. An inactive client can hold the whole budget until its next request or the last handle closes. No timer runs.
- **`client.send(request, io)` sends one request and returns at the response's head.** `std` repeats a request at most once, on a new connection, and only when a reused connection failed before the client read any byte of the response and the method is idempotent. The same `io` must still be live. The server may already have received the request. A `ClientStream` is never repeated. A `1xx` is never the response. Interim heads and the final head share one 64 KiB budget per request. A large `103 Early Hints` therefore leaves less room for the final head, but a peer cannot keep the client reading interim heads indefinitely while it should be sending the body.
- **A request is a plain value.** `http::ClientRequest.new(method, url)` makes one with no body, and `text`, `json`, `bytes` and `form` make one with a body, mirroring `http::Response`'s constructors. `method`, `url` and `headers` are public. `send` borrows the request, so a retry sends the same value.
- **A response is a head plus a body still on the wire, and there is no other form.** It has `status`, `headers`, `url` (the URL that answered) and `body`, an `http::Body` of the same type as the server's `req.body` and read the same way. `read_all` reads the whole body, `read` in a loop handles a download, and a `std::BufferedReader` over it gives lines. So a page, a download and an event stream use one API, and the status can be tested before any of the body is read. Dropping a response closes its connection unless the body was read to the end. Libraries that buffer first and stream behind a switch regret the switch (`stream=True`, `ResponseHeadersRead`). Those that return the head first regret only a whole-body read with no limit, and here every whole read takes a limit.
- **`response.body->read_up_to(n, io)` reads until `n` bytes or the end of the body and leaves the rest unread.** It is meant for an excerpt of an error body in a message, so reaching `n` is never `TooLarge`. `read_all`, beside it, never succeeds with a prefix.
- **A status is data, never an error.** Whether a 404 is a failure is for the program to say, on a line a reviewer reads. Ktor, Haskell's `http-client` and Java all moved from status errors to status data. The response can't be dropped.
- **Every failure is a `std::IoError`, as for files and sockets; there is no `http::Error`.** The body is a `std::Reader`, whose reads fail with `std::IoError`. The client adds these kinds. `BadUrl`, `BadHeader` and `BadBody` happen before a byte is sent and are never worth retrying. `BadResponse` means the reply wasn't HTTP, ended early, or was a document `read_json` couldn't read. `Unsupported` is a compressed reply that no line said how to take, or one in a format that isn't read; `Corrupt` is one whose data is damaged. `TooLarge` is past a limit. `RedirectFailed` comes from `send_following_redirects`, and `UnexpectedEof` from a sized upload that ended short, or compressed data that did. Over `https://` there are the TLS kinds as well ([Security](security.md#tls)).
- **`http::Url.parse(text)` checks an absolute HTTP(S) URL without I/O.** Go's `net/url.Parse` returns a `URL` so a caller can inspect components, then reuse the value as a base for `ResolveReference`. We use one value for the same reason, but accept only absolute HTTP(S) URLs suitable for this client: a reference resolver can later take this value as its base. The value owns one copy of the input; its text components are views into that copy, except `scheme()`, which gives `http` or `https` in lowercase. `host()` leaves the original spelling but removes IPv6 brackets; `host_kind()` distinguishes a name, IPv4 and IPv6. `port()` is the explicit port or null; the client supplies 80 for HTTP and 443 for HTTPS. `path()` is empty if omitted (the client sends `/`); `query()` and `fragment()` distinguish absent from present but empty and omit the delimiters. No component is percent-decoded. An origin flag can require an empty path and absent query and fragment; a path is valid in a URL, so `parse` doesn't enforce the flag's rule.
- **The parser rejects an empty or malformed host, userinfo and a port outside 1–65535 or not written in decimal digits.** Names follow the ASCII label rules used by TLS verification, including single-label names, underscores and an optional final dot. Unicode names must be supplied in their ASCII IDNA spelling. IPv4 is four decimal octets without leading zeros or a final dot. A host whose last label is decimal digits or `0x` followed by hex digits must be an IPv4 literal; legacy numeric spellings such as `127.1`, `0177.0.0.1` and `0x7f000001` never reach a resolver that might read them as addresses. IPv6 requires brackets, allows `::` and a final dotted IPv4 address, and does not accept zones. Go's `net/url.Parse` splits the authority without validating IPv4 spelling; `net/netip.ParseAddr` rejects those legacy forms as addresses. HTTP and TLS share the address parser in `net`, without a public address value until a caller needs one.
- **`send` still takes a String-valued request URL and uses `Url.parse` to check it.** Both reject spaces, control bytes, raw non-ASCII bytes and literal `.` or `..` path segments. The client does not send the fragment. In a header it refuses CR, LF or NUL and it refuses any framing or hop-by-hop header the program set itself. **`http::percent_encode(text)` is the one way to put outside text into a path segment, and `request->set_query(params)` sets the query** from an `http::Params`, replacing any query already there. A query spliced into a string goes wrong when the URL already has a `?` or a `#`, and repeated or optional keys need a loop.
- **A form body is `http::ClientRequest.form(method, url, params)`**, sent as `application/x-www-form-urlencoded`. OAuth's token endpoints and every HTML form expect one.
- **A body produced over time is an `http::ClientStream`, the mirror of `http::Stream`.** `open(client, request, io)` sends the head of a request made by `new`; `write` sends a piece; `finish(io)` ends the body and gives the response; `discard()` gives up. The compiler checks that it is used up on every path. **If the peer refuses while the body is being sent, with an answer of 400 or more or a close, the sending ends and that answer becomes the response.** This holds for `send` and `ClientStream` alike. **A stream's `write` reports this by returning `http::Upload.Sent` or `http::Upload.Refused`, a result that can't be dropped.** So the loop that writes is the loop that hears the refusal. A separate `out.refused()` check would leave remembering to the program, and a loop that forgets it reads a whole file for a 401, or never stops on a source with no end. For the same reason a client stream is not a `std::Writer`: a writer never succeeds while dropping the bytes, and a buffered writer over it would hide the answer. A client stream is never repeated or redirected.
- **A streamed body of known length uses `http::ClientStream.open_with_length(client, request, length, io)`**, which sends `content-length` in place of chunks. This is for uploads that refuse chunked bodies, such as signed URLs for Amazon S3 and Google Cloud Storage. A write that would pass `length` fails with `TooLarge`, and a `finish` that falls short of it fails with `UnexpectedEof`.
- **Redirects are followed only by `client.send_following_redirects(request, io)`.** A request can be built far from its call, and the call's line is what a reviewer reads. From `send`, a 3xx is just a response. Each hop's next request is worked out first: a 303, or a 301 or 302 after a POST, becomes a GET with no body. Then the hop goes ahead only if it is allowed. Any request may follow to the same scheme, host and port. Only a GET or HEAD with no body may follow anywhere else, never from https to http, and it keeps only `accept`, `accept-encoding`, `accept-language`, `user-agent` and `range` of the program's headers. Every list of headers to drop has been found incomplete (curl, Go, `requests`), so the client keeps a short list of headers to carry instead. `accept-encoding` is on it because a request without one accepts any coding, so a line of the program's must not be lost on the way. The chain stops after at most 10 redirects, as in Go and reqwest. A chain that can't continue fails with `RedirectFailed` and contacts nothing more: the program asked for the end of the chain, and a 3xx handed back would look like one. One `io` limit covers the whole chain. `httpx` turned following off by default in 0.20, and Java and curl never had it on.
- **`std` sends `host`, the framing headers and `accept-encoding: identity`, and nothing else.** No `user-agent`, nothing read from the environment, no cookies kept, and nothing decoded unless `accept_compressed` asks. The `identity` line asks for plain data, as Wget and Python do: a request without the header says that any coding is fine (RFC 9110 12.5.3), which this client can't use. A line the program puts replaces it. It doesn't unlock the answer's bytes: it is often copied from a browser by someone who expects text, so reading a compressed answer still takes `keep_compressed` or `accept_compressed`. Some servers compress whatever was asked, and that read fails too.
- **Time limits come from the `io` at the call; the client has none of its own.** A limit in the config couldn't be widened by a call, and the wait for a head is the server's working time, which has no standard value. A review found that `io.within(3min)` on the line still ended at a client's 30-second default.
- **A client wait with no time limit panics, and doesn't compile where the panic is certain.** Every client wait (`send`, the stream calls, a body's reads) first checks whether its `io` has a time limit anywhere on its chain, and panics before anything goes out if it doesn't. So the mistake fails the first time the line runs, whatever the peer does. When the compiler knows the `io` has no limit, because it is `main`'s, a test's or a `sim.io()` root, possibly through `.until(stop)`, the call is the `no-time-limit` error, fixed by writing `io.within(d)` on the line. An `io` that arrives as a parameter is left to the panic, so no correct program is rejected. In `std`'s signatures each such parameter is named `io_timed`, so the signature says what it needs. A peer that never answers holds a call forever, the best-known trap of Go's and `requests`' clients, and the missing limit shows in no diff. The rule can't be complete at compile time, because whether a parameter `io` carries a limit depends on the caller, and only a type in the signature could say so (Not yet).
- **The client runs no background task.** The task waiting in a call reads for the others, as Elixir's Mint does without a process.

## Costs accepted

- **Two compiler rules for one gap.** The mark on `http::Stream` and the result that can't be dropped exist so that plain handlers stay `return http::Response…`.
- **The last stream case is found only at run time:** a stream's result bound, read, and another response returned.
- **A streaming handler clones what it keeps from the request.**
- **A handler can't answer and then carry on.** Later work belongs to another task.
- **A failure of the program's own never reaches the client through `try`.** Each one is a line that names a status.
- **A handler that can't fail still returns `http::Response!std::IoError`**, the one type the table holds.
- **`http::Method` is a closed enum**, so a method outside it, such as WebDAV's, has no route, and `http::Method.` appears on every line of the table.
- **A missing check, such as for a signed-in user, compiles** wherever the operation doesn't demand the `User` the check gives.
- **A proxy can't forward `set-cookie` lines as it received them:** `add_cookie` is the only way to send one.
- **A query or form with a `%` not followed by two hex digits gets a 400**, even a bare `%` in a pasted link.
- **A request sent away or stored is caught when the handler returns**, by a panic, not at compile time.
- **A slow client can't be tested:** a write on the simulated network never waits ([Effects](effects.md)).
- **`client` is a parameter beside `io` in every function that fetches.**
- **A status nobody reads compiles.** It was the first mistake all three cold readers named.
- **A response kept in a list or a field holds its connection.**
- **A program's own error type needs two wraps per fetch**: one for `send` and one for the read.
- **An `&` in text that wasn't encoded still splits a query.**
- **A client stream isn't a `std::Writer`**, so no buffered writer can sit over an upload.

## Alternatives considered

| Idea | Why not |
|---|---|
| The writer passed in, `fn(w, req)`, as in Go, Node, Java's servlets and Zig | Each has "already sent" as an error found at run time, and an exit takes two lines. Go's handler has no error result, so programs wrap it |
| A token that only answering produces, `return try req.respond(response, io)`, as in Zig and Haskell's WAI | It puts `try` and `io` at every exit for a failure the handler can't act on |
| A returned body that `std` pulls from, as in axum, fetch and Rack's `each` | It needs owned interface values, and the body couldn't see the app or the shutdown. A loop turns into a struct's fields |
| The program owns the connection loop and `std` provides only the protocol | Keep-alive and limits in every program, and HTTP/2 can't come in underneath |
| The method in the pattern, `"GET /items/{id}"`, as in Go 1.22 | `"GTE /items"` compiles. Go kept the string only to keep `Handle`'s signature |
| `table->get(…)`, `table->post(…)`, as in Express and Gin | `get` and `put` are what `Map` calls a lookup and an insert, and it means seven functions for one job |
| Programs marking their own types `#used_up` or `#must_use`, as Rust's `#[must_use]` | It is public syntax for a job that is rare outside `std` |
| Every result must be used unless marked, as in Swift | Most calls, such as `seen->remove(key)`, have no result a caller must read |
| A limit on the whole exchange, set by the server | It ends streams and long transfers, and a handler can't widen it |
| A failed handler's status taken from its error's kind | A kind doesn't say whose limit ran out. A missing file answered as 500 and a slow backend as 408 would show on no line |
| Middleware, or a hook after each route in the table | A value a handler needs is an argument or a call. `std`'s own 400 and 404 have no route, so the record function is on `serve` |
| A route guard in the table | It gives the handler no user, so the handler asks again. A route added without a guard is as easy to miss as a missing check. The operation takes the `User` instead |
| `Response.redirect(status, url)`, a `.with_header(…)` chain, or headers as a constructor argument | A second way to set `location`, which a 201 needs too; a second way beside the field; and extra words on every answer that sets no headers |
| A lenient percent-decoder that keeps a bad `%` as written, as WHATWG's does | A proxy and the server could read one request two ways |
| `req.path` decoded, as Go's `r.URL.Path` | `/items/a%2Fb` and `/items/a/b` become one string to an access check or a log |
| `http::get(url, io)`: free functions per method, with a hidden default client | They can't send a POST with headers, and a connection pool would need a global |
| A whole response as one value, with a second form for streaming | Two ways to do one thing, and the status can't be tested before the body is read |
| The server's `http::Request` and `http::Response` for the client too, as in Go and fetch | On each side one of the pair is a plain value and the other holds a connection, and the two sides are opposite. Go's maintainers call its shared `Request` "doubly abused" |
| A status of 400 or more as an error, as in axios | It loses the code and the body, and a 404 is often an answer |
| `http::Error` | A second error type would meet `std::IoError` at every body read |
| Time limits in the client's config, as with Go's `Client.Timeout` | A call can't widen a limit, and the right wait depends on the endpoint |
| A default time limit `std` assumes on a bare `io` | No number is right (libraries chose 5, 10, 100 and 300 seconds). It would be a hidden value, and it would turn a panic on the first run into a `TimedOut` on a slow day |
| No check: a time limit by habit and review | With one limit removed at a time, 7 of 13 programs passed every test their writers wrote. A hang depends on the peer, so tests don't find it |
| Redirects followed by default, or a field on the request | A redirect followed by mistake is silent, and a field takes the fact off the call's line |
| A redirect policy at the call (a hop count, a same-origin scope), as reqwest's `Policy` | Nearly no program changes the count. The common redirects cross origins (http to https, `www.`, a CDN), and the per-hop rule already keeps a body or an unsafe method on its origin |
| Require a `Url` on each client request | Checking a URL ahead of time is useful, but ordinary requests don't have to inspect their URLs. `send` parses its String by the same rules |
| `ClientStream` as a `std::Writer`, with a refusal checked through `out.refused()` | A write that succeeds while dropping the bytes, and a loop that forgets to check never ends |
| A literal header that can't be sent refused at `put`, `add`, `Response.bytes` or `ClientRequest.bytes` (`content-length`, `transfer-encoding`, `connection`, `set-cookie`, a name that is no token, a control byte other than tab in a value), with the line removed, `add_cookie` or another name as its fix | `Headers` is data until it is sent, and the fix gives other data: after `h->put("content-length", "12")`, `h.first("content-length")` is `"12"`, and null with the line gone. A test of a function that reads `content-length` or `set-cookie` from the `Headers` it is given is right as written, and the fix would change what it does ([Tooling](tooling.md#tooling)). The send refuses such a line either way, with `BadHeader` or a 500 and a server fault |

### Not yet

- **Reading the request's body after a stream opens.** It needs two tasks on one exchange, which is a split like `net::Connection`'s. Websockets bring it.
- **Websockets.** Opened on the request and ended for the response, as a stream is. Few servers need a two-way connection; Go's `net/http` and Python's standard library have none.
- **HTTP/2.** It waits for ALPN in `std::tls`, and nothing in the API changes.
- **`http::Response.file(file)`, with the length, ranges and 304 handled by `std`** as Go's `ServeContent` does. It is a decision of its own. What it needs from `fs` is decided: an open file's `stat` and a read at an offset ([Effects](effects.md)).
- **`multipart/form-data`, on the server and the client.** It comes when programs need uploads from HTML forms.
- **A proxy, a cookie jar and client certificates for the client.** Each is additive. A proxy will be a `ClientConfig` field the program sets, never read from the environment.
- **`std::TimedIo`, a type for an `io` with a limit.** It would move the time-limit panic to compile time for `send`, but it adds a second capability type to every helper. It reopens if a forgotten limit is shown to pass a test suite and reach a real run.

## Open questions

### Should URL parsing enforce URI escapes and punctuation in the path, query and fragment?

- **A: Keep the client's existing checks (recommended, provisional).** `http://h/%` still sends `/%`; escapes and punctuation are passed through unchanged. This preserves existing requests but is not full URI validation.
- **B: Validate each component's URI grammar.** `http://h/%` fails with `BadUrl`, as a redirect to that URI already does. This catches malformed input earlier but rejects requests that used to work.

Keep A until there's evidence that sending such text causes a problem. B can be added without changing the API.

### Question 334: how `read_json`'s refusals reach the response

`try` in a handler passes only a `std::IoError`, so a 415, 413 or 400 with its fault must either ride on that error or be written by the handler.
```rust
let order = try req->read_json<Order>(64 * 1024, io)  // A: std answers 400 "qty: expected an integer (byte 41)"
```
- **A: recorded on the body, as `read_form`'s** (recommended). The error is `Other` or `TooLarge`, and `std` answers with the recorded status and fault text when the error leaves through `try`
  + one line, and one shape for both whole reads − a handler that tests the error sees `Other`, not the fault
- **B: `read_json` returns `T!http::BodyError` (status and fault)**, and the handler maps it on a line
  + the fault is in hand − every handler writes the 400; `try` can't pass it
Why A: the common case is `try`, and it gets the right status and body. axum's `Json<T>` rejection answers 415, 413 or 400 itself, as A does. Confidence: medium-high. B's in-hand fault could be added beside A, as `req.body_fault()`. Easiest to reverse: A.

### Question 335: where a value `http::ClientRequest.json` can't write fails

`ClientRequest.json(method, url, value)` writes the value when the request is made, and a NaN or text that isn't UTF-8 can't be written. The server's `Response.json` answers 500 for it, but a client has no one to answer.
```rust
let request = http::ClientRequest.json(http::Method.Post, url.clone(), order)  // A: a plain value
var response = try client.send(request, io.within(5s))                        // A: BadBody here
```
- **A: `send` fails with a new `std::IoError.BadBody`** (recommended), before a byte goes out, as with `BadUrl`
  + one error type for every client failure; `json` stays a plain value like `text`, `bytes` and `form`; reqwest's `.json(&v)` also reports at `send` − only the kind is given: which value failed, and why, isn't said
- **B: `json` returns `ClientRequest!serde::SerializeError`**, so `try` goes at the construction, as with Go's `json.Marshal`
  + the fault is in hand, at the line that made it − a second error type on a fetch's path, wrapped by hand (`try` never converts), and `try` on every JSON request though few values can fail
Why A: the client's rule is one error type, and the value is the program's bug, as on the server. Not `Other`: on the server `try` still sends the status, while a client has only the kind, and each of its other refusals before sending has its own kind. Risk: a handler may read `BadBody` as a body the client sent wrong, which the server's reads report as `Other`. Confidence: medium. A client that must say which field failed calls `json::serialize` itself and sends `bytes`. Easiest to reverse: A.

### Question 336: what `response->read_json<T>` refuses and with what

The reply's read has the same shape as the request's, `try response->read_json<T>(limit, io)`, but a client has no 400 to send, and the fault (`qty: expected an integer (byte 23)`) can't ride on a `std::IoError`.
- **A: `BadResponse` for a document `T` can't read, `TooLarge` past the limit; `content-type` not checked** (recommended)
  + one line in the common case; a reply labelled `text/plain` still reads (Go, reqwest and `requests` don't check)
  − the fault's text is lost: a program that reports it uses `read_all`, then `json::deserialize<T>`
- **B: no reply reader.** `read_all`, then `json::deserialize<T>(own text)`, with two errors to wrap
  + the fault is in hand − two calls and two wraps in every JSON client, the form the server's door replaced
Why A: most clients treat a reply they can't read as the service's fault and stop. Confidence: medium. The fault kept on the body (`response.body.fault()`) could be added beside A, and a media-type check if replies mislabelled as JSON show up. Easiest to reverse: A.

### Question 337: how much of a 400's fault text `read_json` sends

The fault can quote the client's text (a map key, a `serde::invalid` message), and escaping takes up to 4 bytes per byte, so a 1 MiB limit allowed a 4 MiB 400.
- **A: at most 1 KiB as sent, cut where an escape or a character starts, with `…` at the cut and ` (byte N)` kept** (recommended), for example `tag: not a tag: AAA…AAA… (byte 8)`
  + bounded whatever the limit; the location, which is what a caller fixes by, is always there − a long path loses its end
- **B: only the fault's kind and location, with no quoted text**, for example `tag: invalid (byte 8)`
  + nothing of the client's text is echoed − a type's own message (`not an email address`) is gone
Why A: the message is the useful part, and 1 KiB holds every fault a person reads. Go's `http.Error` echoes whatever it is given, and axum's `Json` rejection echoes the whole serde text. Confidence: medium-high; the number is arbitrary. Easiest to reverse: A.

### Question 338: should form refusals have distinct error kinds?

A client already gets 415 or 400 when the handler passes up a media-type or encoding failure from `req->read_form(limit, io)`. This question decides what the handler sees if it catches the error itself.

- **A: `std::IoError.Other` for both (recommended).** No new error kinds, but the handler can't tell the refusals apart from the error alone.
- **B: a kind for each refusal.** The handler can tell them apart, but every exhaustive `std::IoError` match needs the new cases.

Why A: the common case uses `try` and gets the right status. Confidence: medium. Prefer B if a server needs to handle those failures differently. Easiest to reverse: A.

### Question 339: a generic callback parameter, as `report_faults_to_stderr` uses (`std` only so far)

`http::report_faults_to_stderr` has to match `serve`'s callback for the exact app type, even though it ignores the app, so it uses a type parameter where an ordinary one-use parameter would take an interface. An interface in the signature wouldn't match the callback. Should this stay an allowance local to `std`, or may a program declare the same kind of generic callback?
