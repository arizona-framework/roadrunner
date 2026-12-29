# Roadmap

Open work on Roadrunner: what it is, why it is wanted, and what is hard
about it. Entries drop off as they ship, and nothing here has a date. What
Roadrunner leaves to your application on purpose is in the
[README](https://github.com/arizona-framework/roadrunner/blob/main/README.md#what-it-leaves-to-you).

## WebSocket

### WebSocket over HTTP/2 (large)

RFC 8441 opens a WebSocket on one stream of an HTTP/2 connection, with an
Extended `CONNECT` request. Today a handler that returns
`{websocket, _, _}` over HTTP/2 answers `501`, and browsers open an HTTP/1.1
connection for it, which works on every listener that serves HTTP/1.1 too.

It would save each user that extra connection: a TCP and TLS handshake on
every connect, and a socket on the server. That pays off where browsers
reach Roadrunner directly. Behind a reverse proxy the browser's HTTP/2
connection usually ends at the proxy. A single message is likely slower than
on a connection of its own, as it shares the connection with the page's other
traffic.

The hard part is `roadrunner_ws_session`, which owns a socket today. Over
HTTP/2 it has to read from the connection's process and send within the flow
control windows, while WebSocket over HTTP/1.1 stays as fast as it is. No
conformance suite covers RFC 8441, so it needs tests of its own and a real
browser. WebSocket over HTTP/3 (RFC 9220) would build on the same work.

### WebSocket limits (small to medium each)

- Count a frame that is still arriving toward `ws.max_unfinished_bytes`, so
  the budget covers all that sessions hold of unfinished messages. Today only
  `max_frame_size` bounds it, per connection
- A share of `ws.max_unfinished_bytes` for each client address, so clients
  use the budget fairly

## HTTP/3 and QUIC

### CUBIC congestion control (medium)

HTTP/3 uses NewReno, while most other traffic uses CUBIC (RFC 9438). Beside a
TCP download on the same link, an HTTP/3 connection gets less than its share
today. CUBIC would bring it closer to an even one, and it fills long, fast
links sooner after a loss. How it does on fast local links is still to be
compared.

### Congestion control for lossy networks (large)

NewReno takes every lost packet for congestion. On a path that loses packets
at random, such as a weak mobile network, a download gets a small part of the
link: about 1.3 of 20 Mbit/s at 2% loss and a round trip of 60 ms. CUBIC
hardly helps there. BBR (draft-ietf-ccwg-bbr) models the path instead. It
needs a delivery rate sample with every ACK and paced sending, and its draft
still changes.

## gRPC

### Body buffering per route (large)

`body_buffering` is an option of the listener. gRPC wants `manual`, so
streams really stream, while other routes usually want `auto`, so today gRPC
is best on a listener of its own. The hard part: over HTTP/2 and HTTP/3 the
connection uses the mode to decide when a request's process starts, and that
process is what finds the route.

## Speed

### Cheaper waiting requests in queue mode (medium)

With `overload_mode => {queue, _}`, each request that waits goes through the
listener's queue process. Under sustained overload, keeping the queue first
in, first out this way cost about 7% of the throughput. A connection that
frees a slot could hand it to the oldest waiting request itself. The hard part
is that each slot still has to be released exactly once.
