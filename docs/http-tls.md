---
id: http-tls
title: HTTP and TLS
section: recipes
summary: http::Routes handlers, JSON bodies, streaming responses, http::serve and shutdown, httptest, and http::Client over https
aliases: [http, https, tls, ssl, server, client, router, routes, handler, request, response, rest, api, stream, sse, httptest, fetch, get, post, timeout, certificate]
---

# HTTP and TLS

- [Routes](#routes): Register handlers on `http::Routes<A>`; each borrows the app.
- [Cookies](#cookies): Read request cookies and add response cookies.
- [JSON Bodies](#json-bodies): Decode bounded JSON bodies and return JSON responses.
- [Compressed Bodies](#compressed-bodies): Send answers as gzip or zstd, take compressed requests, and ask for compressed answers.
- [Streaming](#streaming): Own a request to open a streaming response.
- [Serving](#serving): Use `http::serve` with a listener and a shutdown stop.
- [Testing Handlers](#testing-handlers): Call a handler through its routes with `httptest::call`.
- [Testing Clients](#testing-clients): Run a simulated origin to test client code without a live server.
- [Client](#client): Reuse a client and give its sends and reads a deadline.
- [Direct TLS](#direct-tls): Open a TLS connection and choose its certificate roots.

`std::http` is an HTTP/1.1 server (plain HTTP: put a TLS proxy in front) and an `http://` / `https://` client.

## Routes

A handler is a declared `fn(req, app: A, io: std::Io) http::Response!std::IoError` added to an `http::Routes<A>` table; `A` is your app type, borrowed by every handler. The mode of `req` sets its use:

| Parameter | Use |
|---|---|
| `req: http::Request` | reads the head: `req.parameter(name)`, `req.query`, `req.headers`, `req.cookie(name)` |
| `req: mut http::Request` | also reads the body: `kova doc http-tls#json-bodies` |
| `req: own http::Request` | opens a stream: `kova doc http-tls#streaming` |

- `{name}` matches one nonempty path segment. A final `{name...}` matches the rest after its `/`, possibly empty: `/files/{path...}` matches `/files/` but not `/files`.
- The more specific pattern wins, whatever the order of `add`: `/items/new` beats `/items/{id}`. Routes that overlap with neither more specific, and malformed patterns, panic at `add`.
- Segments are percent-decoded before matching; `%2F` stays inside its segment (`req.escaped_path` is as sent). A malformed `%` escape or a decoded `.` or `..` segment gets 400 before routing. A repeated single-value header such as `authorization` also gets 400.
- `req.parameter(name)` is a view into the request: `.clone()` it to keep it or pass it to `Response.text` (`view-store`). A name the pattern lacks panics. `req.query.first(k)` and `req.headers.first(name)` give `?String`; `req.query.values(k)` iterates repeats. Header names ignore case.
- When you print a request, response or header, `${x}` and `${x:?}` hide the values of `Authorization`, `Proxy-Authorization`, `Cookie` and `Set-Cookie`, regardless of case. Printing an `http::Cookie` hides its value too. This also applies inside other values. Code still reads and sends the original values. Printing a string you read from a header or cookie shows it in full.
- Answers: `http::Response.empty(status)`, `.text(status, text)`, `.json(status, value)`, `.bytes(status, content_type, bytes)`; more headers with `answer.headers->put(name, value)`. `put` and `add` store any line; one that can't be sent (`kova doc http::Headers.put`), as Content-Length or a Set-Cookie line not from `add_cookie`, makes the answer a 500 with a server fault. `std` answers an unmatched path with an empty 404. If the path matches but the method does not, it answers 405 (with `allow`), or 204 for `OPTIONS`. Without a matching `HEAD` route, `HEAD` uses `GET` and sends no body.
- To send your own 404 body, register `/{rest...}` for each method you want to cover. A more specific route for that method wins. The catch-all is a route, not a global error hook: it also changes which methods match a path for automatic 405 and `OPTIONS` answers.
- Only a `std::IoError` passes through `try`. Before streaming, a handler failure gives a 500 and records a server fault unless the server already refused the body (for example, 413 for an oversized body). A broken connection or shutdown can leave the client without an answer. Map your own failures to a status on a `return` line.

```kova
import std
import std::http
import std::httptest
import std::testing

fn get_item(req: http::Request, _: u8, _: std::Io) http::Response!std::IoError {
    let format: String = req.query.first("format") ?? "text"
    return http::Response.text(200, "item ${req.parameter("id")} as ${format}")
}

fn not_found(_: http::Request, _: u8, _: std::Io) http::Response!std::IoError {
    return http::Response.text(404, "no such item")
}

test "routing" (sim: testing::World) {
    var routes = http::Routes<u8>.new()
    routes->add(http::Method.Get, "/items/{id}", get_item)
    let missing = http::ClientRequest.new(http::Method.Get, "http://app/missing")
    let empty: httptest::Recorded = try httptest::call(routes, 0, missing, sim.io())
    testing::expect(empty.status == 404)
    testing::expect(empty.body == "")

    routes->add(http::Method.Get, "/{rest...}", not_found)
    let fallback: httptest::Recorded = try httptest::call(routes, 0, missing, sim.io())
    testing::expect(fallback.status == 404)
    testing::expect(fallback.body == "no such item")
    let request = http::ClientRequest.new(http::Method.Get, "http://app/items/a%2Fb?format=json")
    let got: httptest::Recorded = try httptest::call(routes, 0, request, sim.io())
    testing::expect(got.body == "item a/b as json")
}
```

## Cookies

Read a cookie with `req.cookie(name)`; send one with `answer.headers->add_cookie(http::Cookie{ name: "theme", value: "dark", .. })`. The defaults are `secure: true`, `http_only: true`, `SameSite.Lax`, path `/`, current host only, and session lifetime. Set `max_age` for a persistent cookie.

## JSON Bodies

- `try req->read_json<T>(limit, io)` reads the whole body as a `T` (unknown keys skipped). Propagating its failure with `try` lets `std` answer: 415 unless the content type is `application/json` or `application/...+json`, 413 over `limit`, 400 with the decode error as the body. If you test the error yourself, your response is sent instead, but you see only the `std::IoError` kind.
- `http::Response.json(status, value)` takes any `serde::Serialize`. A `String` becomes a quoted JSON string. Send JSON text you already have with `http::Response.bytes(status, "application/json", text)`. Marks: `kova doc json-and-serde`.
- Other bodies: `req->read_form(limit, io)` gives the `http::Params` of a urlencoded form; `req.body->read_all(limit, io)` gives the raw text; `req.body->read(mut buf, io)` reads in pieces.
- `read_json` and `read_form` refuse a compressed body, and `try` answers 415, unless the handler calls `try req->decompress_body(limit)` first: [Compressed Bodies](#compressed-bodies).

```kova
import std
import std::http
import std::serde

struct Item implements serde::Serialize, serde::Deserialize {
    name: String #key("name"),
}

pub fn create_item(req: mut http::Request, _: u8, io: std::Io) http::Response!std::IoError {
    let item: Item = try req->read_json<Item>(64 * 1024, io)
    if item.name.len() == 0 {
        return http::Response.text(422, "name is required")
    }
    return http::Response.json(201, item)
}
```

To send your own JSON error document, read the raw body with a limit and call `json::deserialize` yourself. `read_all` does not check the content type; check `req.headers` first if your endpoint requires a JSON media type. Here, a body over the limit gets a JSON 413, and invalid JSON or a document that doesn't fit `Item` gets a JSON 400.

```kova
import std
import std::http
import std::json
import std::serde

struct Item implements serde::Deserialize, serde::Serialize {
    name: String #key("name"),
}

struct Problem implements serde::Serialize {
    message: String #key("error"),
}

pub fn create_item(req: mut http::Request, _: u8, io: std::Io) http::Response!std::IoError {
    let text: String!std::IoError = req.body->read_all(64 * 1024, io)
    if text.error == std::IoError.TooLarge {
        return http::Response.json(413, Problem{ message: "body too large" })
    }
    if text.error != null {
        return text.error
    }
    let item: Item!serde::DocumentError = json::deserialize<Item>(own text)
    if item.error != null {
        return http::Response.json(400, Problem{ message: "expected an item with a name" })
    }
    return http::Response.json(201, item)
}
```

## Compressed Bodies

Nothing is compressed or decompressed unless a line asks for it: there is no switch for a whole server or client.

```kova
import std
import std::http

pub fn catalogue(req: http::Request, items: List<String>, _: std::Io) http::Response!std::IoError {
    return http::Response.json(200, items).compressed(req)
}

pub fn add_items(req: mut http::Request, io: std::Io) List<String>!std::IoError {
    try req->decompress_body(1 << 20)
    return try req->read_json<List<String>>(1 << 20, io)
}

pub fn fetch_items(client: http::Client, url: String, io: std::Io) List<String>!std::IoError {
    let io_request: std::Io = io.within(10s)
    var request = http::ClientRequest.new(http::Method.Get, url.clone())
    request->accept_compressed(1 << 20)
    var response: http::ClientResponse = try client.send(request, io_request)
    return try response->read_json<List<String>>(1 << 20, io_request)
}
```

Sending an answer:

- `.compressed(req)` sends the answer as gzip or zstd if the request's Accept-Encoding takes it and it gets smaller. Headers can be set before the call or after it.
- `std` sets Content-Encoding and adds `vary: accept-encoding`. It leaves a body under 1 KiB plain, and one that is coded already, partial (206), beside a digest header, or of a type with its own compression, as `image/png`.
- **Not for a secret beside text a request can choose**, as a CSRF token in a page that repeats the search term: the size of the answer tells of the secret.
- A strong `etag` goes out weak, `W/"7"`, when the answer is compressed. If the handler answers 304, use a weak tag throughout and call `.compressed(req)` on the 304 too, for its `vary`.
- Compressing is computation in the server's own thread: other connections on that thread wait. Send an answer of several MB as a stream.
- `http::Stream.open_compressed(own req, status, headers, io)` in place of `open` compresses a stream, as gzip. Each `write` still goes out at once, so put a `std::BufferedWriter` in front of small ones: line by line, a file can come out larger than plain. An open one holds about 340 KB.

Reading a body that came compressed, that is with a Content-Encoding header other than `identity`. Every read of one fails with `Unsupported`, and in a handler `try` then answers 415, unless one of these lines came before the first read:

- `try req->decompress_body(limit)` in a handler has every read give what the body decodes to, from gzip or zstd; a plain body reads as ever. `limit` is the most it gives in all, plain or not. `try` answers 415 for another format, 413 past the limit and 400 for damaged data. A few hundred bytes can decode to `limit`, so keep it small, and put `io.within(d)` around the read of a client you don't trust.
- `request->accept_compressed(limit)` before a client's send asks for zstd or gzip and has the answer's body read decoded, at most `limit` bytes in all (`TooLarge`; damaged data is `Corrupt`). Don't write an Accept-Encoding header yourself: it asks for compressed data and doesn't decode it. In a test, `httptest::call` decodes the answer to such a request too.
- `req.body->keep_compressed()`, or `response.body->keep_compressed()`, gives the bytes as they were sent: in a proxy, on both bodies (pass the header on), to check a webhook signature over the raw body, or to keep a download as the server has it. `read_json` and `read_form` refuse a compressed body even then.
- Only one of them: two panic, and so does one after a read that succeeded.

## Streaming

- Take `req: own http::Request` and call `http::Stream.open(own req, status, headers, io)`. It sends the status and headers at once (chunked) and consumes the request: read and clone what you need from `req` first. `out->write(bytes, io)` sends a piece.
- Every path must end in `return try (own out).finish(io)`, `return (own out).discard()` (the client sees a truncated answer), or an error. Through a `std::BufferedWriter` or a compressing `Writer` over the stream, give up with `return (own out).discard().discard()`: the first gives the stream back. Anything else, such as returning a new `http::Response`, is `unfinished-writer`.
- The handler's `io` stops when the client leaves and when the shutdown's grace period ends. A handler that waits for events should keep the shutdown `std::Stop` in the app and wait through `io.until(stop)`.

```kova
import std
import std::http

pub fn csv(req: own http::Request, rows: List<String>, io: std::Io) http::Response!std::IoError {
    var headers = http::Headers.new()
    headers->put("content-type", "text/csv")
    var out = try http::Stream.open(own req, 200, headers, io)
    for row in rows {
        try out->write("${row}\n", io)
    }
    return try (own out).finish(io)
}
```

## Serving

`http::serve(mut listener, routes, app, limits, shutdown, record, io)` owns the accept loop, a task per connection, keep-alive, the limits and the shutdown. It returns after the shutdown has drained.

- The app type must be `std::AnyThread`: mutable state goes behind a `std::Mutex` (`kova doc concurrency#mutexes`).
- `http::Limits{ .. }` takes the defaults: `head_time` 10s, `head_size` 64 KiB, `body_idle` 30s, `write_time` 30s, `grace` 10s. `body_idle` limits each wait for body bytes, not total time. A body read timeout propagated with `try` gives 408 for the server’s idle limit but 500 for the handler’s own `io.within(d)`. `Limits` does not cap the number of connections.
- On `shutdown`, `serve` stops accepting and closes idle connections; in-flight handlers keep `io` for `grace`.
- `record` observes an `http::Exchange` after each attempted exchange: `id`, `method`, `escaped_path`, `pattern`, `status`, `received` and `sent` (payload bytes), `elapsed`, `complete`, and `server_fault`. The method, path, pattern and final status can be absent. `http::report_faults_to_stderr` prints only server faults; `std` prints nothing else.

Use `req.id` in the handler and `e.id` in `record` to find the lines for one request (`kova doc logging#one-request`). The server makes a fresh random id even if it refuses the request, can't parse its head or loses the client. It doesn't add the id to the response. A client's own id is untrusted text: read `req.headers.first("x-request-id")` and log it separately if needed. The server's id is an identifier, not a secret.

```kova
import std
import std::http
import std::log
import std::net

struct App {
    state: std::Mutex<State>,
    log: log::Logger,
}

struct State {
    visits: u64,
}

fn record_visit(req: http::Request, app: App, io: std::Io) http::Response!std::IoError {
    let visits: u64
    lock mut app.state {
        app.state.visits += 1
        visits = app.state.visits
    }
    let request: log::Logger = app.log.with([log::field("request", req.id)])
    request.info("visit", [log::field("count", visits)], io)
    return http::Response.text(200, "${visits}")
}

fn record(e: http::Exchange, app: App, io: std::Io) {
    app.log.info(
        "exchange",
        [
            log::field("request", e.id),
            log::field("status", e.status),
            log::field("fault", e.server_fault),
        ],
        io,
    )
}

pub fn serve_until_signal(address: String, io: std::Io) !std::IoError {
    var listener = try net::Listener.open(address, io)
    let app = App{
        state: std::Mutex<State>.new(State{ visits: 0 }),
        log: log::Logger.new(log::Level.Info, log::Form.Text),
    }
    var routes = http::Routes<App>.new()
    routes->add(http::Method.Post, "/visits", record_visit)
    let shutdown = std::Stop.on([std::Signal.Interrupt, std::Signal.Terminate], io)
    let limits = http::Limits{ grace: 30s, .. }
    http::serve(mut listener, routes, app, limits, shutdown, record, io)
}
```

The handler borrows the mutex, and only the `lock mut` block accesses the state. Copy the count out so the lock is released before logging or making the response.

## Testing Handlers

`httptest::call(routes, app, request, io)` borrows `app` and serves one `http::ClientRequest` through the table as `serve` would, with the same routing and limits. It gives an `httptest::Recorded`: `status`, `headers`, `body`, and the `exchange` record.

- With `sim.io()` it runs in memory. The world's seed makes `got.exchange.id` repeatable. The URL must be `http://` (its host is never looked up). Check `got.exchange.server_fault` for server errors.
- `httptest::call_and_leave(routes, app, request, bytes, io)` reads `bytes` of the answer and disconnects, for handlers that must notice a client leaving.

In a simulated world, starting `http::serve` or running `httptest::call` or `httptest::call_and_leave` draws 16 bytes from the world's random stream. This changes later draws through the same `io`. The server gives each connection its own stream in accept order. More requests on one connection don't change the ids on another or draw more bytes from the world.

## Testing Clients

To exercise the real client code without a real server, open a listener in the simulated world and start `http::serve` in a task. Run the client with `io` from the same world. Request a stop so the server leaves the task group when the client is done.

```kova
import std
import std::http
import std::net
import std::testing

fn health(_: http::Request, code: u16, _: std::Io) http::Response!std::IoError {
    return http::Response.text(code, "ready\n")
}

test "client reads from a simulated origin" (sim: testing::World) {
    let io: std::Io = sim.io()
    let io_request: std::Io = io.within(1s)
    var listener = try net::Listener.open("origin:80", io)
    var routes = http::Routes<u16>.new()
    routes->add(http::Method.Get, "/health", health)
    let stop = std::Stop.new()
    let client = http::Client.new(http::ClientConfig.standard())
    taskgroup (io) {
        spawn http::serve(
            mut listener,
            own routes,
            u16(200),
            http::Limits{ .. },
            stop,
            http::report_faults_to_stderr,
            io,
        )
        let request = http::ClientRequest.new(http::Method.Get, "http://origin/health")
        var response: http::ClientResponse = try client.send(request, io_request)
        let body: String = try response.body->read_all(64, io_request)
        stop.request()
        testing::expect(response.status == 200)
        testing::expect(body == "ready\n")
    }
}
```

## Client

- Create one `http::Client.new(http::ClientConfig.standard())` before the loop or worker pool. Share it across requests. `client.clone()` shares the same pool. Read each body to the end to allow reuse.
- `client.send(request, io)` returns at the response head; then `response.body->read_all(limit, io)` (`TooLarge` past `limit`), `response->read_json<T>(limit, io)`, or `response.body->read(mut buf, io)`.
- Every client wait needs a time limit in its `io` chain: put one `io.within(d)` over the send and the body read. Where the compiler sees none (`main`'s `io`, `sim.io()`, a test's `io`), that is `no-time-limit`; otherwise it panics at run time.
- `response.body->read_up_to(n, io)` returns up to `n` bytes, leaving the rest for another read. Unlike `read_all`, reaching `n` does not fail with `TooLarge`.
- If a reused connection fails before the first response byte, `send` may resend once on a fresh connection under the same deadline. It never resends `POST` or `PATCH`, retries a status or body error, or retries after `io` stops.
- The server may have received the first request. If even a second GET would be costly, use a fresh client for that `send`. A failure still doesn't tell you whether it arrived.
- The interim `1xx` heads and the final response head share a 64 KiB budget. Exceeding it gives `TooLarge`. Each request gets a fresh budget, even on a reused connection.
- A 404 or 500 is a response, not an error: check `response.status`.
- Use `http::Url.parse(text)` to validate an absolute HTTP or HTTPS URL and inspect its parts without making a request. It does no DNS lookup or percent decoding. See `kova doc http::Url.parse` for what it rejects.
- Requests: `http::ClientRequest.new(method, url)`, `.text(...)`, `.json(method, url, value)`, `.bytes(...)`, `.form(method, url, params)`; then `request.headers->put(...)` and `request->set_query(params)`. Put outside text in a path segment with `http::percent_encode(text)`.
- Failures are `std::IoError` (`kova doc io#ioerror`); `BadUrl`, `BadHeader` and `BadBody` are refused before anything is sent.
- `ClientRequest.json` defers encoding errors to `send` (`BadBody`). `response->read_json<T>(limit, io)` reports `BadResponse` if the document cannot be decoded, `TooLarge` past the limit, or `Unsupported` for a compressed answer without `accept_compressed`. It does not check the Content-Type header.
- `send` returns a 3xx as is; `client.send_following_redirects(request, io)` follows up to 10 hops. A 303, or a 301 or 302 after POST, becomes a GET with no body. Across origins, only a bodyless GET or HEAD is followed, never from HTTPS to HTTP; of the caller's headers only `accept`, Accept-Encoding, Accept-Language, User-Agent and `range` carry over. A chain that cannot continue gives `RedirectFailed`.
- `std` sends only `host`, framing headers and `accept-encoding: identity`: no user agent, cookie jar or proxy. To fetch compressed, call `request->accept_compressed(limit)` before the send: [Compressed Bodies](#compressed-bodies).
- Stream a request body with `http::ClientStream.open(client, request, io)`. If `out->write(piece, io)` returns `http::Upload.Refused`, stop producing pieces and call `out->finish(io)` for the response. For a known length use `http::ClientStream.open_with_length(client, request, length, io)`: an overlong write gives `TooLarge`; finishing short gives `UnexpectedEof`.
- `https://` uses `std::tls` (TLS 1.3 and 1.2, client only). A null `ClientConfig.roots` means the system's roots. To trust only a private CA: `config.roots = try tls::Roots.parse_pem(pem)`; to add it to the system's, start from `try tls::Roots.system(io)` and call `roots->add_pem(pem)`.
- On iOS, unless `SSL_CERT_FILE` names a bundle, each new TLS connection not verified by an added root asks iOS to verify the server for that name and time with network fetching disabled. Kova checks the same path too. A missing intermediate can cause `CertificateUntrusted`; send the full chain. A refusal by iOS is `CertificateUntrusted`, even for a wrong name or a past date; only a chain to an added root says which. This uses system certificate trust, not URLSession or App Transport Security, and makes no online revocation check. Roots a company manages on its devices are untested. `add_pem` also accepts a chain Kova can verify with the added roots alone, even if iOS would refuse it. To trust **only** your roots, use `parse_pem` or a nonempty `SSL_CERT_FILE`.
- On Android, `tls::Roots.system(io)` uses `SSL_CERT_FILE` if nonempty, otherwise the system certificate files. If no roots load, the default client refuses the server with `CertificateUntrusted`. It may trust a root the user disabled and miss one the user or a company added. It doesn't apply the app's Network Security Configuration. To restrict trust, supply `config.roots` with `parse_pem` rather than adding to the system roots.

```kova
import std
import std::http

pub enum FetchError implements std::Error {
    Io {
        cause: std::IoError,
    },
    Status {
        code: u16,
    },
}

// `client` is the program's one client, borrowed by every caller.
pub fn fetch_text(client: http::Client, url: String, io: std::Io) String!FetchError {
    let io_request: std::Io = io.within(10s)
    let request = http::ClientRequest.new(http::Method.Get, url.clone())
    var response: http::ClientResponse!std::IoError = client.send(request, io_request)
    if response.error != null {
        return FetchError.Io{ cause: response.error }
    }
    if response.status != 200 {
        return FetchError.Status{ code: response.status }
    }
    let body: String!std::IoError = response.body->read_all(1024 * 1024, io_request)
    if body.error != null {
        return FetchError.Io{ cause: body.error }
    }
    return body
}
```

## Direct TLS

For a non-HTTP protocol, pass an open TCP connection to `try tls::Connection.client(own conn, name, roots, io)`. It takes ownership of the socket and verifies the peer for `name`. Use the TLS connection as a reader or writer; `try (own secured).close(io)` sends the TLS closing alert before releasing the connection. See `kova doc network#tcp` for opening the socket.
