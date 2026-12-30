-module(roadrunner_ws_handler).
-moduledoc """
Behaviour for WebSocket handlers.

After a successful upgrade — signaled by a regular `roadrunner_handler`
returning `{websocket, Module, State}` (or `{websocket, Module, State,
Opts}` with `t:upgrade_opts/0`) — the session
drives a frame loop that calls `handle_frame/2` for each non-control
frame received from the client.

Control frames are handled by the session: it answers a `ping` with a
`pong` and a `close` with the closing handshake. A handler that exports
the optional `handle_control/2` also sees each `ping` and `pong`; a
`close` never reaches the handler (`terminate/2` reports it). The handler may reply
with zero or more frames (each `{Opcode, Payload}` — always
`Fin = true`) or signal close to terminate the session gracefully:

- `{close, State}` sends an empty close frame (RFC 6455 §5.5.1
  permits this).
- `{close, Code, Reason, State}` sends a close frame carrying the
  status code and reason text. `Code` must be a code a server may
  send: 1000-1003, 1007-1014 (RFC 6455 §7.4 and the IANA registry:
  1012 service restart, 1013 try again later, 1014 bad gateway), or
  3000-4999. `Reason` is iodata that must be
  valid UTF-8 and at most 123 bytes (a control frame's payload limit,
  RFC 6455 §5.5). The framework crashes the session on invalid
  `Code` / `Reason` rather than emit a malformed close frame.
- `{close, Code, Reason, Frames, State}` sends `Frames`, then that
  close frame, in the same write.

State is passed through unchanged by the framework.

## Check the `Origin` of a cookie's session

A browser lets any site open a WebSocket to yours, and sends your cookies
with the upgrade request: neither the same-origin policy nor CORS applies
to it (`roadrunner_cors` does not stop it). So an endpoint that knows its
user by a cookie would let another site the user visits talk to it as that
user, and read the answers. The browser names that site in `Origin`, which
a page cannot change, so check it before the upgrade:

```erlang
handle(Req) ->
    case roadrunner_req:header(~"origin", Req) of
        ~"https://app.example.com" -> {{websocket, chat_ws, #{}}, Req};
        _ -> {roadrunner_resp:text(403, ~"Forbidden"), Req}
    end.
```

Compare the whole value with the origins you serve, scheme included: a
prefix or suffix match lets `https://app.example.com.evil.example` in.
Clients that are not browsers may send no `Origin`, or any. An endpoint
that takes a token the page has to send itself, in the first message say,
does not depend on this, and `SameSite` cookies narrow it without replacing
it: they still come from every site under your own domain.

## The session's process

The session runs in the connection's own process, the one that served
the upgrade request, so `self()` in a callback is the connection. No request
before that one had this process (see `roadrunner_handler`).
Anything that raises while the session runs, in a callback or in what
the session does with a callback's return (an unknown return shape, an
invalid close code), ends the session: it is logged (unless it is an
exit with `normal`, `shutdown` or `{shutdown, _}`), `terminate/2` is not
called, and the connection closes and releases its listener slot.

An exit signal is different: a linked process that dies, a
`max_heap_size` kill or `exit(Pid, kill)` takes the connection down
with it: no `request_stop` or connection close event fires, and its
listener slot comes back through the listener's slot reconciliation
rather than at once. A handler that links to workers it
does not want to share a fate with should turn `trap_exit` on: their
exits then arrive in `handle_info/2` as `{'EXIT', Pid, Reason}`. The
listener's hard drain kills with `exit(Pid, kill)`, which trapping
cannot catch, so it still ends the session at the deadline.

The 4-tuple `{reply, Frames, NewState, Opts}` and 3-tuple
`{ok, NewState, Opts}` variants accept an opt list. Currently
recognized opt:

- `hibernate` — after the framework finishes processing this event
  (and any other queued events), the session process hibernates
  until the next inbound frame. Useful for mostly-idle WebSocket
  endpoints (chat, notifications, LiveView channels) — drops the
  per-process heap to ~1KB and saves significant memory at scale.
  Hibernation has a per-wake CPU cost (~tens of microseconds for
  the GC), so don't enable it for high-frequency frame patterns.

The optional `init/1` callback runs once in the session process
after the 101 has been written to the wire and before the first
frame is read. It receives the state passed via the upgrade tuple
and may emit zero or more frames or close immediately. Use it to
register pubsub subscriptions, start linked workers, or push
priming frames at connect-time (e.g. a snapshot the client
expects before sending its first frame).

The optional `handle_info/2` callback receives any Erlang message
delivered to the session process that is not a transport
`active`-mode tuple (data/closed/error) or the listener's
`{roadrunner_drain, _}`, which goes to `handle_drain/2` instead. Use it
for pubsub / asynchronous push patterns where the handler subscribes to
topics in `init/1` or `handle_frame/2` and forwards inbound messages to
the WebSocket peer. Handlers that don't export this callback have
unknown messages dropped silently.

The optional `terminate/2` callback runs once when the session ends in
an orderly way, with the reason it ended, for handlers that need to
release something the session owned.

All callbacks share the same return shape — `{reply, Frames,
NewState}`, `{ok, NewState}`, `{close, NewState}`, or
`{close, Code, Reason, NewState}`, optionally with a 4-tuple
`Opts` list for `hibernate` on the reply / ok shapes.
""".

-doc """
Per-event option flags. Currently only `hibernate` is recognized;
when included in a 4-tuple callback return, the framework hibernates
the session process after the event finishes processing.
""".
-type opt() :: hibernate.

-doc """
Unified return shape for all `roadrunner_ws_handler` callbacks.

- `{reply, Frames, NewState}` — emit each `{Opcode, Payload}` frame
  (always with FIN=true) and keep the session open.
- `{reply, Frames, NewState, Opts}` — same, with an opt list (e.g.
  `[hibernate]`).
- `{ok, NewState}` — no outbound frames, keep the session open.
- `{ok, NewState, Opts}` — same, with an opt list.
- `{close, NewState}` — send an empty close frame and terminate.
- `{close, Code, Reason, NewState}` — send a close frame carrying
  `Code` (a server-permitted code: RFC 6455 §7.4 and the IANA close code
  registry, see the module docs) and UTF-8 `Reason`.
  The framework crashes the session if `Code` / `Reason` is invalid
  rather than emit a malformed close.
- `{close, Code, Reason, Frames, NewState}` — emit `Frames`, then that
  close frame, and terminate.
""".
-type result() ::
    {reply, Frames :: [{roadrunner_ws:opcode(), iodata()}], NewState :: term()}
    | {reply, Frames :: [{roadrunner_ws:opcode(), iodata()}], NewState :: term(), [opt()]}
    | {ok, NewState :: term()}
    | {ok, NewState :: term(), [opt()]}
    | {close, NewState :: term()}
    | {close, Code :: roadrunner_ws:close_code(), Reason :: iodata(), NewState :: term()}
    | {close, Code :: roadrunner_ws:close_code(), Reason :: iodata(),
        Frames :: [{roadrunner_ws:opcode(), iodata()}], NewState :: term()}.

-doc """
Optional. Runs once in the session process after the 101 has been
written to the wire and before the first frame is read, with the
state from the upgrade tuple `{websocket, Module, State[, Opts]}`. Use it
to register pubsub subscriptions, start linked workers, or push
priming frames at connect-time. Returns the same shape as
`handle_frame/2`. Handlers that don't export this callback skip
the init step.
""".
-callback init(State :: term()) -> result().

-doc """
Invoked for each non-control frame received from the client, after
the framework has reassembled fragmented messages (so the handler
always sees a complete `text` or `binary` payload). Returns one of
the `result/0` shapes: reply with frames, stay open, close
gracefully, or close with a code + reason. Control frames
(`ping`/`pong`/`close`) are auto-handled by the framework and
never reach this callback.
""".
-callback handle_frame(Frame :: roadrunner_ws:frame(), State :: term()) -> result().

-doc """
Optional. Receives any Erlang message delivered to the session
process that isn't a transport `active`-mode event or the listener's
`{roadrunner_drain, _}` (see `handle_drain/2`). Use for
pubsub / asynchronous push patterns. Returns the same shape as
`handle_frame/2`. Handlers that don't export this callback have
unknown messages dropped silently.
""".
-callback handle_info(Info :: term(), State :: term()) -> result().

-doc """
Optional. Fires when the listener broadcasts `{roadrunner_drain,
Deadline}` (typically during a deploy via
`roadrunner_listener:drain/2` or `roadrunner_listener:notify_drain/2`,
and as it stops, `roadrunner_listener:stop/1`). The session runs in
its connection's process, which is in the listener's drain registry
(unless `graceful_drain => false`), so every WS session sees the
broadcast.

`Deadline` is an integer monotonic-time millisecond: on `drain/2` the
moment the listener kills the conns that haven't wound down, on
`notify_drain/2` the caller's value, on `stop/1` the moment of the stop.
Handlers can subtract `erlang:monotonic_time(millisecond)` to compute
remaining grace.

Returns the same shape as `handle_frame/2`: push final frames, keep
the session open, or close gracefully (typically `{close, 1000, ~"",
NewState}` so the client reconnects to the new server version).
Handlers that don't export this callback let the session keep
running: with `graceful_drain` on, `drain/2` kills the connection with
`exit(Pid, kill)` once its deadline expires, while after `notify_drain/2`
or `stop/1`, which kill nothing, the session runs on until it ends.

With many sessions, don't close them all from this callback: keep the
session open, schedule a message at a random point before `Deadline`,
leaving a round trip before it, with `erlang:send_after/3`, and close
from `handle_info/2`. That spreads the clients' reconnects and keeps the
closes under the listener's `max_lingering`. A session closed that way
ends with `terminate/2` reason `normal`, not `shutdown`. This suits
`drain/2` and `notify_drain/2` with a deadline ahead; on `stop/1` the
deadline is the moment of the stop, so close at once there.
""".
-callback handle_drain(Deadline :: integer(), State :: term()) -> result().

-doc """
Why a session ended, as `terminate/2` gets it:

- `normal` — the handler closed it (a `close` return).
- `{remote, Code, Reason}` — the client sent a close frame with a
  status code and a (possibly empty) UTF-8 reason.
- `remote` — the client sent a close frame without a status code.
- `shutdown` — the handler closed it from `handle_drain/2`, as the
  listener drains or stops.
- `timeout` — the client sent nothing for the session's `idle_timeout`
  (`t:upgrade_opts/0`).
- `{error, Reason}` — the connection or the client failed: `closed`
  when the socket closed without a close frame, the transport's error,
  or the close the session sent for a client error (`protocol_error`,
  `invalid_payload`, or the cap a frame or message went over:
  `max_frame_size`, `max_message_size`, or `max_unfinished_bytes` when
  the listener's budget for unfinished messages could not hold a
  fragment, see `t:roadrunner_event_handler:ws_reject_reason/0`).
""".
-type terminate_reason() ::
    normal
    | remote
    | {remote, roadrunner_ws:close_code(), binary()}
    | shutdown
    | timeout
    | {error, term()}.

-doc """
Options for one session, the 4th element of a `{websocket, Module, State,
Opts}` upgrade. Each falls back to the listener's `ws` option of the same
name (`t:roadrunner_listener:ws_opts/0`):

- `headers` — added to the `101 Switching Protocols` response (e.g. a
  `set-cookie`). The handshake's own headers (`upgrade`, `connection`,
  `sec-websocket-accept`, `sec-websocket-extensions`) win: an entry
  naming one of them is dropped, as is a `content-length` or
  `transfer-encoding`, which a 1xx response must not carry.
- `compress` — whether to accept the client's permessage-deflate offer,
  and with which zlib settings (`t:roadrunner_ws:compress/0`).
- `idle_timeout` — close the session (code 1001, `terminate/2` gets
  `timeout`) when the client sent nothing for this many milliseconds;
  checked once per interval, so within two of them. `infinity` turns off
  a listener-wide one for this session.
- `max_frame_size`, `max_message_size`, `recv_buffer`,
  `hibernate_after`, `active` — as the listener's (`hibernate_after` also takes
  `infinity`, to turn the listener's off for this session). A
  `max_frame_size` set without `max_message_size` raises the message cap
  to it when the listener's is smaller.
- `fullsweep_after`, `min_heap_size`, `max_heap_size` — the session's
  garbage collection settings. The session runs in its connection's
  process, which takes them for the session's lifetime
  (`erlang:process_flag/2`); they default to the listener's
  `handler_spawn` options. A larger `min_heap_size` trades memory per
  session for fewer collections.
- `heap_floor` — the session's heap floor, as the listener's `ws`
  option: `false`, or a map of `max` (the most heap it keeps between
  `handle_info/2` calls) and `min` (the least one must have needed to
  raise it). Keys left out keep the listener's.

The listener's `max_unfinished_bytes` is not among them: it is one budget
that all the listener's sessions share, so a session's fragments count
against it whatever its own `max_message_size`.

The values are the application's to get right, as the rest of a
response is: most are not checked at the upgrade. An upgrade the session
cannot run with fails as a handler crash does: over HTTP/1.1 the request
is answered `500` and the connection closes, before any `101`. That
covers a key not listed here, a `max_frame_size` or `max_message_size`
outside `t:roadrunner_listener:limit/0`, `headers` that cannot go in a
response (one with a CR, LF or NUL, say), and a `compress` or
`heap_floor` of the wrong shape. A value the session only finds it cannot
use as it starts, such as a garbage collection setting
`erlang:process_flag/2` refuses, ends the session right after its `101`,
as a crash in a callback does.
""".
-type upgrade_opts() :: #{
    headers => roadrunner_http:headers(),
    compress => roadrunner_ws:compress(),
    idle_timeout => roadrunner_listener:wait_ms(),
    max_frame_size => roadrunner_listener:limit(),
    max_message_size => roadrunner_listener:limit(),
    recv_buffer => roadrunner_listener:positive_limit(),
    hibernate_after => roadrunner_listener:wait_ms(),
    active => roadrunner_listener:active(),
    fullsweep_after => non_neg_integer(),
    min_heap_size => non_neg_integer(),
    max_heap_size => erlang:max_heap_size(),
    heap_floor => roadrunner_listener:heap_floor()
}.

-doc """
Optional. Runs once in the session process as the session ends, after
any final frames (including the close) went out, with the reason it
ended and the last state. The return value is ignored. Use it to
release what the session holds that its exit would not.

It is not called when a callback crashes, or when the session is killed
(the listener's drain deadline passing for a handler without
`handle_drain/2`).
""".
-callback terminate(Reason :: terminate_reason(), State :: term()) -> term().

-doc """
Optional. Gets each `ping` and `pong` frame the client sends, as a
`#{opcode := ping | pong, payload := Payload}` frame map, after the
session answered a `ping` with its `pong`. Returns the same shape as
`handle_frame/2`. Handlers that don't export it never see control
frames.
""".
-callback handle_control(Frame :: roadrunner_ws:frame(), State :: term()) -> result().

-optional_callbacks([init/1, handle_info/2, handle_drain/2, handle_control/2, terminate/2]).

-export_type([opt/0, result/0, terminate_reason/0, upgrade_opts/0]).
