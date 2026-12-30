-module(roadrunner_handler).
-moduledoc """
Behaviour for handling parsed HTTP requests.

Implementations receive the parsed request map and return a
`{Response, Req2}` pair — the `Response` selects what the conn does
on the wire, and `Req2` is the (possibly mutated) request threaded
back to the conn. Always returning `Req2` lets the conn drain
unread bodies in `body_buffering => manual` mode, lets response
middlewares observe and rewrite, and matches cowboy's idiom of
threading `Req` through the entire request lifecycle.

`Response` is one of:

- `{StatusCode, Headers, Body}` — buffered response, encoded and sent
  in one shot. Over HTTP/1.1 the server states the `content-length`, which
  is that of the body: one in the headers that says something else is
  replaced (HTTP/2 and HTTP/3 frame the body themselves). A response to
  `HEAD` with an empty body and a `304` keep the one in the headers. With a
  `transfer-encoding` in the headers the handler has coded the body itself,
  so there is no `content-length`, and the connection closes after it. Use
  `{stream, ...}` to send chunks.
- `{stream, StatusCode, Headers, StreamFun}` — chunked streaming. The
  connection emits status + headers (with `Transfer-Encoding: chunked`
  auto-prepended) and calls `StreamFun(Send)` where
  `Send(Data, nofin | fin | {fin, Trailers})` writes one chunk; `fin`
  also writes the size-0 terminator and `{fin, Trailers}` writes the
  terminator followed by the given trailer headers (RFC 9112 §7.1.2).
  Trailer names should be advertised in the response's `Trailer`
  header. A `StreamFun` that returns without a `fin` has the stream
  ended for it. A `content-length` in the headers does not go out over
  HTTP/1.1, as the chunks say where the body ends, unless the response has no
  content, as to a `HEAD` request. An HTTP/1.0 client gets no chunks: its
  response ends when the connection closes, and trailers are left out.
- `{sendfile, StatusCode, Headers, {Filename, Offset, Length}}` —
  zero-copy file body. The connection emits status + headers
  (the handler is responsible for `Content-Type`; over HTTP/1.1 the
  server states `Length` as the `content-length`, over HTTP/2 and HTTP/3
  the handler may), then dispatches `file:sendfile/5` for plain TCP
  (kernel-space copy) or a chunked read+send loop for TLS (where
  the kernel sendfile path can't see plaintext). A part of up to 16 KB
  is read and sent with the headers instead, on every protocol. A file
  that cannot be opened, or a part of up to 16 KB that is not all there,
  is answered `500`, and logged as a crash of the handler. Used by
  `roadrunner_static` so large assets don't get copied through the
  Erlang heap.
- `{loop, StatusCode, Headers, State}` — message-driven streaming.
  The connection emits status + headers, then enters a receive loop
  in the conn process. Each Erlang message is dispatched through the
  optional `handle_info/3` callback, which can call `Push(Data)` to
  emit a chunk. Returning `{stop, _}` writes the size-0 terminator
  and closes. Useful for SSE/long-poll endpoints that subscribe to a
  pubsub topic in `handle/1` and forward messages to the wire.
- `{websocket, Module, State}` — upgrade to a `roadrunner_ws_handler`.
- `{websocket, Module, State, Opts}` — the same upgrade, with options
  for this session (`t:roadrunner_ws_handler:upgrade_opts/0`): headers
  added to the `101 Switching Protocols` response (e.g. a `set-cookie`),
  compression, an idle timeout, size caps and process tuning, each
  falling back to the listener's `ws` options.
- `{send, Headers, Fun}` — the handler sends the response itself, as
  it runs. The connection calls `Fun(Req)`, which sends it with
  `roadrunner_send` (interim 1xx responses, then a complete, streamed
  or file response, or a WebSocket upgrade) and returns the request. `Headers` are added to the
  final response; middlewares add theirs there. See `roadrunner_send`.

Over HTTP/1.1 all requests of a connection run in one process, one after
the other, and behind a proxy they can come from different users. What a
handler or a middleware leaves in the process dictionary, the random seed
included, is taken out when its response is finished, and messages it did not
receive are dropped. Process flags (such as `trap_exit` or the priority),
the group leader, a registered name, links, monitors, timers and ETS tables
stay, and a message that comes later still can reach the next handler. So
undo those yourself, or do such work in a process of its own. Do not call
`erase/0`: the connection has entries of its own there. HTTP/2 and HTTP/3
run each request in a new process.

A handler that waits for messages gets a new process there too. Before a
handler that exports `handle_info/3`, so before every `{loop, ...}`, and before a
request that asks for a WebSocket, the connection goes on in a new process,
unless it is its first request. The old one ends, and its process flags,
registered names, links, monitors, timers and ETS tables with it. For a
`{stream, ...}` or `{send, ...}` fun, or a handler, with a `receive` of its own,
set `fresh_process => true` on its route (`t:roadrunner_router:route/0`).

So do not keep a connection to a database or a linked process in the process
dictionary: each request would open a new one, and the old ones stay until the
connection ends. Take it from a pool.

If the handler did not call `roadrunner_req:read_body/1,2`, just thread
the original `Req` back. Idiomatic shape:

```erlang
handle(Req) ->
    {{200, [], ~"hello"}, Req}.

handle(Req) ->
    {ok, Body, Req2} = roadrunner_req:read_body(Req),
    {{200, [], Body}, Req2}.
```

## init_route/1: optional setup when the routes compile

A handler **may** implement `init_route/1`. It runs once per route that
names the handler, when the listener starts and again on every
`roadrunner_listener:reload_routes/2`, never per request. It gets the
route's state and its return becomes the state the handler reads with
`roadrunner_req:state/1`:

```erlang
init_route(Opts) -> State.  %% once per route, when the routes compile
handle(Req) -> Result.      %% per request, roadrunner_req:state(Req) is State
```

Check the route's options and precompute there: a bad option then stops
the listener from starting instead of failing a request, and the work is
paid once. `roadrunner_static` uses it this way. It is the handler's
counterpart of a middleware's `init/1`; the name differs because a module
can also be a `roadrunner_ws_handler`, whose `init/1` runs per WebSocket
session.

## When a handler crashes

The crash is logged with its class, its reason and its stack trace. What
Erlang, Elixir or Gleam put into the reason can be a part of the request, such as
a value that did not match. So its text, its bytes and its numbers of more than
nine digits are logged as `redacted`: `{badmatch, {error, enoent}}` stays as it is, and
`{badmatch, {error, ~"no such user"}}` ends in `{error, redacted}`. Where you
need the text, match on the error and log it yourself. The key that a map
does not have, and the names in a small map that did not match, are shown if
they read like a name, as `~"user_id"` does, and have at most 20 bytes.

An error, throw or exit of your own, as in `error({not_found, Req})`, and
the message of an Elixir exception or a Gleam error are logged as they are.
What you put in them stands in the log, so leave the request out.

A client that leaves is no crash. A handler that writes with `ok = Send(...)`
ends with the error of that write, and so with `{badmatch, {error, closed}}`. That is
logged in one line at level `info`, which Erlang's logger does not show by
default. Any other error is logged as a crash, also when the client is gone by
then, and so is the one of a write after the response's end. The events don't
change: such a request ends with `request_exception`.

The log of a crash takes about 50 KB at most. Where it is cut, it says `'...'`,
or `...` at the end of a text. The listener option `log` sets another size with
`max_crash_size`, and for development its `redact => false` logs all values as
they are.

## When the client cancels a request

Over HTTP/1.1 a client cancels a request by closing its connection. The
handler is not told, but one of its next writes returns `{error,
closed}`; a `{loop, ...}` handler gets `{roadrunner_disconnect, closed}`
(see `c:handle_info/3`).

Over HTTP/2, when the client cancels a request (`RST_STREAM`), the
handler is told, not stopped. Its next write ends its process there,
without a crash report; a body read that waits on the client fails with
`{error, closed}`; a `{loop, ...}` handler gets
`{roadrunner_disconnect, reset}`.

Over HTTP/3, when the client cancels a request (`RESET_STREAM`, or
`STOP_SENDING` when it will not read the answer), the server resets its
side of the stream (with `H3_REQUEST_CANCELLED` after a `RESET_STREAM`,
with the client's own code after a `STOP_SENDING`), unless the answer is
already complete, and tells the handler, without stopping it. Its next
write returns `{error, closed}` and puts nothing on the wire; a body read
that waits on the client fails with `{error, closed}`; a `{loop, ...}`
handler gets `{roadrunner_disconnect, reset}`. A body the client still
sends after its `STOP_SENDING` is discarded.

On all three, work the handler is in the middle of runs on, so a long
computation should check in between, and whatever it answers is dropped.
Over HTTP/2 and HTTP/3, while the connection lasts, the request still
counts toward `max_concurrent_requests` until the handler returns, and,
if its response was not complete, it also counts toward the connection's
stream limit (`max_concurrent_streams` on HTTP/2, `max_streams_bidi` on
HTTP/3), so these limits also bound the handlers a client leaves running
by opening streams and resetting them.

So the fun of a `{stream, ...}` response returns when `Send` does not
return `ok`:

```erlang
ticks(Send) ->
    case Send(~"tick\n", nofin) of
        ok ->
            timer:sleep(1000),
            ticks(Send);
        {error, _Reason} ->
            ok
    end.
```

One that goes on runs without a client, and over HTTP/1.1 it keeps its
place in `max_clients`. `ok = Send(...)` stops it too, but over HTTP/1.1
and HTTP/3 the request ends with `request_exception` then. One that
waits long for something to send notices nothing, over any protocol: use
`{loop, ...}` for that, which is told, or write a heartbeat now and
then.
""".

-export_type([send_fun/0, stream_fun/0, push_fun/0, sendfile_spec/0, response/0, result/0]).

-doc """
The chunk-writing callback handed to a `t:stream_fun/0`. Each call
emits one chunk on the wire:

- `Send(Data, nofin)` — write `Data` and expect more.
- `Send(Data, fin)` — write `Data` then the size-0 terminator.
- `Send(Data, {fin, Trailers})` — write `Data`, the terminator, and
  serialized trailer headers (RFC 9112 §7.1.2).

Returns `ok` on success or `{error, Reason}` if the wire write
failed (peer close, kernel error, etc.).

Processes that the stream fun starts may call it too, a heartbeat beside
the one that writes the data for example, but not where
`roadrunner_compress` compresses the response. What one process writes
arrives in its order, and a chunk is never split by that of another (over
HTTP/1.1 on systems other than Linux, a chunk of up to 256 KB).

The process that runs the stream fun writes the end, once the others are
done. A write after the end, or once the client is gone, fails: with
`{error, closed}`, or over HTTP/2, and over HTTP/3 once the connection is
gone, with an exit of the process that writes (`stream_reset` or `conn_down`,
and `{quic_conn_down, _}`). Over HTTP/1.1 that is once the connection has
closed.
""".
-type send_fun() ::
    fun((iodata(), nofin | fin | {fin, roadrunner_http:headers()}) -> ok | {error, term()}).

-doc """
The stream callback for `{stream, _, _, Fun}` responses. The
framework calls `Fun(Send)` with a `t:send_fun/0`; the fun emits
chunks via `Send` and returns when the stream is complete.
""".
-type stream_fun() :: fun((send_fun()) -> any()).

-doc """
The push callback handed to a `{loop, _, _, State}` handler via
`handle_info/3`. Each call writes one chunk to the wire, and returns
`{error, closed}` once the connection is gone; a `{stop, NewState}` after
that ends the loop normally.
""".
-type push_fun() :: fun((iodata()) -> ok | {error, term()}).

-doc """
The `{Filename, Offset, Length}` triple for a `{sendfile, _, _, _}`
response. Bytes `[Offset, Offset+Length)` of the file are emitted
verbatim. The handler sets the `Content-Type`. Over HTTP/1.1 the server
states `Length` as the `Content-Length`; over HTTP/2 and HTTP/3 the
handler may set it.

`{fresh, Filename}` says that `Length` is the size of the file, looked up
just now. A small file is then read in one step instead of being opened, read
and closed, and that step reads all the file has: leave `fresh` out when the
size is an older one, as the file may have grown a lot since.
`roadrunner_static` uses it where it looks the size up for each request.
`{cached, Filename, Bytes}` has all of the file with it, so the disk is not
asked: `roadrunner_static` answers so for a file it holds in memory.
""".
-type sendfile_spec() :: {
    Filename ::
        file:filename_all()
        | {fresh, file:filename_all()}
        | {cached, file:filename_all(), binary()},
    Offset :: non_neg_integer(),
    Length :: non_neg_integer()
}.

-doc """
Handler response shape returned alongside the (mutated) request map.

Response header names MUST be ASCII lowercase. HTTP/2 requires this on the
wire per RFC 9113 §8.1.2 (clients reject responses with uppercase names);
the HTTP/1.1 path emits names verbatim, so the requirement is uniform
across protocols. Framework helpers (`roadrunner_resp:*`,
`roadrunner_compress`, the auto-injected `~"date"` header) all emit
lowercase names; handler-supplied tuples must follow suit.

Over HTTP/2 and HTTP/3, a client can tell the server the most header
bytes it will take (`SETTINGS_MAX_HEADER_LIST_SIZE` on HTTP/2, RFC 9113
§6.5.2, `SETTINGS_MAX_FIELD_SECTION_SIZE` on HTTP/3, RFC 9114 §4.2.2,
both counted as name + value + 32 per field, `:status` and the auto
headers such as `date` included), and the server keeps to it. A response
whose headers are over it is answered `500` instead, before anything is
sent, the error is logged and telemetry reports the `500`. Trailers over
it come after the status is sent, so the stream is reset instead.
""".
-type response() ::
    {StatusCode :: roadrunner_http:status(), roadrunner_http:headers(), Body :: iodata()}
    | {stream, StatusCode :: roadrunner_http:status(), roadrunner_http:headers(), stream_fun()}
    | {loop, StatusCode :: roadrunner_http:status(), roadrunner_http:headers(), State :: term()}
    | {sendfile, StatusCode :: roadrunner_http:status(), roadrunner_http:headers(), sendfile_spec()}
    | {websocket, Module :: module(), State :: term()}
    | {websocket, Module :: module(), State :: term(), roadrunner_ws_handler:upgrade_opts()}
    | {send, roadrunner_http:headers(), roadrunner_send:sender()}.

-doc """
What `handle/1` returns: a pair of the handler's `t:response/0` and
the (possibly mutated) request map. Threading `Req2` back lets the
conn drain unread bodies in manual-buffering mode and response
middlewares observe / rewrite.
""".
-type result() :: {response(), roadrunner_req:request()}.

-doc """
Invoked once per parsed request. Receives the request map and
returns a `{Response, Req2}` pair where `Response` is one of the
shapes listed in the moduledoc (buffered, stream, sendfile, loop,
websocket, send) and `Req2` is the (possibly mutated) request map threaded
back to the framework. Always return `Req2` so the conn can drain
unread bodies in manual-buffering mode and response middlewares can
observe / rewrite.
""".
-callback handle(Request :: roadrunner_req:request()) -> result().

-doc """
Optional, only fired for `{loop, _, _, State}` responses. The
framework dispatches every non-OTP Erlang message delivered to the
process running the handler (the connection on HTTP/1.1, the stream
worker on HTTP/2 and HTTP/3) through this callback. `Push(Data)`
writes one chunk to the wire. Return `{ok, NewState}` to keep
looping or `{stop, NewState}` to emit the size-0 terminator and
close. Handlers that don't export this callback can't use
`{loop, ...}` responses.

When the client connection goes away while the loop is still running,
the framework delivers a final `{roadrunner_disconnect, Reason}`
message through this callback so the handler can drop pubsub
subscriptions and stop work instead of discovering the dead socket on
its next push:

- `{roadrunner_disconnect, closed}` — the peer closed (or errored) the
  HTTP/1 connection.
- `{roadrunner_disconnect, reset}` — the peer cancelled this stream
  (HTTP/2 `RST_STREAM`, HTTP/3 `RESET_STREAM`).
- `{roadrunner_disconnect, conn_down}` — the owning connection process
  died (HTTP/2 / HTTP/3).

It is delivered at most once, the loop then ends regardless of the
return value (the wire is gone, so no terminator is written). A handler
that does not match it explicitly falls through to its catch-all clause;
the loop still ends.

When the listener drains (`roadrunner_listener:drain/2` or
`notify_drain/2`) or stops (`stop/1`), with `graceful_drain` on (the
default), the handler gets `{roadrunner_drain, Deadline}` through this
callback on every protocol, so a long-lived loop (an SSE stream, say)
can finish on its own terms, for example by pushing a last event and
returning `{stop, NewState}`, before the deadline closes it. `Deadline`
is in `erlang:monotonic_time(millisecond)` units. On HTTP/2 and HTTP/3
it arrives once per connection, even when the listener broadcasts again;
on HTTP/1.1 each broadcast reaches the handler. A handler that ignores
it keeps running until `drain/2` kills its connection at the deadline,
or, after `notify_drain/2` or `stop/1`, which kill nothing, until it
ends. On HTTP/3, `stop/1` closes the connection with the listener's QUIC
sockets: the handler gets `{roadrunner_disconnect, conn_down}` and ends,
not always after the drain message.
""".
-callback handle_info(Info :: term(), Push :: push_fun(), State :: term()) ->
    {ok, NewState :: term()} | {stop, NewState :: term()}.

-doc """
Optional setup run when the routes compile. When the handler exports it,
the router calls it once for every route that names the handler, at
listener start and on every `roadrunner_listener:reload_routes/2`, never
per request. It works with every route form: the `{Path, Handler}` and
`{Path, Handler, State}` tuples, the map form, and the listener's
single-handler `routes => Handler | {Handler, State} | #{handler := Handler}`
forms.

`State` is the route's state, or `undefined` when the route sets none.
The return value replaces it: `roadrunner_req:state/1` returns it on every
request the route answers, and `roadrunner_router:match/3` reports it.

Validate options and precompute here (resolve paths, build lookup tables):
a raise stops the listener from starting. On `reload_routes/2` it refuses
the reload instead: the call returns `{error, {init_failed, Reason}}` and
the listener keeps serving its current routes. The reason is wrapped as
`{init_route_failed, Path, Handler, Reason}` so the error names the route
(`Path` is `undefined` for the single-handler forms).
`roadrunner_router:validate/1` does not run it, and `compile/2` runs it
only once the whole table has passed validation.

Start no application here. Before OTP 29 a stop of Roadrunner that comes at
that moment would wait for ever.

A handler without `init_route/1` keeps its state exactly as the route wrote
it.
""".
-callback init_route(State :: term()) -> NewState :: term().

-optional_callbacks([handle_info/3, init_route/1]).
