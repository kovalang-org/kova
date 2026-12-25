# HTTP server cases

Keep these groups separate: strict native tests compile and run individual entries, and a case shares one deadline across its default, `--seed=7`, and `--sanitize=thread` variants. Keep all three variants for each group. The substring filter `http` still selects the HTTP family, including these cases.

| Case | Coverage |
| --- | --- |
| `http` | Simulated wire exchanges, framing, and limits |
| `http_compressed` | `Response.compressed`: the format that goes out, and the headers beside it |
| `http_compressed_ends` | How a compressed stream ends on the wire: for an HTTP/1.0 client, before a next request, cut short by a client, a stopped `io` or the shutdown |
| `http_content_encoding` | Compressed bodies: every read refuses them on both sides, unless `keep_compressed` was called; the client's `accept-encoding`; reads after a failed one |
| `http_decompress_body` | A compressed request read decoded: limits, refusals, bombs, stopped reads, keep-alive |
| `http_server_cookies` | Cookie parsing, validation, and wire spelling |
| `http_server_early` | Early replies, real connections, and peer disconnect |
| `http_server_headers` | Request lines, headers, and chunk-size parsing |
| `http_server_json` | The shop's JSON orders and replies |
| `http_server_lifecycle` | Handler faults, cancellation, and shutdown |
| `http_server_params` | Path captures, query parameters, and forms |
| `http_server_routes` | Route precedence and relay fallback |

Flat packages cannot import sibling cases. Keep shared shop, client, header client, and simulated script fixtures in sync where copied.

## Client and `httptest` cases

The client cases each run their default tests and repeat them under TSan. Keep simulated shops and scripted peer fixtures in sync where copied.

| Case | Coverage |
| --- | --- |
| `http_accept_compressed` | A compressed answer asked for and read decoded, also from `std`'s own server, and the connection it came on |
| `http_client`, `http_client_simulated` | Requests to a simulated shop and gateway |
| `http_client_peer`, `http_client_response` | Connection reuse, raw replies, and reply parsing |
| `http_client_reuse` | Connection boundaries and simulated world teardown |
| `http_client_resume`, `http_client_excerpt` | Interrupted body reads and bounded excerpts |
| `http_client_json` | JSON, query parameters, and form requests |
| `http_client_time_limits` | Limits for sends, redirects, and buffered reads |
| `http_client_real` | Requests over real sockets |
| `http_client_stream` | Streamed uploads to a simulated shop |
| `http_client_stream_peer`, `http_client_stream_refusals` | Chunk framing and early peer responses |
| `http_client_stream_length` | Sized uploads |
| `http_client_stream_panics` | Request construction and time-limit panics |
| `http_client_stream_real` | Large refused uploads over real sockets |
| `httptest`, `httptest_exchange` | Shop handler and recorded exchange behavior |
| `httptest_json`, `httptest_fault_cap` | JSON refusals and their diagnostic bodies |
