# Resource limits

Roadrunner bounds how much memory and CPU a single connection or peer
can pull in before any handler runs. The goal is that no client, by
sending oversized, malformed, or slow input, can grow a connection's
memory without bound or pin a worker. Every limit on this page is on by
default, except the opt-in per-peer rate guard (`rate_limit`, below).

This page is an operator reference. For the reporting policy, see
`SECURITY.md`. For the exact option types, see
`t:roadrunner_listener:opts/0`.

## HTTP request limits

| Limit | Default | Configurable | Over-limit behavior |
|---|---|---|---|
| Request line | 8 KB | yes | 414 URI Too Long, connection closed |
| Header line | 8 KB | yes | 431 Request Header Fields Too Large, connection closed |
| Header block (cumulative) | 10 KB | yes | 431 Request Header Fields Too Large, connection closed |
| Header count | 100 | yes | 431 Request Header Fields Too Large, connection closed |
| Body (`max_content_length`) | 10 MB | yes | 413 Payload Too Large |

The request line, header line, header block, and header count caps are
tuned under `{http1, #{...}}` in the `protocols` list, with the keys
`max_request_line`, `max_header_line`, `max_header_block`, and
`max_header_count`. A chunked body's trailer block obeys the same header
caps and is rejected the same way.

The responses to HTTP/1.1 requests that arrived together (pipelining) are
written together, but never held past about 64 KB plus one response. So a
client that sends many small requests for large responses and reads
nothing makes the connection wait on the socket, as one response would,
and `send_timeout` closes it.

The `http1` `active` key sets how many socket reads a connection takes
before it asks the socket for more: `once` asks before every request.
Unset, it is `16` on TLS, where each ask is a call into the TLS
connection process, and `once` on plain TCP. A connection can hold up to
that many unread reads in its mailbox.

The body cap is enforced across all three protocols. For HTTP/1.1 it
covers both `Content-Length` and `Transfer-Encoding: chunked` requests:
the cap is checked as the body is read (a chunked body on its declared
size line), so an oversized body is rejected without buffering the whole
thing. The chunk extensions of a chunked body count toward it too: they are
not content, but could otherwise make a small body any length on the wire. The 413 goes out first and the connection then closes, reading and
dropping what the client still sends for up to the `http1` `linger_timeout`
(1 s by default) or until it closes, so the client reads the 413 rather than
losing it to a reset. HTTP/2 and HTTP/3 accumulate DATA frames against the same cap; an
over-cap body answers `413 Payload Too Large` and resets the stream
(`RST_STREAM(NO_ERROR)` on h2, `STOP_SENDING` on h3) so the client stops
sending.

A route can set its own cap with the `max_content_length` key of its map
form, larger or smaller than the listener's; it applies to the requests
that route answers, and requests no route answers keep the listener's.
`infinity` sets no cap on a route whose handler reads its body as it
arrives (`body_buffering => manual`), where the handler decides how much
it holds; with `auto`, where the listener reads the body whole first, the
route keeps the listener's cap. Chunk extensions have no limit there
either. A manual read holds only what it asks
for: a chunk over 64 KB comes in parts as it arrives, whatever size it
declares, and a body the handler leaves unread is read and dropped 64 KB
at a time after the response, within the request's deadline, so an
uncapped body takes time but not memory.
HTTP/1.1 routes each request before reading its body, so the route's cap
governs the read, the `100 Continue` answer and the early 413. HTTP/2 and
HTTP/3 hold a body to the listener's cap and ask its route when the body
grows past it, so a larger route cap lets it continue. A smaller route
cap is checked once the request is routed, after its body is in; a
request that sends `Expect: 100-continue` gets the 413 from its headers
alone.

## WebSocket limits

A WebSocket message is the WS analog of a request body, but it lives on
a long-lived connection, and an unfinished one stays there until the
client sends the rest. So its caps default to 1 MB, below
`max_content_length`'s 10 MB. Both are enforced before the payload
reaches the handler, and crossing either closes the connection with
RFC 6455 code 1009 (message too big). A budget shared by all of a
listener's sessions bounds what their unfinished messages hold
together; a fragment over it closes its connection with 1013 (try
again later), or with 1009 when its message alone would hold more than
the whole budget.

These are configured under the `ws` listener option as a nested map,
e.g. `ws => #{max_frame_size => N, max_message_size => N}`.

| Limit | Default | What it bounds |
|---|---|---|
| `ws.max_frame_size` | 1 MB | one frame's declared payload, checked on the frame header before the body is buffered |
| `ws.max_message_size` | 1 MB, or `max_frame_size` when only that is set and larger | a reassembled message: the running total across fragments, and the decompressed size when permessage-deflate is negotiated |
| `ws.max_unfinished_bytes` | 64 MB | the bytes all of the listener's sessions hold in unfinished (fragmented) messages, counted from each message's first fragment; `0` refuses every fragmented message that waits for more bytes, `infinity` counts nothing |
| `ws.active` | `once` on plain TCP, 16 on TLS | unread socket reads a session can hold in its mailbox |
| `ws.recv_buffer` | adaptive, `idle_recv_buffer` up to `recv_buffer`, on plain TCP | bytes one socket read can carry, and what each connection holds for it |
| `ws.compress` | `false` | whether a client's permessage-deflate offer is accepted; a compressed connection holds zlib state for its lifetime, about 290 KB with `true` and about 50 KB with `#{server_window_bits => 12, client_window_bits => 12, mem_level => 4}` |

Notes:

- unset, `ws.recv_buffer` adapts on plain TCP: a session reads with the
  listener's `idle_recv_buffer` (4 KB by default), grows the buffer
  for a frame whose header announces more (up to the listener's
  `recv_buffer`), keeps it while large and small messages mix, and goes
  back after 16 small messages in a row, so a large frame still arrives in
  one read. On TLS, whose records run up to 16 KB, or with a size set, the
  buffer is fixed
- `max_message_size` must be `>= max_frame_size`; a listener configured
  otherwise refuses to start. Set only `max_frame_size`, and
  `max_message_size` rises to match it. A session's own options
  (`t:roadrunner_ws_handler:upgrade_opts/0`) follow the same rise, and a
  size cap there outside `0..16#7FFFFFFF` fails the upgrade as a handler
  crash, answered `500` before any `101`; they are not checked for `>=`,
  so an upgrade that sets only a smaller `max_message_size` closes frames
  over it with 1009
- a fragmented message is held in about as many bytes as it has
  received, so the most one connection holds for an unfinished message
  is close to `max_message_size`, and a client decides how long it
  holds it. Without a budget, plan memory for connections ×
  `max_message_size` (1 MB × 1,000 connections is 1 GB); the budget
  caps the total instead, so a small box can keep a generous
  per-connection cap. The default budget, 64 MB, holds 64 messages at
  the 1 MB cap at once: raise it where many clients send large messages
  in fragments at the same time. Raise `max_message_size` only for
  routes that need larger messages, through the upgrade's own options
- each fragment that leaves its message unfinished takes what
  `max_message_size` charges it from `max_unfinished_bytes`, and the
  message gives it all back when its final fragment arrives or its
  session ends, however it ends. A message sent in a single frame never
  touches the budget, nor does a fragmented one whose final fragment
  arrives in the same read as its first (it is handed on without
  waiting, as a single frame is), so a client that never fragments (a
  browser sending small messages) is never refused by it. A fragment
  the budget cannot hold while other messages fill it closes its
  connection with 1013 rather than 1009: the message is within its own
  cap, and the budget frees up as those messages end, so the client may
  send it again later. A fragment that would take what its message
  holds past the whole budget, which a route's larger
  `max_message_size` allows, can never be held, and closes with 1009;
  the final fragment takes nothing, so a message whose last fragment
  brings it past the budget still ends. While an attacker holds the
  whole budget, fragmented messages from other clients are refused too;
  whole messages and the rest of the server keep working
- a session killed while it holds part of a message (an exit signal from
  a linked process, `max_heap_size`, `exit(Pid, kill)`) gives its bytes
  back at the next `slot_reconciliation` tick, or, with that reaper off,
  when the listener restarts; a kill in the instant a fragment is
  counted, or a message given back, can leave that fragment or that
  message counted until the restart. Sessions that outlive their
  listener count against its budget, not the budget of a listener
  started after it
- what `max_unfinished_bytes` does not count: a frame still arriving,
  which `max_frame_size` bounds per connection, and the copy a message
  makes once its final fragment arrives, before the handler gets it. The
  session gives a message of 64 KB or more back to the system within
  about a second of handling it, also when nothing else arrives; an idle
  session can keep a few hundred KB of smaller ones until it next
  collects or hibernates (`ws.hibernate_after`)
- `roadrunner_listener:info/1` reports the budget under `ws`: the bytes
  counted against it now (`unfinished_bytes`, which a fragment being
  refused can take over the budget for an instant) and how many sessions
  were closed over it (`unfinished_rejected`)
- a continuation frame that would take its message over
  `max_message_size` closes the connection on its header, before its
  payload is read
- each fragment is charged at least a small fixed overhead toward
  `max_message_size`, so a flood of empty or tiny continuation frames
  still reaches the cap
- permessage-deflate is inflated in bounded chunks against
  `max_message_size`, so a small high-ratio frame cannot expand into
  gigabytes before the cap fires
- the replies to frames that arrived together are written together, but
  never held past about 64 KB plus one reply, so a client that sends many
  small frames with large replies and reads nothing makes the session
  wait on the socket, as one reply would
- a session answers up to 16 pings per write with a pong each; past that
  it answers only the latest (RFC 6455 §5.5.3), so a client that floods
  pings and reads nothing has a few pongs queued per write, not one per
  ping; once the kernel holds `max_unsent_bytes` the session waits, and
  `send_timeout` closes the connection

When a cap closes a connection, roadrunner emits the
`ws_frame_rejected` event (with the cap's `reason`, `max_unfinished_bytes`
for the budget, and the offending `size`) so oversize and flood attempts
are visible to your event handler.

## Form body limits

A form body parsed into terms costs more memory than it takes on the
wire: each urlencoded pair, multipart part, and part header becomes its
own term. The form parsers cap them. `roadrunner_req:read_form/1` uses
the defaults; `roadrunner_qs:parse/2`, `roadrunner_multipart:parse/3`,
and the streaming `roadrunner_multipart:read_part/2` take them as
options:

| Limit | Default | Over-limit behavior |
|---|---|---|
| `max_pairs` (`roadrunner_qs:parse/2`) | 1000 | `{error, too_many_pairs}` |
| `max_parts` (`roadrunner_multipart`) | 1000 | `{error, too_many_parts}` |
| `max_header_count` (`roadrunner_multipart`) | 100 per part | `{error, too_many_headers}` |
| `length` (`roadrunner_multipart:read_part/2`) | 64000 bytes per part's header block | `{error, headers_too_large}` |

`roadrunner_qs:parse/1`, which `roadrunner_req:parse_qs/1` uses, takes
every pair: a query string is already bounded by the request-line limit.
A handler that gets one of these errors answers as it sees fit, usually
with a 400 or 413.

These caps bound one form. To bound how many forms are parsed at once,
give the route that parses them a ceiling of its own (see
[A ceiling per route](#a-ceiling-per-route)).

## gRPC limits

`roadrunner_grpc` adds a per-message cap on top of the body cap. Both are
set in the map given to `roadrunner_grpc:routes/1`, for every service in
it. See the [gRPC guide](grpc.md).

| Limit | Default | What it bounds |
|---|---|---|
| `max_message_size` | 4 MB | one request message, both as it arrives and after it is decompressed; over it the call ends with `RESOURCE_EXHAUSTED` |
| the health and reflection services' messages | 4 KB and 16 KB, not configurable | one request message of `health => true` and `reflection => true`, which only name what they ask about; over it the call ends with `RESOURCE_EXHAUSTED` |
| `max_content_length` | `infinity` | all of a call's request messages together, set on each gRPC route; over it the call ends with `RESOURCE_EXHAUSTED`. With `body_buffering => auto` a route at `infinity` keeps the listener's cap, and a body over it is answered 413 |
| `max_concurrent_requests` | none | the calls each service runs at once, set on each service's route; over it a call is answered `503` (`UNAVAILABLE`), or waits in queue mode. See [A ceiling per route](#a-ceiling-per-route) |

A compressed message is inflated in bounded chunks against
`max_message_size`, so a small message cannot expand into unbounded
memory. gRPC has no limit on a whole call, so a client stream or bidi
stream may go on for as long as it lives: with `manual` buffering a call
holds one message at a time, which `max_message_size` bounds, and flow
control keeps the client to the pace the method reads at. Set
`max_content_length` on the routes to cap what a call may send in all.

<a id="http2-framing-limits"></a>

## HTTP/2 framing limits

The framing layer enforces these. The ones with a `SETTINGS` counterpart
are advertised to the peer in the initial `SETTINGS` frame.

| Limit | Default | Configurable |
|---|---|---|
| Opening: the client's preface and first SETTINGS frame | 10 s in all; on a plain-TCP port shared with HTTP/1.1, also within `request_timeout` of the start | no (fixed) |
| `SETTINGS_MAX_FRAME_SIZE` | 16 KB | no (fixed) |
| `SETTINGS_MAX_CONCURRENT_STREAMS` | 100 | yes |
| HPACK decoder table | 4 KB | no (fixed) |
| Header block (HEADERS + CONTINUATION) | 16 KB | yes |
| Decoded header list (`SETTINGS_MAX_HEADER_LIST_SIZE`) | 32 KB | yes |
| Connection receive window (`conn_window`) | 2^31-1 (the largest allowed) | yes |
| Stream receive window (`stream_window`) | 16 MB | yes |
| Unread socket reads per connection (`active`) | 16 | yes |
| Client PINGs (`ping_policy`) | 1 s apart, 2 closer ones forgiven | yes (`false` disables) |
| Frames that serve no request (`control_frame_policy`) | 1000, then 1000 per 10 s, less 4 per HEADERS or DATA frame sent | yes (`false` disables) |
| Response waiting for the client's window (`send_stall_timeout`) | 60 s with nothing sent | yes (`infinity` disables) |
| Connection lifetime (`connection_age`) | none | opt-in |
| Linger after the closing GOAWAY (`linger_timeout`) | 1 s | yes (`0` disables) |
| A header block, or a body the listener reads whole, still arriving | 60 s | yes, the longer of `request_timeout` and `keep_alive_timeout` |

A frame whose declared length exceeds the negotiated max frame size is
rejected on its 9-byte header, before the body is buffered, with
`GOAWAY(FRAME_SIZE_ERROR)`. A connection closed with a GOAWAY then reads
and drops what the client still sends for up to `linger_timeout` or until
it closes, so the client reads the GOAWAY rather than losing it to a
reset. A client that sends its own `GOAWAY(NO_ERROR)` still gets the
answers to the requests it already sent: the server replies with a
GOAWAY naming the last of them and closes once they are done. Streams over
the concurrency limit are refused with `REFUSED_STREAM`, which a client
may retry (RFC 9113 §8.7).

A body the listener reads whole (`body_buffering => auto`) has the longer
of `request_timeout` and `keep_alive_timeout` to arrive, counted from its
request's headers, so an upload HTTP/1.1 has time for has it here too.
Past that it is answered `408 Request Timeout` and its stream reset with
`NO_ERROR`, whatever else the client sends meanwhile; the connection and
its other streams go on. A header block (HEADERS plus its CONTINUATION
frames) has as long, and closes the connection with
`GOAWAY(ENHANCE_YOUR_CALM)` past it, as no other frame can come before it
ends. In `manual` mode the handler's read has its own deadline
(`request_timeout`, below).

A stream the client resets is closed for the client, but its handler may
still be running: it learns of the reset at its next read or write, and
it is not stopped, so it can clean up. Until it ends it still counts
toward the concurrency limit, so a client that opens and resets streams
in a loop (the HTTP/2 rapid reset attack, CVE-2023-44487) runs no more
unfinished handlers at once on a connection than the limit allows. The
limit counts streams whose response is not complete: a handler that keeps
working after its response is complete no longer counts (RFC 9113
§5.1.2), and a reset does not make it count again; `max_concurrent_requests`
bounds those. When the handlers of reset streams fill the whole limit on
their own and the client keeps opening streams, it is refused as many
times as the limit, then the connection is closed with
`GOAWAY(ENHANCE_YOUR_CALM)`. The count starts over each time one of
those handlers ends, and a client that still has streams of its own open
is only refused, so a client that resets its requests now and then is
not closed for it.

A client may ping no more than `ping_policy` allows, the keepalive
enforcement gRPC servers apply: a PING less than `min_time` after the
client's last one is a strike (with no request open and
`permit_without_stream => false`, one less than two hours after it), and
the strike past `max_strikes` closes the connection with
`GOAWAY(ENHANCE_YOUR_CALM)` and the debug data `too_many_pings`. A PING
right after a response's HEADERS or DATA is never a strike, so a client
that pings as it reads is not closed for it. The default (1 s, 2
strikes) stops a PING flood (each PING costs the server an answer) and
no usual client meets it; gRPC's own servers enforce 5 minutes and no
PINGs without a call, which a listener for gRPC alone can match (see
[gRPC keepalive](grpc.md#keepalive)). The connection closes with the
reason `too_many_pings` in `listener_conn_close`.

Some frames make the server work without serving anything (RFC 9113
§10.5): SETTINGS (each one answered with an ACK), WINDOW_UPDATE,
PRIORITY, frames of an unknown type, DATA frames that carry nothing and
do not end their stream, PING ACKs the server did not ask for, RST_STREAM or DATA frames on a stream already
closed, a request reset while no handler runs for it, a request the
server refuses or finds malformed, and header blocks on a stream the server reset. DATA the
client sent on a stream before it saw the server reset it is not
counted, up to the receive window the stream had left, as that much may
have been on its way (each frame is charged at least 16 KB of it, so a
window sent a byte at a time is not free), nor is a WINDOW_UPDATE that
lets out DATA the server was holding back or gives back what DATA took
from a window. On a stream that has ended every WINDOW_UPDATE is counted,
as the server no longer knows what its DATA took. A SETTINGS frame that changes
the initial window counts more, as the server has to go through all open
streams for it: with up to 100 of them once more for each, with more 100
times, or a quarter of their number if that is more, up to 500, and never
less than once for each stream whose window it closes. Ten such frames let
waiting DATA out at once, and one more every 100 ms; DATA that a further one
makes room for goes out within 100 ms. DATA held back goes
on once there is credit for half of the client's initial window, but for
256 bytes at least and 4,096 at most, or for all that is left, or after
100 ms: a client whose windows are smaller than 512 bytes may wait up to
100 ms at a time for more. `control_frame_policy`
bounds these frames, against the SETTINGS, empty frames
(CVE-2019-9518), WINDOW_UPDATE and PRIORITY (CVE-2019-9513) floods. Each
HEADERS or DATA frame the server sends takes 4 off the count. The first
`max` frames are free; past them a client may send `max` more per
`window` milliseconds, and one more within the window closes the
connection with `GOAWAY(ENHANCE_YOUR_CALM)` and the reason
`{protocol_error, enhance_your_calm}` in `listener_conn_close`. A
browser sends a handful of these as it connects (its SETTINGS, a
WINDOW_UPDATE, the ACK of the server's SETTINGS, maybe a few PRIORITY
frames), and a client reading a response sends a WINDOW_UPDATE or two
per DATA frame it reads, which the 4 that frame takes off covers, so the
default (1000, then 1000 per 10 s) is far above what clients send. A
flood with no response in between is closed at its 2001st frame, and a
client that buys the response a byte at a time to earn credit gains no
more than 4 frames per DATA frame. PINGs are left to `ping_policy`. An
empty CONTINUATION frame that does not end its header block closes the
connection at once (see the CONTINUATION flood below).

A response goes out as fast as the client's flow-control windows allow
(RFC 9113 §5.2), and what they hold back waits in the server: a buffered
body in full, as does a file of up to 16 KB (neither holds an in-flight
slot meanwhile), a streamed one a chunk at a time, its handler waiting for
each chunk to go out before it sends the next. The body waits as one
binary, its byte size and no more, so a stream holds at most its
response body back and a connection at most `max_concurrent_streams`
of them. A client that never opens its windows (a
`SETTINGS_INITIAL_WINDOW_SIZE` of 0 and no WINDOW_UPDATE) would keep
them waiting for as long as it holds the connection, so a stream whose
response has waited `send_stall_timeout` milliseconds (60 s unless set)
is reset with `CANCEL`, and its body dropped. A stream waiting for its
own window counts from when nothing more was sent on it; one waiting
for the connection window counts from when no DATA at all went out on
the connection, so the streams queued behind one the client is reading
are not reset. Its handler, if it is still sending, stops as on a client
reset, and keeps its in-flight slot until it ends. A gRPC call reset so
ends `CANCELLED` with the stop reason `send_stall` (see the [gRPC guide](grpc.md#telemetry)). Each DATA frame sent
starts the wait over, so a slow client that keeps reading is not reset,
nor is a stream with nothing to send, such as an event stream between
events. A minute with nothing read is far longer than a client that is
reading takes; a gRPC client that holds a server stream's window shut on
purpose while it is busy for longer needs a higher timeout, or
`infinity`.

A connection lives as long as it is used unless `connection_age` sets
how long it may: at that age (drawn within 10% of `max` for each
connection, so connections opened together do not close together) it
closes gracefully, as on a drain, and the requests open then may finish
within `grace` (`infinity` unless set), after which they are reset with
`CANCEL`. Behind a load balancer this moves long-lived clients onto
servers added since they connected. `listener_conn_close` carries the
reason `connection_age`, or `connection_age_grace` when the grace ran
out. A gRPC call the grace cuts short ends `CANCELLED` with the stop
reason `connection_age_grace`.

A request whose header block (HEADERS plus its CONTINUATION frames) is
over `max_header_block`, or whose decoded headers are over the
advertised `SETTINGS_MAX_HEADER_LIST_SIZE` (name + value + 32 per field,
RFC 9113 §6.5.2), is answered `431 Request Header Fields Too Large` and
its stream reset with `NO_ERROR`; the connection and its other streams
go on. The block is still decoded first, as every block updates the
connection's HPACK state (RFC 9113 §4.3). The list size defaults to twice
`max_header_block`, and the larger of the two is the most of one block
the server reads: a block that grows past it is the CONTINUATION flood,
and the connection is closed with `GOAWAY(ENHANCE_YOUR_CALM)`. A client
that keeps to the advertised list size and encodes its headers as usual
stays under it; Huffman coding can make some strings longer than they
are, so a block of those can pass it, which the advisory list size
(RFC 9113 §6.5.2) allows. The
concurrency and header caps are tuned under `{http2, #{...}}` in the
`protocols` list, with the keys `max_concurrent_streams`,
`max_header_block`, `max_header_list_size`, `ping_policy`,
`control_frame_policy`, `send_stall_timeout`, `connection_age` and
`linger_timeout`.

`active` sets how many socket reads a connection takes before it asks
the socket for more (`once` asks after every read). On TLS each ask is a
call into the TLS connection process, so a larger value saves CPU. A
connection can hold up to that many unread reads (each up to
`recv_buffer` bytes on plain TCP), so a smaller value bounds that memory
more tightly.

Response headers are held to the client's own limit: a client that sends
`SETTINGS_MAX_HEADER_LIST_SIZE` gets no header section over it (RFC 9113
§6.5.2), counted as name + value + 32 per field, `:status` and the auto
headers (`date`, `alt-svc`) included. A handler response whose headers
are over it is answered `500 Internal Server Error` instead, before
anything is sent, and it is logged, as an error when the client's limit
is 8 KB or more and at `debug` level below that, so a client that
announces a tiny limit cannot fill the log; the request's telemetry and
events report the `500`. Trailers over it come after the status is sent,
so they reset the stream with `INTERNAL_ERROR`, as does a limit too small
for even the 500 or for one of the server's other answers (`404`, `405`,
`413`). Trailers over it are logged as headers are; a limit too small for
any answer is not. Each request is held to the limit known when its handler starts:
a lower limit in a later SETTINGS frame holds for the requests after it
(the setting is advisory, RFC 9113 §10.5.1). With no limit sent there is
none. The connection's own short answers (`413`, `431`, `429`, `503`,
the interim `100`) are not checked: their few fields are far below any
real limit. HTTP/3 does the same with `SETTINGS_MAX_FIELD_SECTION_SIZE`
(below).

<a id="http3-framing-limits"></a>

## HTTP/3 framing limits

| Limit | Default | Configurable |
|---|---|---|
| Field section block (encoded HEADERS) | 16 KB | yes |
| Decoded field section (`SETTINGS_MAX_FIELD_SECTION_SIZE`) | 32 KB | yes |
| `initial_max_streams_bidi` | 100 | yes |
| QPACK dynamic table (`SETTINGS_QPACK_MAX_TABLE_CAPACITY`) | 4 KB | yes |
| QPACK blocked streams (`SETTINGS_QPACK_BLOCKED_STREAMS`) | 16 | yes |
| UDP datagrams waiting for their connection | 2 MB a connection, 2 to 16 MB for those of a QUIC listener together | no |
| Response waiting for the client's credit (`send_stall_timeout`) | 60 s with nothing sent | yes (`infinity` disables) |
| A field section, or a body the listener reads whole, still arriving | 60 s | yes, the longer of `request_timeout` and `keep_alive_timeout` |

A body the listener reads whole (`body_buffering => auto`) has as long to
arrive as on HTTP/2, from its request's headers, and is answered `408
Request Timeout` past it, with a `STOP_SENDING`. A field section has as
long from the stream's first bytes, one that waits on QPACK inserts
included, and gets the same answer: a stream holds up no other here, so
the connection goes on. Trailers obey the field section limits, and a
pseudo-header among them resets the stream with `H3_MESSAGE_ERROR` (RFC
9114 §4.3).

The encoded request field section is capped before it reaches the
handler; an overrun answers `431 Request Header Fields Too Large`, as
does a decoded one over the advertised `SETTINGS_MAX_FIELD_SECTION_SIZE`
(twice `max_header_block` unless set with `max_field_section_size`).
Either refuses that request alone: a field section is decoded on its own
stream, so the connection's other requests go on. The
concurrent client-initiated bidirectional (request) stream count is
advertised to the peer in the QUIC transport parameters, the h3
counterpart to HTTP/2's `max_concurrent_streams`. Both are tuned under
`{http3, #{...}}` in the `protocols` list, with the keys
`max_header_block` and `max_streams_bidi`.

The stream count holds at once, not over the connection's life: each
request stream that closes gives its credit back with a `MAX_STREAMS`
frame (RFC 9000 §4.6), so a connection serves any number of requests,
never more than `max_streams_bidi` at a time. A request the client
cancels (`RESET_STREAM` or `STOP_SENDING`) is not closed until its
handler ends, as on HTTP/2, so cancelling requests in a loop (the HTTP/3
form of the rapid reset attack) runs no more handlers at once than the
limit. A client that opens a stream past its credit breaks the QUIC
limit and the connection is closed with `STREAM_LIMIT_ERROR`.

A response waits in the server for the client's flow-control credit
(RFC 9000 §4.1) as an HTTP/2 one does for its windows, so it has the same
limit: a stream whose response has waited `send_stall_timeout`
milliseconds (60 s unless set) is reset with `H3_REQUEST_CANCELLED`, and
what was left of the response is dropped. A stream without credit of its
own counts from when nothing more was sent on it; one that waits for the
connection's credit counts from when no response data at all went out on
the connection, so the streams queued behind one the client is reading
are not reset. Its handler, if it is still sending, stops as on a client
reset, and keeps its in-flight slot until it ends. Whatever is sent
starts the wait over, so a client that grants a little credit now and
then is not reset. The QUIC idle timeout does not end such a connection
for as long as the client sends anything, a PING included.

A client can hold responses back with credit to spare as well, by
acknowledging nothing: the congestion window then stays shut. The listener's
`send_timeout` (below) covers that on HTTP/3 too: a connection whose client
has acknowledged nothing of what is on its way for that long is closed.
Whatever it acknowledges starts the wait over, so a slow or lossy path does
not end a connection. One whose client goes quiet in the middle of a
response, a phone asleep for instance, does end, also when
`keep_alive_timeout` allows more: raise both for such clients.

A datagram starts a connection, and takes a `max_clients` slot, only when
its first packet is a valid QUIC Initial: one that does not decrypt is
dropped. The handshake it starts has `tls_handshake_timeout` to complete.

UDP lets a sender name any source address, so a client's address is only
known to be its own once it answers. At each of the QUIC listeners (there are
8 of them by default, `{http3, #{listeners => N}}`) 16 clients not known yet
may be in their handshake at once; further ones it asks to prove their address
first, with a QUIC Retry (RFC 9000 §8.1.2). That costs such a client one round
trip, and the server neither a process, a slot nor a signature. A client that
finishes its handshake, within a round trip as a rule, makes room at once. One
that does not, whatever becomes of its connection, makes room after 5 seconds,
or `tls_handshake_timeout` if that is longer. So clients that answer meet this
when many arrive at once, or when others give up. One that returns with a token
from an earlier connection never does. The proof is good only for the address
and port that it was asked of: a client whose port changes in between, as behind
some proxies, does not get in then. All the listeners together have no more
such handshakes than a quarter of `max_clients` (one below 4), so with fewer
than 32 clients some of the 8 listeners ask every new one.

Response headers are held to the client's own limit: a client that sends
`SETTINGS_MAX_FIELD_SECTION_SIZE` (Chrome, quiche and ngtcp2 all do) gets
no header section over it (RFC 9114 §4.2.2), counted the same way (name
+ value + 32 per field, `:status` and `date` included). A handler
response whose headers are over it is answered `500 Internal Server
Error` instead, before anything is sent, and it is logged as on HTTP/2.
Trailers over it come after the status is sent, so they reset the stream
with `H3_INTERNAL_ERROR`, as does a limit too small for even the 500. A
request served before the client's SETTINGS arrive has no limit (RFC
9114 §7.2.4.2).

A client is granted more flow-control credit (RFC 9000 §4.1) for the data
that has arrived in order, not for data that waits behind a gap, so what a
stream holds out of order stays within its window (256 KB), and what all
of a connection's streams hold so within the connection's (1 MB). What has
arrived earns its credit once the connection has taken it in, so a client
that sends many tiny frames faster than they can be read is slowed down to
those windows instead of filling memory. A stream
the client resets gives the connection its credit back (§4.5).

The process of a connection may be behind with the UDP datagrams that come
for it, on a busy server or while it writes a large response. What waits
for it is counted, each datagram with the memory it takes besides its
bytes, and what is past the limit is dropped. To the client that is a
packet lost on the way: it sends the data again and slows down. One
connection may have 2 MB waiting, twice its flow-control window, so all
the data a client can have on its way fits. The connections of one Roadrunner
listener together may have 128 MB. Each of its QUIC listener processes
(`listeners`, 8 unless set) has an equal share of that for its own
connections, 16 MB at most and 2 MB at least, so only more than 64 of them
can hold more than 128 MB. While the share is taken, an upload that falls
further behind gets slower, but goes on.

The share only counts connections with more than 32 KB waiting. Up to that
nothing is dropped, so a new client gets through its handshake on a busy
server too. What these connections have comes on top of the 128 MB: with
the default `max_clients` of 16384, up to 512 MB if every one of them has
32 KB waiting.

`dropped_datagrams` in `roadrunner_listener:info/1` counts what was
dropped. A garbage collection copies what waits, so the process of a
connection with 2 MB of small datagrams waiting was seen to hold 5 MB for a
moment.

Data that arrives ahead of a lost packet waits for it, and each gap left
in a stream makes the frames after it more work to place. A client may
leave up to 256 gaps in one stream and 1024 in all of a connection's
streams together, one for each KB of the window, and past that the
connection is closed with `INTERNAL_ERROR` (RFC 9000 §21.7). Frames that
touch leave no gap, and a lost packet leaves one in each stream it carried,
so a client that fills the window with full packets and loses every other
one leaves about half as many. The handshake's
own messages may leave up to 64 gaps, within the 64 KB held of them, or the
connection is closed with `CRYPTO_BUFFER_EXCEEDED` (§7.5). The server's own
answers to a client's QPACK instructions wait for the client to grant credit
for them; one that never does is closed with `INTERNAL_ERROR` once they pass
64 KB. These limits are
fixed.

The QPACK dynamic table a client may fill to compress its request
headers is capped per connection at `qpack_max_table_capacity` bytes
(name + value + 32 per entry, RFC 9204 §3.2.1), set under
`{http3, #{...}}` too; `0` turns it off. A partial encoder instruction is
buffered only up to the size a valid one can reach.

A request whose headers (or trailers) use table entries still on their
way is held until they arrive (a blocked stream, RFC 9204 §2.1.2). At
most `qpack_blocked_streams` requests of a connection wait this way at
once; a client that goes past that is closed with
`QPACK_DECOMPRESSION_FAILED`. A request waiting on its headers holds no
in-flight slot until they can be read. With `body_buffering => manual`
what a waiting request holds stays within its stream's flow-control
window, or, for one waiting on its trailers, two windows. Otherwise it
holds at most `max_content_length` plus twice `max_header_block` bytes,
frame headers counted, and past that it is answered `413`, since its
route (which may allow a larger body) is not known before its headers
are read. `0` allows no waiting request, and most clients then never use
the table.

## Connection and slow-client guards

| Limit | Default | Configurable | Purpose |
|---|---|---|---|
| `socket_backlog` | 1024; with `num_listen_sockets => auto` on plain TCP 1024 for each acceptor, spread over the sockets | yes | TCP listen backlog (kernel SYN/accept queue depth) of each listen socket |
| `num_listen_sockets` | `auto`: one for every six schedulers on Linux (on FreeBSD with `reuseport`), at most one per acceptor; one on a TLS listener without `proxy_protocol` and elsewhere | yes | how many listen sockets share the TCP port, so new connections do not queue on one; see [Listen sockets](#listen-sockets) |
| `accept_priority` | `high` | yes | how quickly new connections leave the kernel queue under load (TCP only); see [Accepting connections](#accepting-connections) |
| `recv_buffer` | 64 KB | yes | the most one read takes: every read on TLS, a plain-TCP connection once a large request body comes in, a large WebSocket frame |
| `idle_recv_buffer` | 4 KB | yes | the read buffer a plain-TCP connection starts with, and what it holds while it waits for the next request or message |
| `kernel_recv_buffer` | unset (the operating system sizes it) | yes | the kernel receive buffer (`SO_RCVBUF`) of every TCP connection: less kernel memory per connection, slower large uploads; see [Bounding total memory](#bounding-total-memory) |
| `send_timeout` | 60 s | yes (`infinity` disables) | how long a write may wait for a client that takes none of it before the connection closes (responses, files, streamed chunks, WebSocket frames); on Linux 5.11+ (or 5.10.11 / 5.4.93+) the kernel's `TCP_USER_TIMEOUT`, whose wait starts over whenever the client takes more; on older Linux the emulator's as well, and elsewhere, and for a Unix domain socket, the emulator's alone, per write of at most 256 KB, which does not cover `sendfile`; on HTTP/3 the listener's own, for a client that acknowledges nothing of what was sent |
| `max_unsent_bytes` | 64 KB | yes (`infinity` disables) | the most a connection queues in the kernel that is not sent yet (`TCP_NOTSENT_LOWAT`, Linux and macOS), so a client that stops reading holds that much instead of a send buffer of megabytes |
| `max_clients` | 16384 | yes | concurrent connection cap per listener |
| `max_concurrent_requests` | `infinity` | yes | concurrent in-flight request cap per listener (HTTP/2 and HTTP/3, every protocol in `shed` mode) |
| `overload_mode` | `refuse` | yes | what a request over `max_concurrent_requests` gets: refused, queued, or shed with `503` |
| `max_lingering` | 256 | yes | connections lingering at once after a close the client may still be sending into: a response before the request was read to its end, on HTTP/1.1 the close at `max_keep_alive_requests` or after a handler's closing response with pipelined bytes in hand, on HTTP/2 every GOAWAY, and the end of a WebSocket session; over it the close follows at once (`lingers_skipped` in `roadrunner_listener:info/1`); a fixed count, since a lingering connection whose client keeps sending holds about 150 KB |
| `request_timeout` | 30 s | yes | header-read timeout on a fresh connection; in `manual` body mode, also how long the body may take to read (on HTTP/2 and HTTP/3 from dispatch, on HTTP/1.1 within the request's read deadline, which is `keep_alive_timeout` for a connection's later requests), which `roadrunner_req:set_body_timeout/2` changes per request; on HTTP/2 and HTTP/3 with `auto`, the longer of this and `keep_alive_timeout` is how long a body may take to arrive; at most `16#FFFFFFFF` ms, as `keep_alive_timeout` and `tls_handshake_timeout` |
| `max_handshake_size` (in `tls`) | 16 KB; 64 KB where a client may be asked for its certificate | yes | the longest TLS handshake message taken from a client; one announced as longer ends the handshake at once |
| `tls_handshake_timeout` | 5 s | yes | how long a TLS handshake may take, on HTTP/3 the QUIC handshake, before the connection closes and gives its `max_clients` slot back |
| `keep_alive_timeout` | 60 s | yes | idle timeout between requests (on HTTP/2 and HTTP/3, of the whole connection, at least 1 s; on HTTP/2 counted from the end of the last request, whatever else the client sends; an HTTP/2 connection with a handler still at work, or a request waiting for its slot in `queue` overload mode, gets a PING instead, while on HTTP/3 the client waiting on a response keeps the connection open, as RFC 9114 §5.1 expects of it) |
| `max_keep_alive_requests` | `infinity` | yes | requests an HTTP/1.1 connection serves before it closes |
| `min_bytes_per_second` | 100 | yes (0 disables) | slow-loris guard on HTTP/1.1 request heads and bodies; silence counts; a body is measured from its first byte on, over the time spent waiting for its bytes, together with its head; for that first byte a client has 10 s, or `request_timeout` when that is sooner |
| `rate_limit` | off | opt-in | per-peer request-rate cap (`429` + `Retry-After`) |

`max_clients`'s effective cap is `min(max_clients, the OS file-descriptor
limit)`. With the 16384 default above a stock `ulimit -n` of 1024, the
acceptors hit `emfile` at the descriptor ceiling — each emits
`listener_accept_error` and keeps accepting after a short
back-off rather than going silent — so raise `ulimit -n` (and the systemd
`LimitNOFILE`) for high concurrency.

A connection also needs Erlang processes: one over plain TCP, some more over TLS
and HTTP/3, and on HTTP/2 and HTTP/3 one for each request. When the node has none
to spare (`erlang:system_info(process_limit)`, 1,048,576 by default), the listener
stays, and new connections wait:

- Over TCP and TLS a new client is connected but gets no answer until there is room
  again, then it is served. The few that were being accepted as the node ran full
  are closed, each reported as `listener_accept_error`.
- Over HTTP/3 the client's first packet is dropped, and the client sends it again.

An open HTTP/1.1 connection goes on, as it serves its requests itself. An HTTP/2 or
HTTP/3 connection stays open too, but ends when a request comes that it has no
process for, and its other requests end with it.

The listener logs a warning about it, at most once a minute. A load balancer whose
health check opens a new connection and has a time limit takes such a node out by
itself; a check over a connection it keeps open may still be answered.

`max_clients` and `max_concurrent_requests`, set together below the limit, keep the
node away from it, and `+P` raises it. On OTP 27, connections over TLS that could
not be started completely can stay behind when the node runs at its limit. OTP 28
and later clean them up.

A connection counts toward `max_clients` from its accept until its socket
is closed. A close first waits for the client to take what is still
queued for it, for as long as it keeps reading and for `send_timeout` once
it stops, so a client cannot leave a large response unread and open
another connection in its place; a drain waits for such a client too, up
to its deadline. On TLS a close then waits up to 5 s for the client to
close its side, and as long again when the close alert finds no room, and
so does a failed handshake, unless the client sent more than 16 KB by then;
a connection closed by a drain does not wait for that. Two things are not
counted: what the kernel's own send buffer still holds once the socket is
closed, and, on TLS, a socket whose close alert is still queued after
those waits. Both go when the client reads them, or when `send_timeout`
ends in the kernel (on Linux; elsewhere when the operating system gives
up on the client).

`max_keep_alive_requests` is off by default. Closing a connection after a
fixed number of requests frees the memory it gathered in servers that keep
it until the connection ends; a roadrunner connection is a process whose
garbage collector does that while it lives. A fixed count also makes every
client open a new connection (and redo its TLS handshake) each time it
reaches the count, and connections a load generator or a proxy opens
together reach it together, so they all reconnect at once. Set it when you
want clients to move between servers, for example behind a load balancer
that only places new connections.

A plain-TCP connection waiting to read holds a read buffer of
`idle_recv_buffer` (4 KB), so idle memory scales as `max_clients` times
that buffer. One that receives a request head larger than that reads
heads with 16 KB from then on, so a client with many cookies does not
split each head across reads. One that receives a large request body
(HTTP/1.1), or any request body (HTTP/2), switches to `recv_buffer` for
the rest of its life, so uploads read as fast as before, and only the
connections that never receive one stay small. An idle TLS connection holds no read
buffer: its cost is the TLS connection process.

`max_clients` bounds connections and the HTTP/2 / HTTP/3
`max_concurrent_streams` bounds streams per connection, but nothing in
them bounds the handler processes running at once. At the defaults their
product (`16384 × 100` ≈ 1.6M) already exceeds the
BEAM process limit (`+P`, default 1,048,576), so under heavy multiplexing it
can exhaust the VM-global process table, failing spawns everywhere, not
just this listener, on top of unbounded handler memory. And the product
is not the most that can run: a handler can outlive its connection, so a
client that opens streams, closes the connection and opens another leaves
more handlers running each time, with one connection counted.
`max_concurrent_requests` is the bound: a listener-wide
ceiling on live handler processes for the multiplexed protocols. Like
the per-connection stream limits, it counts a handler still running
after its client reset the stream. It also counts one still running
after its connection closed (the client went away, or a drain ended
it): the slot is released when the handler ends, not with the
connection, so a client that fills the ceiling, drops the connection
and reconnects cannot run more handlers than it allows. A connection
that dies without closing (killed, or crashed) has the slots it held
reclaimed on the next `slot_reconciliation` tick (at once when it ever
parked a request): the handlers it leaves running stop counting then.
With `graceful_drain => false` there is no registry to reclaim from, so
those slots stay counted until the listener restarts. Over the
ceiling, a new HTTP/2 or HTTP/3 stream is refused with `REFUSED_STREAM` /
`H3_REQUEST_REJECTED` (both retry-safe per RFC 9113 §8.7) before any
handler runs, and the refusal emits `request_throttled` and
increments the `throttled` count from `roadrunner_listener:info/1`. An
HTTP/2 or HTTP/3 request holds its slot from its headers on, while its
body arrives, so it is refused before it sends the body (in `queue` mode
it asks for the slot once the body is in). One client can so fill the
ceiling with requests it never finishes, until their bodies' deadline
(60 s by default, see [HTTP/2 framing limits](#http2-framing-limits)),
and again after it. A `rate_limit` is what stops that: each such request
is charged at its headers, before it takes a slot, and stays charged
however it ends. A request no route answers gets its 404 or 405 at once
and holds no slot for its body. HTTP/1
is unaffected: it serves one request per connection, so `max_clients`
already bounds it.

An HTTP/2 client may open streams before it has read the connection's
SETTINGS, so it cannot know `max_concurrent_streams` yet (RFC 9113
§6.5.2 makes the limit unlimited until then). Such a burst is served, up
to 100 streams when the limit is lower, and the limit applies to new
streams once the client acknowledges the SETTINGS. Streams of the burst
over the limit wait their turn instead of all running: each is decoded
but not dispatched until a running one is done, oldest first, so at most
`max_concurrent_streams` handlers run at once while any wait (a handler
still finishing after its response is sent may briefly go past it, as it
may at any time). A stream is done once its handler has ended and its
response is out, or once it is reset: one whose response waits for the
client's flow-control window keeps its turn, so a client that grants no
window holds at most `max_concurrent_streams` responses in the
connection, not one for each stream of its burst. Before the
acknowledgement a connection holds at most 100 streams, running or
waiting, or `max_concurrent_streams` when that is higher; streams past
that are refused.

`overload_mode` picks what a request over the ceiling gets. `refuse`, the
default, is the refusal above. `{queue, #{max_queued => N, timeout =>
Ms}}` parks it until a slot frees, first in, first out, refusing it only
when the wait runs out or the queue is full. The process that keeps the
queue runs at high priority, so on a busy server it hands each slot on as
it frees. A connection taken down by another process (an exit signal)
just as it parks a request can leave the count of parked requests one over for the
rest of the listener's life: later requests then go through the queue
process even under the ceiling, and the queue holds one fewer each time.
A close, a crash or an exit at any other point does not.
`{shed, #{retry_after => Secs}}` answers it
`503 Service Unavailable` with `Retry-After` (default 1 second, RFC 9110
§15.6.4) and no body, before any handler runs: clients wait and come
back instead of retrying at once, which suits clients that talk to the
server directly, while the retry-safe refusal suits a proxy that can try
another backend. In shed mode HTTP/1 requests count against the ceiling
too, so it is one in-flight budget across every protocol; an HTTP/1
request over it gets the 503 with `connection: close` before any of its
body is read. A WebSocket upgrade holds its slot only until the `101`
is out: the session after it is a connection, which `max_clients`
bounds. A shed request emits `request_throttled` and increments
`throttled`, like a refused one. Connections over `max_clients` are
still closed without a response: answering them would cost a process,
and on TLS a handshake, for clients the server is turning away. Setting
`max_concurrent_requests` below what `max_clients` allows makes the
ceiling the soft limit that sheds and `max_clients` the hard one.

When choosing between the two knobs, prefer sizing the advertised
limits: pick `max_clients` and `max_concurrent_streams` (or
`max_streams_bidi` for HTTP/3) so their product fits the process budget.
The stream limit reaches clients in `SETTINGS` (or the QUIC transport
parameters), so they window themselves and no request is refused. A
refusal cap sheds load instead: retry-safe per the RFC, but a client
that does not retry `REFUSED_STREAM` sees every refusal as a failed
request.
Reserve `max_concurrent_requests` as the hard backstop against peers
that ignore the advertised limits, not as the primary bound.

One kind of listener should have it from the start, with a queue: one for
HTTP/2 or HTTP/3 whose handlers have a lot to compute, such as one that
builds a JSON page for each request. A client can send a hundred such
requests at once on one connection. The scheduler gives every ready process
a turn, so all of them begin before the first is done, and each holds its
heap meanwhile. With the queue a few run at a time, and the others wait with
little more than their headers and body:

```erlang
#{
    max_concurrent_requests => 32 * erlang:system_info(schedulers_online),
    overload_mode => {queue, #{max_queued => 100_000}}
}
```

16,000 requests for a JSON page of 8 KB, sent at once over 250 HTTP/2
connections to a server with two schedulers, took about 190 MB instead of
1,440 MB that way, and about half more were answered each second. Set
`max_queued` as well: unset, no more requests wait than run, and the rest
are refused.

Leave it out where handlers spend their time waiting, for a database for
instance. A request holds its place while it waits, so 32 slow queries for
each scheduler would hold up everything else. A ceiling on [the heavy
route](#a-ceiling-per-route) alone saves most of the memory too, but no
time, as over HTTP/2 and HTTP/3 the requests to a route wait as processes.

Where `max_clients` and `max_concurrent_requests` bound the listener's
total load, `rate_limit` (off by default, the only opt-in guard here) caps
a single **source**, so one peer cannot monopolize the server. It is a
token bucket keyed on the client IP: `#{rate := N, period => Secs, burst
=> B}` allows `N` requests per `period` seconds (default 1) with a burst
of `B` (default `N`). A peer over its rate gets `429 Too Many Requests` +
`Retry-After` before any handler runs, from the request's
headers alone, before any of its body is read (a real 429 on HTTP/2 and HTTP/3,
not the retry-safe `REFUSED_STREAM` / `H3_REQUEST_REJECTED`, so clients
back off instead of retrying at once), emitting the `request_throttled` event with
reason `rate_limit` and incrementing the
`rate_limited` count from `roadrunner_listener:info/1`. An IPv6 client is
keyed by its /64, the network a host is given: the host can use any
address in it, so a bucket per address would let it lift its own limit
(an IPv4 client carried in IPv6, IPv4-mapped or under the NAT64 prefix
`64:ff9b::/96`, keeps its IPv4 key). A bucket is dropped once it is full
again (checked every `sweep_interval`), which a peer cannot tell from no
bucket, so waiting never resets a limit. It keys on the client IP, so
behind a balancer set `proxy_protocol` (an L4 balancer)
or `real_ip` (HTTP proxies passing `X-Forwarded-For` or `Forwarded`);
otherwise every client behind the proxy shares one bucket.

A route can have its own rate with the `rate_limit` key of its map form,
in the same shape (`rate`, `period`, `burst`). It is a second bucket per
client, kept on top of the listener's: a request to the route spends from
both, and either one can refuse it with the same 429, telemetry event and
`rate_limited` count. It needs no listener `rate_limit` to work. The check
is the first of the route's own middlewares, after the listener's, so a
route without a limit pays nothing for it, and the 429 is a response from
the route like any other: the listener's middlewares see it, it is
reported as a request, and the connection stays open. Its buckets are
dropped like the listener's, once full again. `reload_routes/2` keeps the
buckets of a route whose path, methods and limit stay the same, and
starts new ones when they change.

## Accepting connections

A new connection reaches roadrunner in two steps. First the kernel
completes the TCP handshake and puts the connection in a listen
socket's queue, which holds up to `socket_backlog` connections (Linux
caps it at `net.core.somaxconn`; see [Listen sockets](#listen-sockets)
for listeners with several). From that moment the client sees
itself as connected, and it has often sent its first request already.
Then one of roadrunner's acceptors takes the connection from the queue
and starts a process to serve it. Until that second step the server
cannot see the client, time it out or answer it. When the queue is full,
the kernel drops new connection attempts. Clients retry, but not all of
them get in.

`accept_priority` decides how quickly the second step happens when the
server is busy. It applies to the TCP side of a listener (HTTP/1.1 and
HTTP/2, with or without TLS). HTTP/3 runs over UDP and takes its
connections another way, so the option does not affect it. The gain is
largest on plain TCP listeners. On a TLS listener, taking a connection
from the queue also waits on the `ssl` application's own processes,
which run at normal priority, so the acceptor's priority shortens only
part of that wait.

The default is `high`. The Erlang VM always runs a waiting high-priority
process before a waiting normal-priority one, so the acceptors get CPU
time ahead of the connections being served. Accepting a connection is
only a little work, so this takes very little from them. The connection
processes the acceptors start run at normal priority. High priority only
covers taking the connection from the queue. The TLS handshake and the
requests themselves run in the connection process at normal priority,
and they share the server with everyone else.

At `normal`, the acceptors take turns with every busy connection
process. Under load that means a new client can sit in the kernel queue
long after it connected, and it sees a slow first response. At `high`
new clients are taken in promptly (a large burst in steps, see below),
and every client gets its share of the server instead of some waiting
outside it.

High priority has a guard. While the listener is at `max_clients`, it
accepts each new connection and closes it right away without a
response. During that time the acceptors drop to normal priority on
their own, so a flood of connections at the cap cannot take CPU from the
clients already being served. Each acceptor drops on the connection it
turns away and returns to high on the next one it admits. The guard is
always on and has no setting.

A second guard is for bursts of large first requests. Taking a
connection makes the server pay for what its client already sent: on
Linux the connection's kernel receive buffer counts against the server's
memory (its cgroup, such as a container's limit) from the moment it is
taken, and a client that keeps sending fills that buffer, 128 KB at
Linux's default, until the connection reads it. Taken all at once, a
burst of clients that each send a large request right away, such as a
flood of oversized request heads, would hold a full buffer each before
any of them was read. So on plain TCP the listener counts what new
connections hold beyond the 8 KB an ordinary first request stays under.
An acceptor at high priority checks one new connection in eight, and
every one after a connection that held more, and over HTTP/1.1 a
connection it finds holding more reads its first request head as soon as
it starts. A connection taken before its client's bytes came in counts
them itself, when its first HTTP/1.1 request head outgrows its first
read or the close after that request lingers, as a refusal's does (with
an `idle_recv_buffer` under 16 KB and below `recv_buffer`; request bodies,
later requests and HTTP/2 count only when an acceptor checks the
socket). Every 2 MB counted, the acceptors step back for one turn,
behind the connections they started, before they take more. A burst like
that comes in step with the server reading it, while the rest of it
waits in the kernel queue, where it does not count against the server.
The turn is one yield, not a wait: connections that need longer, or that
another scheduler runs, are not waited for. Ordinary first requests
count nothing, and `accept_turns` in `roadrunner_listener:info/1` shows
how often the acceptors stepped back for it. This guard needs Linux,
which reports how much a socket holds, and it is always on too.

A third guard is for bursts of connections of any kind, such as every
client coming back at once after a deploy or a network blip, or a flood
of clients that connect and close. An acceptor at high priority runs
ahead of the connections its scheduler serves, so if it took thousands
of new ones in a row, those would wait until the last one was in.
Instead, after every 128 connections an acceptor asks how many more wait
in its queue, and while 64 or more do it steps back for one turn before
it goes on. The connections already being served are answered in the
middle of the burst, and the new ones get started as it goes. On a server
with more work than it can do such a turn takes long, so the acceptor
then takes new connections for half as long before the next one, and new
clients still get in. The rest of the burst waits in the queue meanwhile,
so the queue has to be deep enough to hold it (`socket_backlog`):
`waiting_clients` in `roadrunner_listener:info/1` shows how many wait, and
`max_waiting_clients` how many fit. A deeper queue can also hold more
kernel memory, see [Bounding total memory](#bounding-total-memory).

This guard needs Linux, which reports the queue's length, and plain TCP.
It helps on Erlang's default `inet` socket backend; on the `socket` one
(`-kernel inet_backend socket`) it makes no difference. Each acceptor
counts its own 128 connections, so keep `num_acceptors` near its default
(one per scheduler, at most 10): with many more, a burst is again taken
nearly whole. The guard is always on at `high` and is not counted in
`accept_turns`.

The trade-off: taking every client in at once has a cost. More
connections are in service at the same time, so more of them hold memory
at the same time. Plan for `max_clients` connections being served at
once; see the memory notes under
[Connection and slow-client guards](#connection-and-slow-client-guards).
On a saturated server the median latency rises, because the load is
shared across every client instead of some clients waiting in the
kernel queue. Workloads made mostly of very short-lived connections can
also see lower throughput at saturation. Connection churn below
`max_clients` is admitted promptly too: a flood of clients that connect
and close under the cap shares CPU with the existing connections, so
their latency can rise. The acceptors step back during such a flood too,
so it cannot keep a scheduler to itself, but each connection it makes
still costs its share. Below saturation both settings behave the same.

Choose `accept_priority => normal` when three things are true: most
connections are short-lived (clients make a few requests and reconnect),
the server often runs saturated, and peak throughput matters more to you
than the time to a first response. Keep the default for long-lived
connections (keep-alive clients, pipelining, WebSockets, server-sent
events), which covers most Arizona and Phoenix LiveView apps, and
wherever a fast first response matters.

The setting is per listener, because a connection is accepted before
any request on it is read, so it cannot depend on the route. An app
with mixed traffic, such as a short-lived API whose clients reconnect
often next to long-lived browser and WebSocket traffic, can serve them
on separate listeners (ports), each with its own `accept_priority`.

```erlang
%% Default: accept promptly, drop to normal priority at max_clients.
roadrunner:start_listener(api, #{port => 8080, routes => my_handler}).

%% Acceptors stay at normal priority.
roadrunner:start_listener(api, #{
    port => 8080,
    routes => my_handler,
    accept_priority => normal
}).
```

On HTTP/1.1, two settings decide how many clients get in: `max_clients`
caps the connections being served, and `socket_backlog` caps the
connections waiting in each listen socket's kernel queue. `max_concurrent_requests` does
not limit HTTP/1.1 connections. In its default `refuse` mode and in
`queue` mode it only counts HTTP/2 and HTTP/3 requests. In `shed` mode
it counts HTTP/1.1 requests too, but it answers the ones over the
ceiling with a `503`. It does not keep their connections out. See
[Connection and slow-client guards](#connection-and-slow-client-guards)
for these options.

### Listen sockets

One listen socket hands out its connections one at a time: the
acceptors on it take turns to take the next one. On a server with many
cores and many new connections a second, that is the limit on how fast
the listener takes clients in. Once new connections arrive faster than
that, the queue fills, and every new client waits in it with its first
request sent, for as long as it takes the acceptors to reach it: the
number of clients ahead of it divided by the rate they are taken at. A
fleet of clients that open thousands of connections and reconnect
after a few requests sees it as a slow first request on every
connection, while the rest are fast.

`num_listen_sockets` binds several listen sockets to the port instead.
The kernel spreads new connections over them, and each socket has its
own queue and its own acceptors, so connections are taken in parallel.
That needs a kernel that spreads a port's connections over the sockets
bound to it: Linux (`SO_REUSEPORT`; with the `socket` backend only from
OTP 29), and FreeBSD with the default `inet` backend (`SO_REUSEPORT_LB`).
Elsewhere, and for a Unix domain socket, a listener binds one socket
whatever the setting. On FreeBSD it also needs `reuseport => true` (see
below).

The default, `auto`, binds one socket for every six schedulers online, at
least one and at most one per acceptor (`num_acceptors`, 10 by default):
1 on 4 cores, 2 on 12, 4 on 24, 10 on 64. In a flood of new connections
the acceptors of each socket can keep a scheduler busy, and clients that
are already connected need the others.

- Set a higher number when clients wait to be accepted (`waiting_clients`
  in `roadrunner_listener:info/1`) while the server has CPU to spare. It
  takes in more connections a second, but in a flood the clients already
  connected wait longer
- Set `1` when those clients matter most, or to save CPU on a quiet
  server. With several sockets a nearly idle server uses more CPU for each
  request, because more schedulers wake up and each looks for more work
  before it sleeps. The emulator flags `+sbwt none +sbwtdcpu none +sbwtdio
  none` turn that search off

A TLS listener without `proxy_protocol` binds one socket under `auto`. OTP
keeps what a returning client needs to resume its session per listen
socket, so with several sockets it mostly reaches another one and makes a
full handshake. Set a count on a TLS listener only when that does not
matter. A TLS listener behind the PROXY protocol (`proxy_protocol => true`)
follows the general rule: its sockets are plain TCP until each connection
starts TLS, so they do not split the sessions.

Every socket gets at least one acceptor, so a `num_listen_sockets`
above `num_acceptors` raises the acceptor count to it. A connection the
kernel puts in one socket's queue waits for that socket's acceptors,
even when another socket's are free. They run at high priority
(`accept_priority`), so each queue is taken from promptly. Where each
socket has only one acceptor, one whose scheduler is stuck (in a long
NIF, say) can delay the new connections that land on its socket.

`socket_backlog` applies to each socket, so the kernel holds up to
`num_listen_sockets` times `socket_backlog` connections waiting. Under
`auto` its default follows the acceptors instead, 1024 places for each: in
all 10,240 with the default 10 acceptors, whether they share one socket or
ten (Linux allows each at most `net.core.somaxconn`, 4096 by default). A
TLS listener without `proxy_protocol`, and one with a count of its own,
has 1024 for each socket. A waiting client can make the kernel hold
about 128 KB, so 4096 places are about 500 MB of the machine's memory at
worst. Lower `socket_backlog`, or set `kernel_recv_buffer`, where memory is
tight and matters more than how well each queue absorbs a burst. When the listener stops, connections still waiting in
those queues are dropped, as with one socket.

On a TLS listener with 1024 places, set `socket_backlog => 4096` if
thousands of new clients may connect at once to a server with few cores. Of
those that find the queue full, some fail for good: the kernel resets them, or
their handshake does not finish within `tls_handshake_timeout`. With 5,000
clients at once and a server on one slow core, 167 to 713 of them failed with
1024 places, and none with 4096. On 12 cores, none of 10,000 failed with either.
On Linux, `ss -ltnm` shows how often each listen socket dropped a connection
attempt: the number after `d` in its `skmem`. A client that retries counts each
time.

Sockets that share a port do without the kernel's guard: a second
server of the same OS user would join them instead of failing with
`eaddrinuse`. So the listener makes sure at start that it is alone on the
port, also when two instances start at the same moment. It reads which
sockets there are from `/proc/self/net`, so on a system without it
(FreeBSD, some sandboxes) it binds one socket, and a count you set fails
the start. `reuseport => true` skips the check, for servers that are
meant to share the port: start a new instance next to the old one, then
drain the old one. An HTTP/3 listener keeps its port until its last
connection has ended, so there a new instance starts only once the old
one has stopped.

A program that sets `SO_REUSEPORT` and binds the port later still joins
and takes a share of the connections: HAProxy, Envoy, or nginx with
`reuseport`, for example. On a shared host or with host networking, use
`num_listen_sockets => 1` or run each program as its own user. A
container with its own network namespace (Docker bridge networking, a
Kubernetes pod) is not affected.

```erlang
%% One listen socket, as on systems that cannot share a port.
roadrunner:start_listener(api, #{
    port => 8080,
    routes => my_handler,
    num_listen_sockets => 1
}).
```

## Bounding total memory

Every limit above bounds one connection. What a server needs in the worst
case is that bound times the connections it holds at once, `max_clients`.
The connections still waiting in the kernel's listen queues are not among
them: up to `num_listen_sockets` times `socket_backlog`, each with up to
about 128 KB of kernel memory on Linux if its client sends that much
before it is accepted. That is the machine's memory: a container's limit
only counts it once the connection is accepted. A smaller
`kernel_recv_buffer` lowers it.
On a small box, or one that holds many connections, work out the total
before an attack does it for you.

What one connection can hold, layer by layer, at the defaults:

| Layer | Per connection | Set by |
|---|---|---|
| Kernel receive buffer | what the operating system gives a socket; Linux grows it on its own up to `net.ipv4.tcp_rmem`'s maximum (several MB) for a client that sends faster than the server reads | `kernel_recv_buffer` |
| Kernel send buffer | the response bytes the client has not yet acknowledged, up to `net.ipv4.tcp_wmem`'s maximum | the operating system |
| Read buffer (inet `buffer`) | `idle_recv_buffer` (4 KB) while waiting; 16 KB after a large request head; `recv_buffer` (64 KB) once a large body comes in, and from the start on TLS | `idle_recv_buffer`, `recv_buffer` |
| TLS read-ahead | 2.4 to 4.8 MB measured, held by the TLS connection process for a client that keeps sending while the connection process is busy, in a handler or in a write the client does not read | `ssl`'s `internal_active_n`, for the whole node; see below |
| UDP datagrams waiting (HTTP/3) | up to 2 MB. Those of a listener with more than 32 KB waiting have up to 128 MB together, or 2 MB for each QUIC listener process if that is more | fixed; see [HTTP/3 framing limits](#http3-framing-limits) |
| Request head | the header caps: up to `max_header_block` (10 KB) plus the request line | `{http1, #{...}}`, `{http2, #{...}}`, `{http3, #{...}}` |
| Request body | up to `max_content_length` (10 MB) when the listener reads it whole (`body_buffering => auto`), on HTTP/2 and HTTP/3 for each stream open at once | `max_content_length`, per-route `max_content_length`; `max_concurrent_streams` on HTTP/2, `max_streams_bidi` on HTTP/3 |
| WebSocket message | an unfinished fragmented message, up to `ws.max_message_size` (1 MB), and a frame still arriving, up to `ws.max_frame_size` (1 MB); `max_concurrent_requests` does not bound them, since an upgrade holds its slot only until the `101` | `ws.max_message_size`, `ws.max_frame_size`, a session's own options; `ws.max_unfinished_bytes` caps the unfinished messages of all connections together |
| Lingering close | the kernel receive buffer, which a client that keeps sending keeps full, plus the read buffer and what the client pushed since the last collection, and for a WebSocket session its process heap, for up to `linger_timeout` (1 s) | `max_lingering`, `linger_timeout` |
| Handler | whatever the handler builds from the request: a decoded JSON document, a parsed form, a response | your code, bounded by the caps on its input |

On TLS a process of the `ssl` application reads the socket, and it keeps
reading while the connection process does not ask for more, up to
`internal_active_n` socket reads (100 by default). So a client that
uploads to a handler that is not reading, or that never reads its
responses, makes the server hold a few megabytes for it, which on plain
TCP would stay in the kernel receive buffer. The `internal_active_n`
parameter of `ssl` lowers that: the same clients held 0.3 to 0.7 MB at
`10`, and 0.1 to 0.4 MB at `1`. It also makes the TLS process ask its
socket for data more often, so measure large uploads before lowering it on
a busy server. It applies to every TLS connection of the node, client ones
included, and is set in `sys.config`, or with `application:set_env/3`
before the connections it is meant for:

```erlang
[{ssl, [{internal_active_n, 10}]}].
```

`max_content_length` does not bound these bytes, as no one has read them
as a request yet; `max_clients` does.

The body is the largest term by far: `max_clients × max_content_length`,
16384 bodies of 10 MB at the defaults, and on HTTP/2 and HTTP/3 as many
again for each stream a connection may have open. Nothing makes every connection
send a full body at once except a client that wants to, so bound it in
one of two ways: lower `max_content_length` (globally, and raise it only on the
routes that take uploads), or cap how many requests run at once. On HTTP/3 a
client that sends little of a body among bytes that carry none (frames of an
unknown type) can make it take up to 8 times its size in memory.

Beside what connections hold, a `roadrunner_static` route with
`cache_ttl_ms` holds its small files in memory, once for the node: up to
`cache_max_bytes` (32 MB) of them, `0` for none. Responses still on their
way to slow clients can keep files beyond that which were replaced in the
meantime.

Three settings bound the total without lowering what a single client may
send:

- `max_concurrent_requests` with `overload_mode => {shed, #{}}` caps
  the requests in flight across every protocol. A request over the
  ceiling gets a `503` with `Retry-After` before any of its body is
  read, so only that many bodies and handlers hold memory at once,
  whatever `max_clients` is. On HTTP/2 and HTTP/3 `refuse`, the default
  mode, bounds the bodies as well. `queue` mode is the exception: with
  `auto` buffering a request there takes its slot once its body is in, so
  what bounds the bodies still arriving is the connection's stream limit.
- `max_lingering` caps the connections lingering after a refusal, a
  close over requests the client may have pipelined, an HTTP/2 GOAWAY or
  the end of a WebSocket session. A flood of oversized heads or bodies
  is answered `431` or `413`, and without a cap every one of those
  connections would linger, holding its buffers and reading what the
  client keeps pushing. The default, 256, bounds that to 256
  connections' buffers, some tens of megabytes at Linux's default buffer
  size, plus the process heap of each WebSocket session among them;
  lower it on a small box, and raise it, or spread the closes, when many
  WebSocket sessions end together; `lingers_skipped` rising during a
  deploy is the sign.
- `ws.max_unfinished_bytes` caps what WebSocket sessions hold in
  unfinished messages across every connection (64 MB by default), so
  a fragment flood pins that much at most rather than connections ×
  `ws.max_message_size`. Lower it on a small box; clients that send each
  message in a single frame never meet it.

The kernel receive buffer is the memory a connection holds outside the
Erlang VM: it does not show in `erlang:memory/0`, but it counts against
a container's memory limit. By default the operating system sizes it and
grows it for a client that sends faster than the server reads, which is
what gives large uploads their speed. `kernel_recv_buffer` fixes it per
connection instead. That caps the kernel memory each connection can
hold, but it also caps how fast one connection can receive: at most the
buffer per round trip, so 64 KB on a 50 ms link is about 1.3 MB/s, and
large uploads are measurably slower even on a local link. Leave it unset
unless the workload is many connections sending small requests, where
that kernel memory matters more than upload speed.

For a small box (say 1-2 GB) facing the internet:

```erlang
roadrunner:start_listener(api, #{
    port => 8080,
    routes => [
        #{path => ~"/api/import", handler => import_handler, max_concurrent_requests => 16},
        {~"/api/*rest", api_handler}
    ],
    max_clients => 8192,
    max_content_length => 1_048_576,
    max_concurrent_requests => 256,
    overload_mode => {shed, #{}},
    max_lingering => 128,
    ws => #{max_unfinished_bytes => 67_108_864}
}).
```

Then the request side is bounded by about 256 bodies of 1 MB plus the
handlers working on them, with at most 16 of them on the import route
whose handler decodes what it receives, the lingering side by 128
connections, unfinished WebSocket messages by 64 MB in all, and the idle
side by `max_clients` times the small read buffer, the kernel buffer and
the connection process. A WebSocket frame still arriving is not part of
that budget: `max_clients` × `ws.max_frame_size` bounds those, 8 GB at
the 1 MB default here, so lower `ws.max_frame_size` too on such a box if
its clients send no large frames. Only if the connections are many and
their requests small, add `kernel_recv_buffer` to cap the kernel side
too.

Watch `roadrunner_listener:info/1` to see which bound is working:
`rejected` counts connections turned away at `max_clients`,
`waiting_clients` those the kernel holds until they are accepted,
`dropped_clients` attempts to connect that found its queue full,
`throttled` requests shed at `max_concurrent_requests`,
`lingers_skipped` closes that skipped their linger at `max_lingering`,
and `ws`'s `unfinished_rejected` WebSocket sessions closed at
`ws.max_unfinished_bytes`.

### A ceiling per route

The body is what a request sends; what it costs is what the handler
builds from it. A JSON document decoded into terms, a parsed form or a
decompressed body can take several times its size on the wire, so a
route that does that work can use far more memory per request than the
rest of the server. A listener-wide `max_concurrent_requests` low enough
to bound that route also holds back every cheap route behind it.

Give the expensive route a ceiling of its own instead, in its map form:

```erlang
routes => [
    #{
        path => ~"/api/import",
        handler => import_handler,
        max_content_length => 1_048_576,
        max_concurrent_requests => 16
    },
    {~"/health", health_handler},
    {~"/items/:id", item_handler}
]
```

At most 16 requests to `/api/import` run at once; the others are not counted
against it. Size it from the memory you can give the route:

    max_concurrent_requests × (max_content_length + what the handler builds)
        ≤ memory for that route

For a JSON route that decodes a 1 MB body into about 6 MB of terms, 16
requests take about 112 MB at most.

The route's ceiling is checked once the request is routed, before its
middlewares and handler run. When that is depends on how the body is read:

- On HTTP/1.1 it is before any of the body is read or a `100 Continue` is
  sent, so a request turned away costs no more than its headers, and one
  waiting in a queue holds no body.
- On HTTP/2 and HTTP/3 with `body_buffering => manual` it is before the
  handler reads any of the body, but the connection still takes in what
  the client sends up to the stream's flow-control window while the
  request waits: at most 64 KB on HTTP/2 and, by default, 256 KB on
  HTTP/3. A request that sends `Expect: 100-continue` holds none, as its
  `100` comes only once the handler asks for the body.
- On HTTP/2 and HTTP/3 with `body_buffering => auto` (the default), the
  connection reads the whole body first, up to the route's
  `max_content_length`, and only then is the request checked. Those
  bodies are bounded by the cap but not by the ceiling, so on an
  expensive route keep `max_content_length` low, or use `manual`.

`overload_mode` decides what happens to one over it:

- `{shed, #{retry_after => Secs}}`, the default, answers `503` with
  `Retry-After` (1 second unless set) on every protocol. On HTTP/1.1 a
  request without a body gets the `503` as an ordinary response and the
  connection stays open for its next request; one with a body to come is
  answered and closed, the close lingering over the body.
- `{queue, #{max_queued => N, timeout => Ms}}` waits for a slot, first
  in, first out. A request still waiting after `Ms` (the listener's
  `request_timeout` unless set), or one arriving while `N` already wait
  (the route's ceiling unless set), gets the same `503`.

A request to a route with a ceiling takes the route's slot first and the
listener's `max_concurrent_requests` slot second, and both must be free;
on HTTP/1.1 a request no route answers (`404`, `405`) takes neither. On HTTP/2 and
HTTP/3 the connection takes the listener's slot before the request is
routed, so a request waiting in a route's queue already holds one. The
queued routes could then fill the listener's ceiling and leave no slot
for a cheap route: a listener with a finite `max_concurrent_requests`
refuses, at start and on `reload_routes/2`, any table in which the
queued routes' `max_concurrent_requests` plus `max_queued`, added up,
reach it (`{route_queues_reach_max_concurrent_requests, Sum, Max}`).
Shed routes wait for nothing and are not counted.

A slot is held until the request ends: a buffered response once it is
sent, a loop or stream response once it ends, a WebSocket upgrade once
the `101` is out. A request whose process dies in any way (killed, over
its `max_heap_size`, its connection gone or lingering after a GOAWAY)
frees its slot as soon as it goes. Two rare cases on HTTP/2 hold the
slot until the lingering connection closes instead: a request to a
route a reload just dropped, and one that starts after the route's
slot process restarted during the linger. On HTTP/1.1 the handler runs in the connection's process, so what
it built stays on that process's heap until the next collection; for a
route with a ceiling the connection collects it once the response is out,
before it hands the slot back and waits for the next request, so an idle
keep-alive connection does not hold on to megabytes.

A ceiling is meant for expensive routes, where a request takes
milliseconds and megabytes. Each route with a ceiling has a small process
of its own that hands out its slots, linked to the listener, but most
requests never reach it. A connection's first request to the route asks
that process, which then knows the connection. On HTTP/1.1 it gives the
connection a slot of its own, which the connection's later requests take
and hand back themselves; on HTTP/2 and HTTP/3 the connection's later
requests take a slot on their own while the route runs under half its
ceiling. Requests go through the process while others wait for a slot,
so they queue behind them, and HTTP/2 and HTTP/3 requests do from half
the ceiling on, which costs a few microseconds of server CPU per request.
That is nothing next to a request that decodes a large body, but it would
show on a hot, cheap route: leave those without a ceiling and bound them
with the listener's `max_concurrent_requests` if needed.

The process runs at high priority, so on a busy server it keeps up with
the requests it counts, and its queue stays first in, first out and no
longer than `max_queued` (a reload that lowers `max_queued` leaves the
requests already waiting in place). At normal priority it would wait its
turn behind the very connections it counts. Requests asking it for a slot
would then pile up unread, past `max_queued`, while connections it had
already served took the slots as they freed, and some requests would wait
for seconds.

That process keeps a small record of each connection that took a slot
through it, for as long as the connection lives, and gives the memory back
once it has been idle for a second. On HTTP/2 and HTTP/3, a stream killed at
one exact point of taking its slot, as its connection dies too, can leave a
few bytes behind, never a slot: the process removes them a second later, or,
for a stream stalled longer than that, when the process restarts or the
route is dropped. The count itself is kept by the listener, so if that
process crashes the listener starts a new one on the same count: the
requests still running keep their slots, connections go on taking their
own slots meanwhile, and only the requests waiting are answered `503`.
`reload_routes/2` keeps the count of a route whose path and methods are
the same in the new table, and a new ceiling applies at once. A route the
new table drops keeps counting the requests it still runs until they end.
A route whose path or methods change is a new route with a count of its
own, so until its old requests end the two can run up to twice the
ceiling between them.

`roadrunner_listener:info/1` reports each route with a ceiling under
`routes`: its `in_flight` and `queued` requests and the `throttled` ones
it turned away. Each refusal also emits `request_throttled` with the
reason `route_max_concurrent_requests`.

## Configuring

Pass any configurable limit in the listener options map:

```erlang
roadrunner:start_listener(my_api, #{
    port => 8080,
    routes => my_handler,
    socket_backlog => 4096,
    max_content_length => 5_242_880,
    protocols => [
        {http1, #{max_header_count => 200}},
        {http2, #{max_concurrent_streams => 250, max_header_block => 32_768}},
        {http3, #{max_header_block => 32_768, max_streams_bidi => 250}}
    ],
    ws => #{max_frame_size => 1_048_576, max_message_size => 8_388_608}
}).
```

See `t:roadrunner_listener:opts/0` for the full list and the canonical
defaults.

## Connection-process memory: the GC policy

Every handler-running process is spawned with `[{fullsweep_after, 0}]`,
which makes each garbage collection a full sweep and keeps the
per-connection heap flat. It is the `handler_spawn` listener option, so a
deployment can swap in the emulator's generational default instead.
Which way that trade goes depends on whether your connections are busy
or idle, so both halves are worth knowing before you set it.

While connections are busy, the generational policy is faster on a
handler that allocates heavily. On a route that builds about 27 KB of
transient iolist per request (3 interleaved runs per side):

| policy | req/s | rss |
| --- | --- | --- |
| `fullsweep_after, 0` | 98.5k | 146 MB |
| generational | 114.8k | 185 MB |

On a route serving a precomputed body, the two policies measured the
same throughput within noise, and the default still held less resident
memory (143 MB against 162 MB). In an earlier run, on a JSON route that
builds a large transient iolist per request, values of 5, 10 and 20
measured within noise of the generational policy on both axes, because
the refc-binary garbage driving the heap piles up between full sweeps
whatever the interval between them is. Sweep every time or effectively
never.

Once connections go idle still holding the heap their last request grew,
the generational policy is much more expensive. With 2000 keep-alive
connections open, each having served a burst, and only 50 of them still
working:

| policy | process memory | live blocks | rss |
| --- | --- | --- | --- |
| `fullsweep_after, 0` | 32 MB | 211-247 MB | 406 MB |
| generational | 464 MB | not measured | 1136 MB |
| generational + `hibernate_after` | 36 MB | 134-143 MB | 645 MB |

The generational row comes from an earlier batch of runs, in which the
default measured the same 32 MB of process memory and 449-469 MB of rss.
That idle case is what the default is for: 14.5x the process memory.

Adding `hibernate_after` to the default policy is not a further win.
In a separate batch of three interleaved rounds, a 1000 ms
`hibernate_after` cut the emulator's total memory from 252-253 MB to
193-194 MB and the binary allocator's blocks from 166-184 MB to
73-99 MB, but the resident set came out 12-22 MB higher and the 50 busy
connections served 2-7.5% fewer requests.

The last row is the configuration worth reaching for if you want the
throughput anyway. It was measured with these settings:

```erlang
roadrunner:start_listener(my_api, #{
    port => 8080,
    routes => my_handler,
    handler_spawn => #{opts => [{fullsweep_after, 65535}]},
    hibernate_after => 1000
}).
```

Hibernation sweeps and shrinks an idle connection's heap, so its process
memory lands close to the default's, and its live blocks (the memory the
emulator is actually using) come out below the default's.

Two things to weigh before setting it. First, the resident set stays
well above the default even though less memory is in use, because the
heap allocator holds on to carriers its blocks no longer fill: in these
runs `eheap_alloc` held 125-145 MB of carriers for 16-20 MB of blocks.
Switching off the segment cache with `+MMmcs 0` in `vm.args` recovers
roughly half of the gap (645 MB to 535 MB, two rounds each), with
throughput within 3%. Carrier abandonment (`+M<S>acul`) did not help
in either direction. It is already enabled: on OTP 29 the per-scheduler
allocator instances default to 45 for `eheap_alloc` and 60 for
`binary_alloc`. Turning it off (`+MHacul 0 +MBacul 0`) raised the
resident set in all three rounds of an earlier batch (medians 829-938 MB
against 610-712 MB). Raising `eheap_alloc` to 60 on top of `+MMmcs 0`
did not lower it: over two rounds its median went up in one and down in
the other, and its peak rose in both.

Second, waking a hibernated connection is charged to the request that
wakes it. With connections idling 1500 ms between requests, just past a
1000 ms `hibernate_after`, mean request latency went from 2.1-2.4 ms to
about 3.0 ms. In that run every active connection started its idle gap
at the same moment, so they woke at about the same time; staggered
wakes were not measured.

### The heap floor: a larger heap for requests that need one

Under the default policy, every full sweep leaves the heap just big
enough for what is live, so a handler that builds a large response grows
it again from that small size and collects several times on the way.
Even on a small JSON route, garbage collection was about 18% of the
server's CPU.

An HTTP/1.1 connection therefore keeps a heap floor: after each request
it raises its `min_heap_size` to the heap that request needed, up to
`handler_spawn`'s `heap_floor` `max` (46422 words, about 360 KB, by default),
and the next request starts at that size. Every 16 requests the floor
drops back and is learned again, and before the connection hibernates or
runs a WebSocket session it drops to the spawn `min_heap_size`. Dropping
it costs a connection whose requests still need the heap nothing, since
the heap only shrinks at a collection
that finds it mostly empty, while a connection that served one large
response and now serves small ones gives the memory back: without that,
it would keep the large heap as long as it stayed busy. In a
two-sided A/B against the arena-style JSON, pipelined and mixed
GET/POST loads (1024 connections, a fresh server per run):

| load | without the floor | with it |
| --- | --- | --- |
| compressed JSON | 16.8k req/s | 20.8k req/s (+23%) |
| pipelined GETs | 1.09M req/s | 1.33M req/s (+22%) |
| mixed GET/POST | 366k req/s | 385k req/s (+5%) |

Busy connections held about 10% more memory on the JSON load and the
same on the others. A connection that waits collects nothing and so
keeps the heap its last request left: 1000 connections idle after a
large JSON response held the same memory with and without the floor
(after small requests they keep the least floor described below). With
a `max_heap_size` set, in `handler_spawn`'s `opts` or as the emulator's
default when the connection started, the floor is off, the least one
included, as for stream workers below. Set `heap_floor => false` to
turn it off.

The floor a request teaches is the smallest heap that fits it, so a
request still fills that heap and collects about once each time. On a
large heap that collection costs mostly the copying of what is live, and
a larger floor saves little; on a small one it costs mostly its fixed
price. So once a connection has served a request its floor stays at
least 2586 words (about 20 KB, or `max` when lower), and the relearning
every 16 requests drops it back to that rather than to the spawn size.
In a two-sided A/B at 256 connections (4 runs per side, fresh server
per run), keep-alive GETs answered by a tiny handler went from 0.5 to
1.0 collections per request (which of the two depends on how the heap
happened to grow) to 0.29, and used about 5-8% less CPU per request on
average; 16-deep
pipelined GETs used about 16% less, and larger JSON responses were
unchanged. Tail latency stayed the same. The price is memory on
connections whose requests need less than that: 1000 such connections
idle after a burst held 21.6 KB of process memory each instead of
8.8 KB (about 130 MB more per 10,000 idle connections), while
connections serving larger responses already keep more than the least
floor and hold the same. `hibernate_after` gives that memory back from
connections that stay idle.

HTTP/2 and HTTP/3 run each request in a stream worker of its own, which
lives for that request alone, so there the connection keeps the floor and
starts each worker at it. A worker's heap at the end of its request says
little of what the request needed, since a full sweep can shrink it back
toward what is live, so a worker instead tells whether it collected at all: one
that did raises the floor by half, and the workers after it raise it again
until they run without collecting. A collection can leave a worker's heap at
the size it had, which most workers then miss, so one in eight checks
exactly. Every 16th stream starts at half the
floor and, if it runs without collecting, lowers the floor to that, so a
connection whose requests got smaller stops sizing workers for the larger
ones. A streamed or file response teaches the floor only what happened
before its body started, since a long stream collects however large the
floor, and every worker drops its `min_heap_size` back to the base once
it has started, so a stream that lives on holds only what it keeps live.
With a `max_heap_size` set, in `handler_spawn`'s `opts` or as the
emulator's default (read as a connection starts, and again at each
spawn while it has none), the floor is off: a
raised `min_heap_size` makes every collection hold larger heaps, so it
could take a worker over the limit when the worker's own data would
not.

Compared with learning from the heap left at the end of a request, over
h2c with 16 connections and a fresh server per run, a JSON response used
about 15% less CPU per request (most of its collections gone), a gRPC
unary call about 5% less, and a bare hello response about 1% more. Tail
latency stayed the same or got better. Peak memory under load rose about
7-13%, as each worker starts with the floor's heap; idle connections hold
no workers, so they cost the same. A load that mixes in large responses
sees about the same CPU, as those responses dominate its cost.

An HTTP/2 connection itself runs in a process of its own, and an HTTP/3
connection in two, one for QUIC and one for HTTP/3. They keep their state from
message to message and leave garbage with each. On the heap the emulator
picks, those of HTTP/3 collected about once a message, and that of HTTP/2
every four or five small requests. So while a connection is busy each of them
works on a larger heap: from 21 KB for HTTP/2, 54 KB for QUIC and 13 KB for
HTTP/3 up to the same `max` (363 KB by default), or 230, 950 and 88 KB if that
is less. How large depends on what it does: the room beyond what is alive
grows with the square root of that and of the work of the last second. So a
connection with little to do takes little, and only as many can take a lot as
the server has the CPU to serve. A process with more than half of its most
alive stays on the heap the emulator gives it. A connection is busy from 64
messages within a second on, which is about 25 small requests, and only once
its client has finished the handshake. After the first second with fewer
messages it collects and gives that heap back. With 64 HTTP/3 connections,
each asking for one small response at a time, that took about 15% less CPU
per request, and about 29% less for responses of 256 KB. An HTTP/3 connection
with 30 requests a second held about 80 KB instead of 89, and a quiet one
about 25 KB instead of 78.

A server that sends many larger responses at once over few connections gains
from a larger `max`: with 64 files of about 16 KB on their way on each of 8
connections, 950 KB took about 14% less CPU per file than the default.

A WebSocket session keeps a floor too, learned from its `handle_info/2`
calls, where a server push is usually built: a message from another
process turned into a rendered, encoded frame. The next push starts at
the heap the last one needed. It relearns every 16 messages while
raised and drops back before the session hibernates. A session pushing
a 50-item JSON message from `handle_info/2` collected once per push
instead of five times, and a push took 48 µs instead of 78 to 82 µs,
round trip included. Inbound frames run no floor code, so an echo or
chat session answering small messages costs exactly what it did. An
idle session holds the heap its last event left with or without the
floor. A session that runs in an HTTP/1.1 connection inherits the heap
the requests before it left, so with its floor on it collects once as
it starts when that heap is over its base, and learns its floor from
its own data rather than from those requests.

Only a `handle_info/2` that needed at least the `min` of `ws.heap_floor`
(2586 words, about 20 KB, by default) raises the floor, so small
messages such as timers or presence pings leave it; `#{min => 0}` lets
every message raise it. Its `max` sets the cap for sessions alone (by
default `handler_spawn.heap_floor`'s), `ws => #{heap_floor => false}`
turns it off for sessions, and an upgrade can set the same for its own
session.

To start every connection at a size from its first request, raise
`min_heap_size` itself. On the bench's `httparena_json` route, which
builds a 50-item JSON list per request (8 interleaved runs per side,
before the floor existed):

| `handler_spawn` opts | collections per request | req/s | CPU per request |
| --- | --- | --- | --- |
| default | 3.9 | 32.6k | 179 µs |
| `[{min_heap_size, 16384}]` | 1.5 | 40.9k | 142 µs |

```erlang
roadrunner:start_listener(my_api, #{
    port => 8080,
    routes => my_handler,
    handler_spawn => #{opts => [{min_heap_size, 16384}]}
}).
```

The price is idle memory. The minimum applies to every handler-running
process from its start, the connection process included, so with 2000
idle connections each keep-alive or WebSocket connection held 140 KB of
process memory instead of 9 KB. The gain also depends on what the route
allocates: on a route that compresses a body it has already built,
throughput moved within noise (+2.4%). Size it to what one request
allocates: the value is in words, so 16384 is 128 KB on a 64-bit system.

Reproduce the idle-connection numbers in this section with
`scripts/idle_pool.escript`, which opens a pool of mostly-idle
connections and samples the server's memory. A closed-loop benchmark
cannot show them, since there every connection stays busy.

## CPU in containers: scheduler busy-wait

The listener options above bound memory. The one emulator flag worth
setting for CPU is the scheduler busy-wait threshold. By default a
scheduler that runs out of work spins for a while before sleeping, on
the bet that more work is about to arrive. That bet pays off on a
dedicated machine; in a container with a CPU quota it burns quota doing
nothing, and the spin is charged to your workload.

Add to `vm.args` when running in a container, or anywhere CPU is metered
or shared:

```
+sbwt none
+sbwtdcpu none
+sbwtdio none
```

Measured on a mostly-idle server (1024 connections, a paced 10k req/s,
so schedulers repeatedly run dry — the shape most production services
actually have): **CPU 265% → 110%** for the same request rate, with p99
and p99.9 both *improving* and peak throughput unchanged. Run-to-run
variance also drops sharply, because the spin is what was varying.

How the trade lands depends on how long the idle gaps are, so measure
your own workload. Where gaps are long — a paced service at a low rate,
the case above — a scheduler would sleep through them anyway and these
flags mostly just stop it burning quota. Where gaps are short, a fast
request-response or WebSocket echo with microseconds between messages,
the spin is precisely what keeps a scheduler from sleeping between them,
and switching it off costs real latency: on a 64-connection WebSocket
ping-pong, RTT p50 went from 169-181 us to 247-257 us with the busy-wait
disabled, a 42-46% regression, and throughput fell about 30%. At true
saturation, where a scheduler always has another process ready to run,
the spin never triggers and the flags do nothing either way.

## Many cores: I/O poll threads

The emulator watches sockets from I/O poll threads, and by default it
starts one. On plain TCP, roadrunner reads HTTP/1.1 and WebSocket
connections with `{active, once}`: after each request or message the
connection re-arms its socket, and when the peer's next bytes arrive,
the poll thread sees the socket turn readable and hands the read to a
scheduler, waking it if it sleeps. A server at full load mostly skips
that step, because by the time a connection re-arms, the next bytes are
often already waiting. A server with spare capacity does not: every
request and every message then passes through that one thread. With
many schedulers the thread becomes the limit, and throughput stops
growing while the schedulers still have time to spare.

On a machine with many cores, give the emulator one poll thread, each
with its own pollset, per eight schedulers. In `vm.args`:

```
+IOPt 13
+IOPp 100
```

`+IOPt 13` sets the poll threads to 13% of the schedulers, rounded
down: 8 threads for 64 schedulers, 2 for 16, and the default single
thread below 16. `+IOPp 100` gives each thread a pollset of its own.
The OTP documentation for `+IOt` gives the test for whether a node
needs more: microstate accounting shows the poll thread busy. Run
`msacc:start(1000), msacc:print().` under load and read the `poll` row.

Measured on a 24-thread machine, one message or request in flight per
connection. With the load generator on the same cores, the single poll
thread was the limit: it was busy for 86% of each run while getting
about a third of a core, and the schedulers spent 20-29% of their time
spinning for work. With `+IOPt 13 +IOPp 100` (three poll threads at 24
schedulers), a 512-connection WebSocket echo went from 3.9M to 5.2M
messages in 6 seconds (+33%), and HTTP/1.1 keep-alive from 3.6M to 4.7M
requests (+30%). Four poll threads gave +50% for the echo at both 512
and 4000 connections, with the schedulers' spin down to about 5%. Where
the poll thread was not the limit (the server on cores of its own, or 16
messages in flight per connection), throughput stayed within run-to-run
noise, a few percent either way.

The gain grows with the core count. On a 64-core server, with 64
schedulers and the load generator on cores of its own, the same
one-message-in-flight echo was capped at about 330K messages per second
with the single poll thread, while the schedulers sat partly idle. With
`+IOPt 13 +IOPp 100` (eight poll threads) it reached about 2M per second
at 512, 4096 and 16384 connections, with the schedulers busy.

## Cold start: the first requests after a deploy

Outside a release the emulator runs in interactive mode, where a module
is loaded the first time something calls into it. Only a handful of
roadrunner's modules are resident when a listener starts; the whole
request path is still on disk. ERTS spells out the consequence in
"Non-blocking code loading": "The ability to prepare several modules in
parallel is not currently used as almost all code loading is serialized
by the code_server process." So traffic arriving at a just-started node
queues there, and the cost lands on the first requests the deploy
serves, not on the steady state.

It is worth real time. On a 512-connection TLS workload the p99 of a
connection's first 7 requests was 83.6 ms against a cold node and
8.7 ms once warm, with steady-state latency identical. A 1024-connection
burst measured from connect to first response byte took 45 ms cold and
8 ms warm.

Deploy as an OTP release and the problem does not arise: the generated
boot script `primLoad`s every module of every application at start, in
interactive and embedded mode alike. If you run roadrunner outside a
release (a plain shell, an escript, a container that boots `erl`
directly), expect the first requests after each restart to be slower,
and send some traffic before putting the node into rotation.

## TLS alert logging on internet-facing ports

`ssl` logs every alert it raises or receives as a notice-level report,
"TLS server: In state hello ... generated SERVER ALERT: Fatal - Unexpected
Message" being the common shape. A TLS port reachable from the internet
raises one for every scanner and misdirected client that connects and
sends something other than a ClientHello, so the log fills with them.

Roadrunner reports each failed handshake itself as
`listener_accept_error` with a `{handshake, Reason}` reason
that carries the alert text, so a deployment that consumes that event
already has the information and can silence the duplicate through the
listener's `tls` opts:

```erlang
roadrunner:start_listener(edge, #{
    port => 443,
    tls => [{certfile, Cert}, {keyfile, Key}, {log_level, warning}],
    routes => Routes
}).
```

Roadrunner leaves the level at `ssl`'s default on purpose. The same
setting also hides alerts raised after the handshake (a bad record from a
buggy client, a renegotiation attempt). Those close the connection, and
`listener_conn_close` reports them as `{transport, {tls_alert, _}}`, but
the default event handler drops events, so a deployment without one
would otherwise see nothing about TLS trouble at all. Quiet it when you
consume the events; keep it while the log is what you read.
