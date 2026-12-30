-module(roadrunner_listener).
-moduledoc """
Listener gen_server — owns the listen sockets and the acceptor pool
for one named roadrunner instance.

Plain TCP is backed by `gen_tcp` with the legacy `inet_drv` backend.
The OTP-27 `{inet_backend, socket}` NIF path was tried but adds
significant own-time overhead on short-lived connections via
per-socket-option lookups. TLS is backed by `ssl`, gated by the
`tls` opt.
Both paths share the same `roadrunner_transport` tagged-socket abstraction.

On `init/1` the listener opens its listen sockets (`num_listen_sockets`,
several sharing the port where the system allows it), builds the shared
connection options (dispatch + body limits + timeouts + `max_clients`
counter), and spawn-links its `roadrunner_acceptor` processes
(`num_acceptors`, default one per online scheduler, at most 10, and at
least one per listen socket), dealt over the sockets.
Connection workers are unlinked from the acceptor so a single
connection crash doesn't take the pool down.

All duration and interval values in `opts()` are in milliseconds —
`request_timeout`, `keep_alive_timeout`, `hibernate_after`, and
`slot_reconciliation.interval`.

An option set to a value its type in `t:opts/0` does not take stops the
listener from starting, with `{invalid_listener_opt, Key, Value}` as the
reason (a bad route or middleware entry has an error of its own). In this
and other errors, `redacted` stands where a value was left out, as it can be
a secret. Options given as a function that fails end the start with
`{listener_opts_failed, Reason}`.
""".

-behaviour(gen_server).

-include("roadrunner_proto_opts.hrl").
-include_lib("kernel/include/file.hrl").

-export([
    start_link/2,
    stop/1,
    drain/2,
    notify_drain/2,
    register_for_drain/2,
    port/1,
    quic_port/1,
    info/1,
    status/1,
    reload_routes/2
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
%% Exported for a direct test of the socket options on each OS.
-export([send_opts/3]).
%% Exported for a direct test of the listen socket count on each system.
-export([port_sharing/2, checked_sharing/3, listen_sockets/4, auto_listen_sockets/2]).
%% Exported for a direct test of an acceptor that does not end in time.
-export([await_ends/2, try_acceptor/4, closed_from_outside/1, ask_within/2]).
-export([answer/1]).
%% Exported for a direct test of the backlog on each socket backend, and of
%% the backend.
-export([backlog/2, inet_backend/0]).

-export_type([
    opts/0,
    body_buffering/0,
    timeout_ms/0,
    positive_timeout_ms/0,
    limit/0,
    positive_limit/0,
    positive_limit_or_infinity/0,
    limit_or_infinity/0,
    wait_ms/0,
    request_cap/0,
    protocol/0,
    active/0,
    heap_floor/0
]).

%% The longest a `receive` waits, so the cap on every timeout a
%% connection arms its waits from.
-define(MAX_TIMEOUT_MS, 16#FFFFFFFF).
%% The 31-bit cap on sizes, counts and the other limits.
-define(MAX_LIMIT, 16#7FFFFFFF).

%% `num_listen_sockets => auto` binds one listen socket for this many
%% schedulers (auto_listen_sockets/2).
-define(SCHEDULERS_PER_LISTEN_SOCKET, 6).
-ifdef(COMMON_TEST).
%% A test's stand-in for the system a listener runs on (listen_os/0) and for
%% its number of schedulers (schedulers/0).
-define(LISTEN_OS_KEY, {?MODULE, listen_os}).
-define(SCHEDULERS_KEY, {?MODULE, schedulers}).
-endif.

-doc """
How a listener reads request bodies (`body_buffering` in `t:opts/0`):
`auto` reads the whole body before the handler runs, `manual` leaves it
to the handler.
""".
-type body_buffering() :: auto | manual.

-doc """
A timeout in milliseconds, up to `16#FFFFFFFF` (about 49 days), the
longest a `receive` waits.
""".
-type timeout_ms() :: 0..?MAX_TIMEOUT_MS.

-doc "A `t:timeout_ms/0` of at least 1 ms.".
-type positive_timeout_ms() :: 1..?MAX_TIMEOUT_MS.

-doc """
A size, count or time limit up to `2^31-1`, the largest HTTP/2 window
(RFC 9113 §6.9.1) and the cap on every such option.
""".
-type limit() :: 0..?MAX_LIMIT.

-doc "A `t:limit/0` of at least 1.".
-type positive_limit() :: 1..?MAX_LIMIT.

-doc "A `t:positive_limit/0`, or `infinity` for no limit.".
-type positive_limit_or_infinity() :: positive_limit() | infinity.

-doc "A `t:limit/0`, or `infinity` for no limit.".
-type limit_or_infinity() :: limit() | infinity.

%% What `os:version/0` gives: a release triple, or a string on some systems.
-type os_version() :: {non_neg_integer(), non_neg_integer(), non_neg_integer()} | string().

%% Who enforces `send_timeout` (send_timeout_by/2): the kernel's
%% `TCP_USER_TIMEOUT`, the emulator's own `send_timeout`, or both.
-type send_timeout_by() :: kernel | emulator | both.

-doc """
How long a connection or WebSocket session waits before it acts: a
`t:positive_timeout_ms/0`, or `infinity` to wait forever. It is what the
idle and stall options take (`hibernate_after` in `t:opts/0` and in
`t:ws_opts/0`, `idle_timeout` in `t:ws_opts/0`, `send_stall_timeout` in
`t:http2_opts/0` and `t:http3_opts/0`), where `0` would mean nothing and is
refused.
""".
-type wait_ms() :: positive_timeout_ms() | infinity.

-doc """
A cap on a count of requests (`max_keep_alive_requests` and
`max_concurrent_requests` in `t:opts/0`), or `infinity` for none.
""".
-type request_cap() :: pos_integer() | infinity.

-doc """
How a connection or WebSocket session reads its socket: `once`, or up to
`N` reads before it asks for more. `32767` is the largest count
`inet:setopts/2` and `ssl:setopts/2` accept.
""".
-type active() :: once | 1..32767.

-doc """
A WebSocket session's heap floor (`heap_floor` in `t:ws_opts/0`): `false`,
or the most heap it keeps between `handle_info/2` calls (`max`) and the
least one must have needed to raise it (`min`).
""".
-type heap_floor() :: false | #{max => pos_integer(), min => non_neg_integer()}.

-define(DEFAULT_MAX_CONTENT_LENGTH, 10485760).
%% A point where a test can stop this process (`roadrunner_route_pause`).
-ifdef(COMMON_TEST).
-define(PAUSE(Point), roadrunner_route_pause:here(Point)).
-else.
-define(PAUSE(Point), ok).
-endif.
-define(DEFAULT_REQUEST_TIMEOUT, 30000).
%% Bound on `ssl:handshake/2`, run by the connection process after the
%% acceptor hands the socket over. Without one, a client that connects
%% to a TLS listener and never sends a ClientHello holds its
%% `max_clients` slot and descriptor indefinitely. 5 s comfortably
%% covers slow real clients.
-define(DEFAULT_TLS_HANDSHAKE_TIMEOUT, 5000).
-define(DEFAULT_KEEP_ALIVE_TIMEOUT, 60000).
%% The floor of an HTTP/3 connection's idle timeout, as HTTP/2's.
-define(MIN_QUIC_IDLE_TIMEOUT, 1000).
%% A conn killed outright (`exit(Pid, kill)`, a `max_heap_size` kill) skips
%% its exit path and leaks a slot and a drain-registry row for the life of
%% the listener; only the reaper gives them back, so it runs by default.
%% One tick a minute costs at most one `is_process_alive` per registered
%% conn, and an orphan is reaped within two ticks.
-define(DEFAULT_SLOT_RECONCILIATION_INTERVAL, 60000).
%% How often the route rate-limit buckets that are full again are dropped.
%% Only full ones go, which a client cannot tell from none, so this bounds
%% how long idle buckets hold memory, not how the limits behave.
-define(ROUTE_RATE_LIMIT_SWEEP_INTERVAL, 10000).
%% How often HTTP/3 looks whether its certificate's files changed, as often as `ssl`
%% does by default (`ssl_pem_cache_clean`).
-define(LOOK_AT_CERTIFICATE, 120_000).
%% The most acceptors spawned by default; fewer when there are fewer
%% online schedulers (`default_num_acceptors/0`).
-define(MAX_DEFAULT_NUM_ACCEPTORS, 10).
-define(DEFAULT_MAX_KEEP_ALIVE, infinity).
-define(DEFAULT_MAX_CLIENTS, 16384).
-define(DEFAULT_MAX_CONCURRENT_REQUESTS, infinity).
%% The `max_lingering` a listener takes unless set (`max_lingering/1`).
-define(DEFAULT_MAX_LINGERING, 256).
%% The HTTP/2 `ping_policy` a listener takes unless set: a PING flood
%% guard (see `t:http2_opts/0`).
-define(DEFAULT_PING_POLICY, #{min_time => 1000, permit_without_stream => true, max_strikes => 2}).
%% The HTTP/2 `control_frame_policy` a listener takes unless set: a guard
%% against floods of frames that serve nothing (see `t:http2_opts/0`).
-define(DEFAULT_CONTROL_FRAME_POLICY, #{max => 1000, window => 10000}).
%% `Retry-After` seconds on a request shed at the in-flight ceiling.
-define(DEFAULT_SHED_RETRY_AFTER, 1).
%% The longest a listener that closed its listen sockets waits for its
%% acceptors to end before it tells the connections. It takes them well under
%% a millisecond, or one trip through the run queue on a server with more
%% work than it can do.
-define(ACCEPTORS_END_MS, 1000).
%% How long the start of `ssl` may take. It takes some 25 ms, and longer on a small
%% device that loads its code from a slow card.
-define(START_SSL_MS, 10000).
%% The longest a drain waits at its deadline for the processes it killed to end.
%% They do at once, unless native code keeps a scheduler.
-define(KILLED_END_MS, 500).
%% How often a drain looks for connections that died without giving their slot back.
-define(DRAIN_RECONCILE_MS, 1000).
%% How long after an acceptor ended the listener looks whether to start a new one,
%% how many processes the node should have to spare then, and after how many looks
%% it makes do with `?FEW_PROCESSES`. With fewer than those it starts none: a TLS
%% connection takes several, and one that `ssl` starts in part can leave some of
%% them behind for good.
-define(ACCEPTOR_AGAIN_MS, 100).
%% The first look after an acceptor that found no process to spare. Longer, as on a
%% node that goes on running full each new one may end the same way.
-define(ACCEPTOR_PAUSE_MS, 1000).
-define(SPARE_PROCESSES, 64).
-define(FEW_PROCESSES, 16).
-define(ACCEPTOR_WAITS, 50).
%% The acceptors replaced after a fault within so many milliseconds. One more
%% stops the listener.
-define(MAX_ACCEPTOR_FAULTS, 5).
-define(ACCEPTOR_FAULTS_MS, 10000).
-define(DEFAULT_MIN_BYTES_PER_SECOND, 100).
%% TCP listen backlog (kernel SYN/accept queue depth). OTP defaults to 5,
%% which a burst of concurrent connects overflows; 1024 matches cowboy. A
%% listener that leaves its listen sockets to us has this for every acceptor
%% (listen_sockets/4).
%% Linux clamps the effective value at `net.core.somaxconn`.
-define(DEFAULT_SOCKET_BACKLOG, 1024).
%% How long a send may wait for a client that reads nothing before the
%% connection closes: the default `keep_alive_timeout` and, on HTTP/2 and
%% HTTP/3, `send_stall_timeout`.
-define(DEFAULT_SEND_TIMEOUT, 60000).
%% The most bytes the kernel holds for a connection that it has not sent
%% yet (`TCP_NOTSENT_LOWAT`).
-define(DEFAULT_MAX_UNSENT_BYTES, 65536).
%% The largest single read: a TLS socket's inet `buffer`, and what a
%% plain-TCP socket grows to for a large body or WebSocket frame (see the
%% `buffer` note in `base_listen_opts/2`).
-define(DEFAULT_RECV_BUFFER, 65536).
%% The inet `buffer` a plain-TCP socket starts with: what it reads request
%% heads with and holds while it waits for the next request or frame. Most
%% heads and messages fit it, and the socket grows to `recv_buffer` for a
%% large body or frame.
-define(DEFAULT_IDLE_RECV_BUFFER, 4096).
%% Spawn config for every handler-running process (connection process +
%% HTTP/2/3 stream workers). `fullsweep_after, 0` reclaims the per-connection
%% heap that grows building a response (e.g. a JSON encoder's transient iolist)
%% instead of hoarding it as old-gen garbage across keep-alive requests — at
%% high connection counts the difference between hundreds of MB and a few GB.
-define(DEFAULT_HANDLER_SPAWN_OPTS, [{fullsweep_after, 0}]).
%% The most heap, in words, a connection keeps between requests as its floor,
%% or starts its HTTP/2 and HTTP/3 stream workers at (the `max` of
%% `handler_spawn.heap_floor`): a step of the emulator's heap-size ladder,
%% about 360 KB, well above what a handler building a sizeable JSON
%% response needs (about 17,700 words).
-define(DEFAULT_HEAP_FLOOR, 46422).
%% The least heap, in words, a WebSocket session's `handle_info/2` must
%% have needed to raise its floor (the `min` of `ws.heap_floor`): a step of the
%% heap-size ladder, about 20 KB. Small messages (a timer, a presence
%% ping) leave the floor; building a sizeable push raises it.
-define(DEFAULT_WS_HEAP_FLOOR_MIN, 2586).
%% WebSocket size caps. An unfinished message stays on a long-lived
%% connection, so its cap is also what each connection can be made to
%% hold: 1 MB, not the request body's 10 MB.
-define(DEFAULT_WS_MAX_FRAME_SIZE, 1048576).
-define(DEFAULT_WS_MAX_MESSAGE_SIZE, 1048576).
%% What all of a listener's WebSocket sessions may hold in unfinished
%% messages together: 64 MB, 64 messages at the 1 MB cap, so connections
%% × cap no longer decides how much a fragment flood can pin.
-define(DEFAULT_WS_MAX_UNFINISHED_BYTES, 67108864).
%% Per-connection concurrent client-initiated request (bidirectional)
%% stream cap advertised to HTTP/3 peers. Set explicitly so the bound
%% (and the memory it implies: streams × `max_content_length`) is
%% roadrunner's, not whatever default the QUIC transport happens to use.
-define(H3_MAX_STREAMS_BIDI, 100).
%% RFC 9114 §8.1.
-define(H3_REQUEST_CANCELLED, 16#010C).

%% Default number of reuseport listeners in the HTTP/3 pool, overridable
%% per listener via `{http3, #{listeners => N}}` in `protocols`. The N
%% listeners bind the same UDP port with SO_REUSEPORT and share one
%% connection registry; the kernel spreads inbound datagrams across them
%% so demux parallelizes across cores instead of funnelling through one
%% process. (The pool sup takes `pool_size`, the count BEYOND its base
%% listener, so the wiring passes `listeners - 1`.)
-define(DEFAULT_H3_LISTENERS, 8).
%% How many handshakes each of them may start for clients whose address is not
%% validated, those that are finished not counted, in this many milliseconds, or in
%% `tls_handshake_timeout` where that is longer. A client at a real address
%% finishes within a round trip, so this is hundreds of new clients a second
%% before one is sent a Retry, while those that never do cost about three
%% handshakes a second.
-define(UNVALIDATED_PER_LISTENER, 16).
-define(UNVALIDATED_PERIOD, 5000).
-define(MAX_H3_LISTENERS, 1024).
%% The shortest HTTP/3 `secret` accepted: 32 bytes, the key size of the
%% HMAC-SHA256 and AES-256 keys derived from it.
-define(MIN_H3_SECRET, 32).

-doc """
Listener configuration map.

Required:
- `port`: TCP port to bind. `0` lets the kernel pick an ephemeral
  port; query it back with `port/1`.

Routing (pick one):
- `routes => module()`: single-handler dispatch. Every request
  goes to `Module:handle/1` (`OPTIONS *` too, with `*` as its path)
  and `roadrunner_req:state/1` returns `undefined`.
- `routes => {module(), term()}`: single-handler dispatch with
  per-handler state. The opaque second element is reachable from
  the handler via `roadrunner_req:state/1`.
- `routes => #{handler := module(), state => term(),
   middlewares => [...], fresh_process => boolean()}`: map form for
  single-handler dispatch; use it to attach per-handler middlewares, or to
  say whether each request gets a new process on HTTP/1.1
  (`t:roadrunner_router:route/0`), alongside the state.
- `routes => roadrunner_router:routes()`: list of route entries;
  each entry is either a `{Path, Handler}` / `{Path, Handler, State}`
  tuple or a `#{path := Path, handler := Handler, state => ...,
  middlewares => [...]}` map. First match wins, so the specific
  route goes above the general one; a route the entries above it
  already answer in full is a config error and raises at listener
  start rather than turning into a runtime 404. `OPTIONS *` reaches
  no route: the listener answers it itself (see
  `roadrunner_router:match/3`). A route's `max_concurrent_requests`
  bounds how many of its requests run at once, on top of the listener's
  own ceiling: the listener counts each such route, and reports it under
  `routes` in `info/1`. A finite listener `max_concurrent_requests` must
  stay above what the routes that queue can hold, their
  `max_concurrent_requests` plus `max_queued` added up, or the start fails
  with `{route_queues_reach_max_concurrent_requests, Sum, Max}`: on HTTP/2
  and HTTP/3 a request waiting in a route's queue already holds a slot of
  the listener's, and a full house of them would leave the other routes
  none. See the resource limits guide for sizing one.

Whichever form is used, a handler that exports the optional
`roadrunner_handler` callback `init_route/1` has it run once per route
when the listener starts (and on `reload_routes/2`), turning the route's
state into the one the handler sees. A raise in it stops the listener
from starting, with `{init_route_failed, Path, Handler, Reason}`. So does
an entry in a `middlewares` list that is not a middleware, with
`{invalid_middleware, Entry, Reason}` (see `roadrunner_middleware`).

A listener does not start with an option that it does not know, as a limit
under a wrong name, or in the wrong place, would not apply. The error,
`{unknown_listener_opts, Count, [{Where, Name, Hint}]}`, has the names, at most
20 of them, and where they belong, or the name that was likely meant. It covers the options here and those
in the map of a route, `handler_spawn`, `slot_reconciliation`, `overload_mode`,
and the config of `roadrunner_cors`, `roadrunner_compress` and
`roadrunner_etag`. The others, such as `protocols` and `ws`, have errors of
their own. Data of your own belongs into the `state` of a route.

Optional middleware and timing knobs (durations in milliseconds):
- `middlewares`: listener-wide pipeline applied to every request, a
  list (`t:roadrunner_middleware:middlewares/0`).
- `max_content_length`: request-body cap across HTTP/1.1, HTTP/2, and
  HTTP/3; an over-cap body answers `413 Payload Too Large` (and resets
  the stream on h2/h3). A non-negative integer, default 10 MB. On
  HTTP/1.1 it covers the chunk extensions of a chunked body too, which
  are not part of its content but could make it any length. The
  listener's cap takes no `infinity`, since it also bounds the bodies the
  listener reads whole before the handler runs. A route can set its own,
  larger or smaller, or `infinity` for bodies its handler reads as they
  arrive with `body_buffering => manual` (`t:roadrunner_router:route/0`).
- `ws`: WebSocket session tunables as a nested map (see
  `t:ws_opts/0`): `max_frame_size` (per-frame payload cap) and
  `max_message_size` (reassembled + decompressed message cap), both
  defaulting to 1 MB with over-cap closing the connection with code
  1009, `max_unfinished_bytes` (what all sessions together may hold in
  unfinished, fragmented messages, default 64 MB, over it closing the
  connection with code 1013, or 1009 when a message alone would hold
  more than all of it), plus `recv_buffer` (per-session inet
  `buffer`, which bounds
  per-connection memory at high WebSocket concurrency; adapts between
  the listener's `idle_recv_buffer` and `recv_buffer` when unset),
  `hibernate_after`
  (idle-session hibernation timeout in milliseconds; off when unset),
  `compress` (accept permessage-deflate, and with which zlib settings;
  default `false`), `idle_timeout` (close
  a session whose client sent nothing for that many milliseconds; off
  when unset) and `heap_floor` (the session's heap floor, `false` to
  turn it off or a map: `max`, the most heap in words a session keeps
  between events, by default `handler_spawn`'s; `min`, the least heap
  in words a `handle_info/2` must have needed to raise the floor,
  default `2586`, about 20 KB, so a session whose `handle_info/2`
  builds sizeable pushes starts each at the size the last one needed
  while small messages leave the floor; `0` lets every message raise
  it). An upgrade can set each but `max_unfinished_bytes` for its own
  session (`t:roadrunner_ws_handler:upgrade_opts/0`).
- `request_timeout`: header-read timeout on a fresh conn. With
  `body_buffering => manual` it also bounds reading the body: on
  HTTP/2 and HTTP/3 from dispatch, on HTTP/1.1 within the deadline the
  request's read started with (this timeout for a connection's first
  request, `keep_alive_timeout` after). `roadrunner_req:set_body_timeout/2`
  changes it per request. With `auto`, an HTTP/2 or HTTP/3 body has the longer of
  this and `keep_alive_timeout` to arrive, and is answered `408` past
  it. Default 30 s, a `t:timeout_ms/0`.
- `tls_handshake_timeout`: bound on the TLS handshake (TLS listeners
  only). The handshake runs in the connection process, not the
  acceptor, so a slow or silent peer never blocks other connections
  from being accepted; one that exceeds the bound is closed and
  reported as a per-connection `{handshake, timeout}` accept error,
  releasing its `max_clients` slot. On a TLS listener that also reads
  the PROXY protocol, the same bound covers the header read that
  precedes the handshake. On HTTP/3 it bounds the QUIC handshake, whose
  connection ends with the close reason
  `{transport, {local, handshake_timeout}}`. Default 5 s, a
  `t:positive_timeout_ms/0`.
- `keep_alive_timeout`: idle timeout between requests on a
  keep-alive conn: on HTTP/1.1 between one request and the next, on
  HTTP/2 how long after its last request ended (or after it opened) a
  connection with no request open is closed with a GOAWAY, whatever
  else the client sends meanwhile (gRPC's `max_connection_idle`), and
  how long one with a handler still at work (or a request waiting for
  its slot in `queue` overload mode) may stay quiet before it is
  checked with a PING (at least 1 s, so a client has time to send its
  first request and to answer the PING), and on HTTP/3 the QUIC idle
  timeout the server offers (at least 1 s; the connection uses the smaller of it and the
  client's, and closes once it passes with nothing received; a client
  waiting on a response keeps it open, as RFC 9114 §5.1 expects of it,
  while the server does not). Default 60 s, a `t:timeout_ms/0`.
- `num_acceptors`: size of the acceptor pool. Default: one per online
  scheduler, at most 10. Acceptors on the same listen socket contend for
  it (with one socket, all of them do), so more acceptors than
  schedulers only adds contention: on one or two schedulers, matching
  them accepts more connections a second than 10 does, with lower tail
  latency. With many more, a burst of new connections also keeps the ones
  already served waiting for longer (see `accept_priority`). On a TLS
  listener more acceptors do not take a burst of new connections in
  faster either: each one's handshake costs server CPU (far less with an
  ECDSA P-256 certificate, see `tls`), and OTP starts every TLS
  connection of the node through one supervisor, so they only wait there.
- `num_listen_sockets`: how many listen sockets the TCP side binds to
  its port, `auto` (the default) or a positive integer. The sockets
  share the port, the kernel spreads new connections over them, and
  each socket has acceptors of its own, so taking connections in does
  not queue on one socket. `auto` binds one for every six schedulers
  online, at least one and at most one per acceptor. In a flood of new
  connections each socket can keep a scheduler busy, so more sockets take
  in more connections a second, but the clients already connected wait
  longer. Set a higher number when clients wait to be accepted
  (`waiting_clients` in `info/1`) while the server has CPU to spare, and
  `1` when the connected clients matter most, or to save CPU on a quiet
  server. Sharing needs a kernel that spreads a port's
  connections over its sockets: Linux (`SO_REUSEPORT`; with the `socket`
  backend only from OTP 29), and FreeBSD with the default `inet` backend
  (`SO_REUSEPORT_LB`). Elsewhere, and for a Unix domain socket, the
  listener binds one socket whatever the value. It also needs to be the
  only server on the port, which the listener checks at start: see
  `reuseport`, which FreeBSD needs for more than one socket.
  A TLS listener without `proxy_protocol` binds one under `auto`: OTP
  keeps what a returning client needs to resume its session per listen
  socket, so with several sockets it mostly reaches another one and makes a
  full handshake. Give a TLS listener a count only when that does not
  matter. Every socket gets at
  least one acceptor, so a count above `num_acceptors` raises the
  acceptor count to it, and `socket_backlog` applies to each socket.
  Where each socket has one acceptor, an acceptor whose
  scheduler is stuck (in a long NIF, say) can delay the new connections
  that land on its socket. When the listener stops, connections still
  waiting in the kernel queues are dropped, as with one socket. See
  "Listen sockets" in [Resource limits](resource_limits.md).
- `reuseport`: whether other servers may listen on the same port, `false`
  by default: a listener started on a port that another server has fails
  with `{listen_failed, eaddrinuse}`. With several sockets on the port
  (`num_listen_sockets`, or `listeners` of `http3`) the kernel would let a
  server of the same OS user join them, so the listener makes sure at
  start that it is alone, also when both start at the same moment. A port
  in use is tried again for up to a second then, as the other server may
  be stopping. The listener reads which sockets there are from the kernel
  (`/proc/self/net`, on Linux). Where it cannot, it binds one socket per
  transport, or fails to start with
  `{listener_opt_conflict, _, _, needs_reuseport}` when a count was set.
  The check runs at start: a program that sets `SO_REUSEPORT` and binds
  the port later (HAProxy, Envoy, or nginx with `reuseport`, for example)
  still joins. On a shared host, `num_listen_sockets => 1` or a user per
  program keeps it out.
  With `true` nothing is checked, and every server on the port that sets
  it too gets a share of the new connections. That keeps the port served
  through a restart on one host: start the new server, then drain the old
  one. Not with `http3`, whose open connections would lose packets to the
  other server: give the new one a port of its own there. It needs a
  system that can share a port, as listed at `num_listen_sockets`;
  elsewhere, and for a Unix domain socket, the start fails.
- `accept_priority`: `high` (the default) or `normal`. At `high` the
  acceptors run at high process priority, so a new connection is taken
  from the kernel queue promptly even when the server is busy. While the
  listener is turning connections away at `max_clients`, they drop to
  normal priority on their own and return to high once a connection is
  admitted again. On Linux, the listener counts what new plain-TCP
  connections hold beyond an ordinary first request: every 2 MB counted,
  the acceptors yield to the connections they started before they take
  more, and a connection whose socket an acceptor finds holding more than
  8 KB reads its first HTTP/1.1 request head as it starts, so a burst of
  large requests waits in the kernel queue instead of filling buffers the
  server pays for (`accept_turns` in `info/1`). On Linux an acceptor also
  yields after every 128 plain-TCP connections while 64 or more wait in
  its queue, so a burst of new connections does not keep the ones already
  served waiting until all of it is in. When that takes long, because the
  server is busy, it takes new connections for half as long before it
  yields again. `normal` keeps the acceptors at
  normal priority at all times. Only TCP listeners have acceptors; HTTP/3
  is not affected, and on TLS listeners the gain is smaller. See
  "Accepting connections" in [Resource limits](resource_limits.md).
- `max_keep_alive_requests`: the most requests an HTTP/1.1 connection
  serves before roadrunner closes it, or `infinity`. Default `infinity`:
  a connection stays open as long as the client keeps using it, and its
  memory is reclaimed by garbage collection while it lives. Set a number
  to move clients to other servers now and then, for example behind a
  load balancer that only balances new connections. The response that
  reaches it carries `Connection: close`, and requests pipelined after
  it are not served: the close lingers over them for the `http1`
  `linger_timeout`, so the client reads that response instead of losing
  it to a reset. HTTP/2 and HTTP/3 connections have no request count
  limit.
- `max_clients`: concurrent connection cap. Default 16384 (the modern
  Erlang/Elixir HTTP-server norm). A connection counts from the moment
  it is accepted, so on a TLS listener one still in its handshake holds
  a slot too, until its socket is closed: a client still reading the
  last response, or not reading it, counts until it has it or
  `send_timeout` ends the wait. Connections accepted while already at the cap are closed
  immediately without a response. The effective cap is
  `min(max_clients, the OS file-descriptor limit)`. Raise `ulimit -n`
  (and the systemd `LimitNOFILE`) for high concurrency, otherwise the
  acceptors hit `emfile` at the descriptor ceiling and emit
  `listener_accept_error`. Saturation memory scales as
  `max_clients × recv_buffer`, so memory-constrained deployments lower the
  cap or `recv_buffer`. Rejections are observable:
  each one emits `listener_conn_rejected` and increments
  the `rejected` count from `info/1`, so a rising `rejected` is the
  signal that the cap is the binding limit. For HTTP/2 and HTTP/3 it does
  not bound the handlers running at once, which can outlive their
  connection;
  bound it with `max_concurrent_requests` (default `infinity`) if heavy
  multiplexing memory is a concern. This cap and `max_concurrent_requests`
  count for one run of the listener: after `stop/1`, or a crash its
  supervisor restarts it from, the connections still open from that run
  count against it, not against a listener started again under the same
  name. For a hard connection ceiling across a restart, stop it with a
  `drain/2` that returns `{ok, drained}` (with `graceful_drain` on) before
  starting it again.
- `max_concurrent_requests`: cap on concurrent in-flight requests
  (live handler processes) across the whole listener, for the
  multiplexed protocols (HTTP/2 and HTTP/3). Default `infinity` (off).
  `max_clients` bounds connections and `max_concurrent_streams` bounds
  streams per connection, but a handler can outlive its connection, so
  neither they nor their product bounds the handlers running at once; at
  the defaults that product alone
  (`16384 × 100` ≈ 1.6M) exceeds the BEAM process limit (`+P`, default
  1,048,576), so under heavy multiplexing it can exhaust the VM-global
  process table (failing spawns everywhere, not just this listener) on
  top of unbounded handler memory. This caps the handlers directly; set it
  to a finite value when enabling HTTP/2 or HTTP/3 under a high
  `max_clients`. A handler still running when its connection closes
  keeps counting until it ends. A connection that dies without closing
  (killed, or crashed) has its slots reclaimed by `slot_reconciliation`,
  and the handlers it leaves running stop counting then. An HTTP/2
  or HTTP/3 request counts from its headers on, while its body arrives (in
  `queue` mode, once its body is in). Over-limit
  streams
  are refused with `REFUSED_STREAM` (h2) / `H3_REQUEST_REJECTED` (h3),
  which RFC 9113 §8.7 marks safe to retry; each refusal emits
  `request_throttled` and increments the `throttled`
  count from `info/1`. HTTP/1 is unaffected (one request per connection,
  already bounded by `max_clients`), except in `shed` mode below. A
  route's own `max_concurrent_requests` counts on every protocol, HTTP/1
  included (`t:roadrunner_router:route/0`).
- `overload_mode`: what happens to a request that arrives over
  `max_concurrent_requests`. Default `refuse`, which is the behavior
  described above. `{queue, Opts}` instead
  parks it until a slot frees, so handler memory stays bounded without
  shedding the request: latency rises under overload rather than the
  error rate. Parked requests are served first in, first out: while any
  request waits, a new one waits behind it rather than taking a slot
  that frees first. A request still waiting after `Ms` is refused exactly
  as `refuse` would, and one arriving when `N` are already parked is
  refused immediately, so overload still sheds rather than queueing
  without bound. Requires a finite `max_concurrent_requests`: there is
  nothing to queue behind otherwise, and asking for it without one is a
  configuration error.

  `Opts` takes `max_queued` and `timeout`, and both are derived when
  absent, so `{queue, #{}}` needs no tuning. `timeout` follows
  `request_timeout`, since a request already carries that deadline and
  waiting past it only produces a response nobody is left to read.
  `max_queued` follows the ceiling, so at most as many requests wait as
  run.

  Worth setting when a per-connection `max_concurrent_streams` is the
  only thing keeping handler memory down, because that ties concurrency
  to connection count: 64 connections with a window of 4 can never have
  more than 256 handlers running, however much budget is left. A
  listener-wide ceiling spends the budget you configured instead.
  Measured on 64 h2c connections against a cheap route, moving from a
  window of 4 to a window of 64 with a queued ceiling of 4096 took
  252,259 to 397,747 resp/s with no refusals and concurrency still
  bounded.

  `{shed, Opts}` answers a request over the ceiling with `503 Service
  Unavailable` and a `Retry-After` header (RFC 9110 §15.6.4, §10.2.3)
  instead of refusing its stream, so clients wait and come back rather
  than retrying at once. `REFUSED_STREAM` and `H3_REQUEST_REJECTED`
  invite an immediate retry (RFC 9113 §8.7), which suits a proxy that
  can send the request to another backend; a 503 with `Retry-After`
  is the signal for clients talking to this server directly. `Opts`
  takes `retry_after`, the seconds to send, default `1`. The 503 goes
  out before any handler runs and carries no body. In this mode HTTP/1
  requests count against the ceiling too, so it is one in-flight budget
  across every protocol: an HTTP/1 request over it gets the 503 with
  `connection: close`, before any of its body is read (the close lingers
  over a body the client may still be sending). A shed request is
  counted like a refused one: it emits `request_throttled` and
  increments the `throttled` count from `info/1`. A loop or stream
  response holds its slot until it ends, on every protocol. An HTTP/1
  WebSocket upgrade holds it only until the `101` is out: the session
  after it is a connection, which `max_clients` bounds. Requires a
  finite `max_concurrent_requests`.

  Shedding applies to the request ceiling only. A connection over
  `max_clients` is still closed without a response: answering it would
  mean a process, and on TLS a full handshake, for a client the server is
  turning away, which is the work the cap is there to stop. Set
  `max_concurrent_requests` below what `max_clients` allows, and the
  ceiling becomes the soft limit that sheds while `max_clients` stays the
  hard one.
- `max_lingering`: cap on connections lingering at once across the
  listener, a `t:positive_limit/0`. Default 256. A response
  that closes the connection before the request was read to its end
  (a 413, a 431, an HTTP/2 GOAWAY), and the end of a WebSocket session,
  is followed by a linger: the
  connection reads and drops what the client still sends for the
  protocol's `linger_timeout`, so the client reads the response rather
  than risk losing it to a reset. Each lingering connection holds its
  process, its socket buffers and the bytes the client pushes, so a
  flood of oversized requests would otherwise keep every connection
  lingering. Over the cap, the connection closes at once; the response
  may then be lost to a reset, which is what the client gets without
  lingering. On HTTP/1.1, a close after a request read to its end
  lingers only over requests the client may have pipelined: at
  `max_keep_alive_requests`, or when a handler's response closes the
  connection with pipelined bytes in hand. HTTP/2 lingers after every
  GOAWAY, and a WebSocket connection after its session ends.
  A well-behaved client closes within a round trip, so the cap binds only
  under a flood of refusals, or when more connections than the cap are
  closing at once, as when many WebSocket sessions end together. The
  default is a fixed count, whatever `max_clients` is, since a lingering
  connection whose client keeps sending holds about 150 KB, mostly its
  kernel receive buffer (128 KB at Linux's default): a fixed count bounds
  lingering memory, and 256 is far more than the refused requests of one
  `linger_timeout` under normal traffic. A listener with many WebSocket
  sessions that end together (a deploy, a `drain/2`) can raise it: allow
  for the closes per second times the client round trip, and about
  150 KB of memory for each lingering connection whose client keeps
  sending, more where its receive buffer has grown. Spreading the closes
  over the drain works better than a larger cap
  (`c:roadrunner_ws_handler:handle_drain/2`). Closes that skip their
  linger are counted in `lingers_skipped` from `info/1`. A
  connection killed while it lingers stops counting at the next
  `slot_reconciliation` tick; with the reaper off (`graceful_drain =>
  false`), it counts until the listener restarts.
- `socket_backlog`: TCP listen backlog (kernel SYN/accept queue
  depth) of each listen socket, so the kernel holds up to
  `num_listen_sockets` times this many connections waiting. Default
  1024. Where `num_listen_sockets` is `auto` and the listener is plain
  TCP (or TLS behind the PROXY protocol), the default is 1024 for each
  acceptor, spread over the sockets, so a burst finds as much room on one
  socket as on ten. Raise it for connection bursts (load tests, health-check
  storms); Linux clamps the effective value at `net.core.somaxconn`.
  A value above 65535 counts as 65535 on Erlang's default `inet` socket
  backend, which cannot pass on more.
- `send_timeout`: how long, in milliseconds, a write may wait for a
  client that takes none of it before the connection closes, or
  `infinity` for no limit. Default `60000` (60 s), the default
  `keep_alive_timeout`. It covers every TCP connection, plain or TLS,
  and every protocol on it: a response, a file, a streamed chunk, a
  WebSocket frame. On Linux 5.11 or later (or 5.10.11 / 5.4.93 and
  later in those series) the kernel enforces it (`TCP_USER_TIMEOUT`):
  the wait starts over whenever the client takes more, so a client that
  reads a large response slowly but steadily is not closed, and a
  connection whose client is gone without a word closes once sent data
  has waited this long for its acknowledgement. On older Linux the
  kernel does not close a client that stops reading, so the emulator
  enforces it as well, as it does on other systems and, on every system,
  for a Unix domain socket: on each write, which goes to the socket in
  slices of at most 256 KB, so a client is closed when it takes less
  than about 256 KB in that time. Once one listener needs that, every
  listener of the node writes in such slices; clients get the same
  bytes. A file sent
  with `sendfile` (a static file without TLS) is not covered by the
  emulator, so there a client that stops reading one keeps its
  connection open. On HTTP/3 the listener does what the kernel does on
  TCP: a connection closes once its client has acknowledged nothing of
  what was sent for this long, whatever else it sends, and each
  acknowledgment starts the wait over. A client that reads nothing but
  acknowledges is held to `send_stall_timeout` there (`t:http3_opts/0`).
- `max_unsent_bytes`: the most bytes the kernel queues for a
  connection that it has not sent yet, or `infinity` to leave it to the
  kernel. Default `65536`. A write waits while more than this is queued
  (Linux and macOS `TCP_NOTSENT_LOWAT`; other systems ignore it, and so
  does a Unix domain socket, whose kernel buffer does not grow). A
  client that stops reading holds at most about this much (plus one
  segment) in the server's kernel instead of a send buffer the kernel
  grows to megabytes. Bytes on their way to the client do not count, so
  ordinary sends keep their speed; a `sendfile` of a large file over
  loopback, where the kernel can move gigabytes a second, runs about a
  tenth slower (a sixth at `16384`). Raise it, or set `infinity`, when
  memory per idle reader matters less than that.
- `ip`: local interface to bind. Unset (the default) binds every IPv4
  interface (`0.0.0.0`); set `{0,0,0,0,0,0,0,0}` (`::`) to bind every
  IPv6 interface, or a specific address such as `{127,0,0,1}` to
  restrict the listener to loopback, e.g. a dev/admin/metrics endpoint
  that must not be reachable from the LAN. Applies to every socket the
  listener binds: plain TCP, TLS, and the HTTP/3 UDP socket. It takes
  what `gen_tcp`'s `ip` option takes: an address, `any`, `loopback`, or
  `{local, Path}` to serve HTTP/1.1 or HTTP/2 on a Unix domain socket.
  Its clients have no address, so `roadrunner_req:peer/1` is
  `undefined` there. Such a client is usually a reverse proxy: with
  `real_ip` it is the nearest hop, trusted with `trusted_hops`, and with
  `trusted_proxies` only when the list has a `~"unix:"` entry, so
  `client_ip/1` is the client the header names, and `undefined` when
  there is no such header. The listener's `rate_limit` keys on that
  client, and the requests with none share one bucket, as they do in a
  route's own `rate_limit`. A Unix domain socket has no port, so it needs
  `port => 0`; any other port fails the start with
  `{listener_opt_conflict, port, Port, unix_socket_needs_port_0}`. The
  listener removes the socket's file when it closes its socket (on
  `stop/1`, a drain or a crash), so it can start on the same path again,
  unless another server has taken the path over meanwhile: that file is
  left alone. A file left by an exit that ran no cleanup (the node
  killed, say) must be removed before the path can be bound again. A
  listener with `http3` needs an address, or it fails to start with
  `{listener_opt_conflict, ip, Ip, http3_needs_an_ip_address}`.
- `ipv6_v6only`: with an IPv6 `ip`, `true` serves IPv6 clients only,
  and `false` serves IPv4 clients too, as IPv4-mapped addresses
  (`::ffff:a.b.c.d`). Unset, the operating system decides (on Linux,
  `net.ipv6.bindv6only`, `false` by default). Set it to `true` to run
  an IPv4 listener and an IPv6 listener on the same port: otherwise the
  IPv6 one also claims the port for IPv4 and fails to start with
  `eaddrinuse`. Applies to every socket the listener binds, like `ip`.
  Setting it without an IPv6 `ip` fails the listener's start.
- `recv_buffer`: the most bytes one read takes, default 64 KB. A TLS
  connection reads with a buffer of this size. A plain-TCP connection
  switches to it for good when a large request body comes in (HTTP/1.1)
  or its first request body does (HTTP/2), and a WebSocket session
  grows to it for a large frame. Larger values mean fewer reads for
  large bodies.
- `idle_recv_buffer`: the read buffer a plain-TCP connection starts
  with, default 4 KB: request heads and small bodies arrive in it,
  and it is what the connection holds while it waits for its next
  request or WebSocket message. A connection that receives a request
  head larger than it reads heads with 16 KB from then on, so a client
  sending many cookies does not split every head across reads. The emulator keeps a buffer of this
  size for every connection waiting to read, so it bounds idle memory.
  Values above `recv_buffer` are lowered to it. An idle TLS connection
  holds no read buffer, so TLS listeners do not use it. See the
  `buffer` note in `base_listen_opts/2`.
- `kernel_recv_buffer`: the kernel receive buffer (`SO_RCVBUF`) of
  every TCP connection, in bytes; Linux doubles the value for its own
  bookkeeping. Unset (the default), the operating system sizes it and
  grows it for a client sending faster than the server reads, up to its
  own maximum (`net.ipv4.tcp_rmem` on Linux). That memory lives outside
  the Erlang VM, so it does not show in `erlang:memory/0` but counts
  against a container's limit. A fixed size caps it per connection, at
  the cost of upload speed: a connection receives at most the buffer
  per round trip (64 KB on a 50 ms link is about 1.3 MB/s), and large
  uploads are measurably slower even on a local link. Set it only for
  many connections sending small requests, where memory matters more
  than upload speed. Unlike `recv_buffer`, which sizes the Erlang VM's
  own read buffer, this is the kernel's.
- `min_bytes_per_second`: slow-loris guard on HTTP/1.1 request
  heads and bodies (0 disables). Default 100. After a 1 s grace from a
  request's first byte, the head's bytes so far must average at least
  this. From the first byte of its body on, all bytes of the request must
  average at least this over the time the server spends waiting for more
  of the body, after 1 s of such waiting; the time a handler spends
  before or between its reads does not count. A client that stops
  sending falls below it as time passes and is closed then, before
  `request_timeout`. For the first byte of the body itself a client has
  10 s, or until `request_timeout` when that is sooner, and is answered
  `408` after that. On a
  plain-TCP listener that also serves HTTP/2, a connection whose bytes
  so far are only a prefix of the HTTP/2 preface is held to
  `request_timeout` alone.
- `body_buffering`: `auto` (default; framework reads the full
  body before invoking the handler) or `manual` (handler calls
  `roadrunner_req:read_body/1,2`; a client sending
  `Expect: 100-continue` is asked for its body only when the handler
  first reads it, and one declaring a body over the cap gets its 413
  at once). In manual mode an HTTP/2 or HTTP/3 handler runs as
  soon as the headers are in, and a stream holds at most one
  flow-control window of body past what the handler has read (its
  window, or its QUIC stream credit, is given back as the handler
  reads). On HTTP/3 a request whose trailers wait on QPACK table
  entries can hold a window more. A handler that answers
  without reading the body ends the client's upload
  (`RST_STREAM(NO_ERROR)` on HTTP/2, `STOP_SENDING` on HTTP/3).
- `slot_reconciliation`: `#{interval := Ms}` (default 60000) for the
  periodic reaper that finds the conns killed without their exit path
  in the drain registry, removes them from it and releases the slot of
  each, or `disabled` to turn it off. It also releases, on the same
  tick, the `max_concurrent_requests` slots that conn still
  held, and gives back what a WebSocket session killed while it held
  part of a message held of `ws.max_unfinished_bytes`. A
  `graceful_drain => false` listener keeps no registry to
  look in, so the reaper is off there, and a killed conn's
  request slots and unfinished bytes stay counted until the listener
  restarts; asking for both is a configuration conflict.
- `graceful_drain`: opt out of the per-conn drain registry
  (`true` default; `false` trades the notice `drain/2` and `stop/1`
  send each conn for a little less per-conn work on short-lived
  workloads).
- `log`: what Roadrunner logs, as a map in which each key may be left out. A
  key that is not one of these stops the listener from starting:
  - `query`: `true` puts the query of each request, the part after the `?`,
    into the `logger` metadata of its process as `query`, beside `path`.
    Default `false`. It is meant for development: a query often holds secrets,
    such as the token in a link to reset a password, and a log that prints all
    metadata then has them on every line. A WebSocket session keeps it while it
    lasts, and roadrunner_telemetry adds it to its events. A request without a
    query has no `query` there. See "Logger metadata" in
    `roadrunner_event_handler`.
  - `redact`: `false` logs the reason and the stack trace of a crash with the
    values that stand as `redacted` otherwise, such as one that did not match
    or the arguments of a function without a clause for them. Default `true`.
    It is meant for development: the whole request can stand in the log then,
    with its headers, cookies and body. It is for crashes of handlers, stream
    funs, loops, WebSocket sessions and gRPC methods. The keys and passwords
    of the listener's own options stay hidden in any case, and so does all in
    a crash of an event handler or of a connection itself. See "When a handler
    crashes" in `roadrunner_handler`.
  - `max_crash_size`: about how many bytes the log of one crash takes at most,
    with Erlang's default format. Default 50000. It is often less: a long text
    is cut at about a fifth of it, as each character counts with the most that
    it can take. Where there is no more room, `'...'` stands for the rest, or
    `...` at the end of a text. It is for the same crashes as `redact`; all
    others have the default.
    `infinity` cuts nothing. Then a deeply nested term takes long to print, so
    limit your formatter with both a `depth` and a `chars_limit`, as the depth
    alone does not bound a text:
    `{logger_formatter, #{depth => 100, chars_limit => 10000}}`. While
    `redact` is `true`, at most
    1,000 elements and 20 levels of a value that Erlang put into the reason are
    logged, whatever the size.

  To see all while you develop:
  `log => #{query => true, redact => false, max_crash_size => infinity}`.
- `proxy_protocol`: `true` reads and strips the PROXY protocol header
  (HAProxy v1 / v2) an L4 balancer prepends, so `roadrunner_req:peer/1`
  is the real client. On TLS listeners the header is read before the
  handshake. The whole header must arrive within `request_timeout`
  (`tls_handshake_timeout` on TLS listeners), and on plain TCP keep up
  with `min_bytes_per_second`. TCP only. Default `false`. Enable it only
  behind a balancer that always sends the header, or a direct peer can
  spoof its address.
- `real_ip`: the real client IP behind HTTP reverse proxies, read from
  `X-Forwarded-For` (default) or `Forwarded` (`header => forwarded`).
  Set exactly one trust mode: `trusted_proxies => [CIDR]` (for example
  `[~"10.0.0.0/8"]`; `/0` is refused; `~"unix:"` trusts the clients of a
  Unix domain socket listener) or `trusted_hops => N`. The
  resolved address feeds `roadrunner_req:client_ip/1`, the `rate_limit`
  key, and `client_ip` in logger and telemetry metadata. Use
  `trusted_hops` only when clients can reach the listener through the
  proxies alone.
- `rate_limit`: per-client request-rate guard:
  `#{rate := N, period => Seconds, burst => N, sweep_interval => Ms}`
  (`period` default 1, `burst` default `rate`, `sweep_interval` default
  10000). A client over the rate gets `429 Too Many Requests` with
  `Retry-After` before the handler runs. Keyed on the real client IP;
  an IPv6 client is keyed by its /64. On a Unix domain socket the
  requests with no client address share one bucket. A route can add its
  own rate on top (`roadrunner_router:rate_limit()`).
- `hibernate_after`: when set, idle conns hibernate after this
  many milliseconds of main-loop idle time, which sweeps and shrinks
  the conn's heap. A `t:wait_ms/0`, `infinity` (the default) for
  never; `0` is refused rather than read as off. Pairs
  with `handler_spawn` below for a pool of mostly-idle connections;
  waking a hibernated conn is charged to the request that wakes it. An
  HTTP/3 connection hibernates both of its processes, the QUIC one
  included. It covers roadrunner's own processes only; on TLS, see `tls`
  for the processes `ssl` runs per connection.
- `handler_spawn`: spawn config for every handler-running process (the
  connection process and HTTP/2/3 stream workers) as a nested map with
  `opts` (`spawn_opt` / `proc_lib` options, default
  `[{fullsweep_after, 0}]`). `opts` merges over the defaults per option key, so
  setting one option keeps the rest; asking for a heap hint does not
  silently change the GC policy.

  The default makes every collection a full sweep, so a connection that
  served a burst and went quiet holds far less heap than under the
  emulator's generational policy. That matters most for a pool of
  mostly-idle keep-alive connections, and it costs some throughput on
  handlers that allocate heavily. To take the emulator's generational
  policy instead, name `fullsweep_after` yourself (an empty list will
  not do, since `opts` merges): `[{fullsweep_after, 65535}]` for the
  emulator's usual value, or
  `[{fullsweep_after, element(2, erlang:system_info(fullsweep_after))}]`
  to follow whatever this node is set to, which `ERL_FULLSWEEP_AFTER` can
  move. Pair it with `hibernate_after` unless every connection stays
  busy, since idle connections otherwise keep their grown heaps. The
  intermediate values measured (5, 10 and 20) bought no middle ground.
  The measurements behind all of this are in
  [Resource limits](resource_limits.md).

  `heap_floor` is the connection's heap floor: `false` turns it off,
  and `#{max => Words}` sets the most heap, in words, a connection
  keeps between requests. Under full sweeps a connection's heap starts small,
  so every request grows it again over several collections; after each
  request, the connection instead keeps the heap that request needed,
  up to `max`, as its `min_heap_size`, and the next request
  starts at that size. A handler that builds a sizeable response then
  collects a few times per request instead of several, which cost
  connections serving such handlers about a fifth of their CPU. Once a
  connection has served a request its floor is at least 2586 words
  (about 20 KB, or `max` when lower), so a handler that allocates
  little does not collect on almost every request. Every 16 requests
  the floor drops back to that and is learned again, so a connection
  whose requests got smaller gives the larger heap back; before the
  connection hibernates, runs a WebSocket session or starts a `stream`
  or `loop` response (or a stream from a `{send, ...}` fun), which can
  hold the connection for long, it drops to `min_heap_size` (or the
  emulator's default). A connection between
  requests collects nothing while it waits, so it keeps the heap its last
  request left: the same as without the floor after larger requests, and
  the least floor's 20 KB after small ones. HTTP/2 and HTTP/3 run each
  request in a stream worker of its own, so there the connection keeps
  the floor and starts each worker at it: a worker that collected while
  it built its response raises the floor by half, up to `max`, and every
  16th stream starts at half the floor and lowers it to that if it did
  not collect. A streamed or file response teaches the floor only what
  happened before its body started. The process of an HTTP/2 connection
  and the two of an HTTP/3 connection work on a larger heap themselves while
  it is busy: from 21 KB for HTTP/2, 54 KB for QUIC and 13 KB for HTTP/3,
  more the more they do, up to `max`, or 230, 950 and 88 KB if that is less.
  A larger `max` saves CPU on a server that sends many large responses at
  once on few HTTP/3 connections. A connection is busy from 64 messages
  within a second on, about 25 small requests, and gives that heap back
  after the first second with fewer.
  With a `max_heap_size` set, in `opts`
  or as the emulator's default, the floor is off for every protocol,
  since a raised `min_heap_size` can make a collection reach the limit.
  A WebSocket session learns its floor from its `handle_info/2` calls,
  where a server push is built, relearns every 16 of them while raised
  and drops it before it hibernates; `ws.heap_floor` tunes it for
  sessions. Default `#{max => 46422}` (about 360 KB).
- `protocols`: list of `t:protocol_entry/0`. Default `[http1]`.
  On TLS this drives `alpn_preferred_protocols` automatically. On
  plain TCP, `[http1, http2]` serves HTTP/1.1 and prior-knowledge
  HTTP/2 on the one port.
- `tls`: `[ssl:tls_server_option()]` for HTTPS. Absent for plain
  HTTP. The listener starts the `ssl` application when it is set, so
  a release that serves TLS must include `ssl`; without it the start
  fails with `{cannot_start_ssl, Reason}`. Roadrunner's errors about
  these options say `redacted` where a key or a password could stand.
  Prefer an ECDSA P-256 certificate: every new TLS or QUIC connection
  signs with the certificate's key, and an ECDSA P-256 signature costs
  about 25 times less CPU than an RSA-2048 one (around 30 µs against 800
  µs). In a connection-churn test that let the server accept 1.7 times
  more new HTTP/2 connections per second, with 44% less CPU per
  connection. All current browsers support it. To make a self-signed one
  for testing:
  `openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 365 -keyout key.pem -out cert.pem -subj /CN=localhost`.
  `versions` defaults to TLS 1.3 and 1.2; `{versions, ['tlsv1.3']}`
  allows TLS 1.3 alone. HTTP/3 needs TLS 1.3 among them.
  Give CA certificates (for client authentication or to complete the
  certificate chain) as a file (`cacertfile`) rather than as DER
  (`cacerts`): `ssl` decodes DER `cacerts` again for every connection
  and keeps the decoded copy in it, about 12 KB per connection for two
  small certificates and close to 1 MB for the 121-certificate OS
  bundle, while a file is decoded once and shared.
  A file that changes is read again without a restart: `ssl` looks for
  that every two minutes, by the file's modification time, and uses it
  for new connections from then on. HTTP/3 reads the certificate and the
  key only when the listener starts.
  With required client certificates, a client whose certificate has
  expired or was revoked can go on with a TLS 1.2 session it already has.
  Set `{reuse_sessions, false}`, or allow only TLS 1.3, if that matters to
  you: TLS 1.3 goes on with a session only where `session_tickets` is set,
  which it is not by default. There `roadrunner_req:peercert/1` finds no
  certificate on a connection that goes on with one, unless the tickets are
  of a `_with_cert` kind.
  `max_handshake_size` limits how long one handshake message of a client
  may be. It defaults to 16 KB here, and to 64 KB on a listener that may
  ask a client for its certificate (`{verify, verify_peer}`, also in
  `sni_hosts`, or a `sni_fun`), where `ssl` alone would take 256 KB. Set it
  in `tls` for clients with a longer certificate chain.
  Each TLS connection also runs in processes of `ssl`'s own, which hold
  about two thirds of what an idle TLS connection costs and which
  `hibernate_after` above does not reach. To hibernate them as well,
  add `{hibernate_after, Ms}` to `tls`. On idle HTTP/1.1 connections
  that cut the memory of an idle connection about in half (about 45 KB
  to 22 KB), but every request that wakes them costs more server CPU:
  about twice as much when each request woke a hibernated connection
  (about 53 µs to 114 µs). It applies to every connection on the
  listener, WebSocket sessions included, whatever `ws.hibernate_after`
  says. Use it for listeners with many long-idle connections, and set
  it well above the usual gap between requests.

The inline source comments next to each field carry the deeper
ops-tuning rationale.
""".
-type opts() :: #{
    port := inet:port_number(),
    routes =>
        module()
        | {module(), term()}
        | #{
            handler := module(),
            state => term(),
            middlewares => roadrunner_middleware:middlewares(),
            fresh_process => boolean()
        }
        | roadrunner_router:routes(),
    middlewares => roadrunner_middleware:middlewares(),
    max_content_length => non_neg_integer(),
    ws => ws_opts(),
    request_timeout => timeout_ms(),
    tls_handshake_timeout => positive_timeout_ms(),
    keep_alive_timeout => timeout_ms(),
    num_acceptors => pos_integer(),
    num_listen_sockets => auto | pos_integer(),
    reuseport => boolean(),
    accept_priority => high | normal,
    max_keep_alive_requests => request_cap(),
    max_clients => pos_integer(),
    max_concurrent_requests => request_cap(),
    max_lingering => positive_limit(),
    overload_mode =>
        refuse
        | {queue, #{max_queued => pos_integer(), timeout => pos_integer()}}
        | {shed, #{retry_after => pos_integer()}},
    socket_backlog => pos_integer(),
    send_timeout => positive_limit_or_infinity(),
    max_unsent_bytes => positive_limit_or_infinity(),
    %% Local interface to bind. Unset means every IPv4 interface
    %% (`0.0.0.0`). Set to `{127,0,0,1}` to restrict the listener to
    %% loopback, or `{local, Path}` for a Unix domain socket.
    ip => inet:socket_address(),
    %% With an IPv6 `ip`, whether its sockets serve IPv6 clients only.
    %% Unset, the operating system decides.
    ipv6_v6only => boolean(),
    recv_buffer => pos_integer(),
    idle_recv_buffer => pos_integer(),
    kernel_recv_buffer => positive_limit(),
    min_bytes_per_second => non_neg_integer(),
    body_buffering => body_buffering(),
    slot_reconciliation => disabled | #{interval := pos_integer()},
    %% Opt out of the per-conn drain registry. Default `true`
    %% (current behavior). Set to `false` for short-lived h1-only
    %% workloads (REST APIs, health-check probes, CLI clients) where
    %% conns finish on their own faster than any drain notification
    %% could fire. Trades graceful drain notification for ~10% lower
    %% per-conn overhead. Long-lived conns (loop handlers, SSE,
    %% WebSocket) still rely on this — keep `true` if your handlers
    %% have those.
    graceful_drain => boolean(),
    %% `query` puts each request's query into its `logger` metadata. For
    %% development: links carry secrets there.
    %% `redact => false` logs a crash of the user's code with the values that
    %% Erlang put into it. `max_crash_size` is about how many bytes the log of
    %% one takes at most.
    log => #{
        query => boolean(),
        redact => boolean(),
        max_crash_size => positive_limit_or_infinity()
    },
    %% Opt in to the PROXY protocol (HAProxy v1 text / v2 binary). When `true`,
    %% the connection reads and strips the header an L4 balancer prepends before
    %% the first byte, so `roadrunner_req:peer/1` is the real client. On a TLS
    %% listener the header is read from the plain socket before the TLS
    %% handshake: the listener accepts plain TCP and upgrades each connection
    %% once the header is in. TCP-only: rejected on an HTTP/3-only listener.
    %% A connection whose header is missing or malformed is closed and
    %% reported as `listener_accept_error` with a
    %% `{proxy_protocol, Reason}` reason. Trust it only behind a balancer
    %% that always prepends the header (otherwise a direct peer can spoof its
    %% IP).
    proxy_protocol => boolean(),
    %% Opt in to the real client IP behind HTTP reverse proxies (load
    %% balancers, CDNs, ingress controllers) that pass it in a forwarding
    %% header. Exactly one trust mode: `trusted_proxies` lists the proxies'
    %% addresses as CIDR binaries (`~"10.0.0.0/8"`, `~"2001:db8::/32"`, or a
    %% bare address for one host; `/0`, or `::ffff:0.0.0.0/96` for all of
    %% IPv4, is refused, as it would trust hops a client writes; `~"unix:"`
    %% trusts the clients of a listener on a Unix domain socket), or
    %% `trusted_hops => N` trusts the `N` nearest hops
    %% whatever their address, for platforms that don't publish their proxy
    %% addresses. `header` reads `x_forwarded_for` (the default) or
    %% `forwarded` (RFC 7239). Starting from the socket peer, the chain is read
    %% right to left, trusted hops are skipped, and the first untrusted
    %% address is the client: `roadrunner_req:client_ip/1`, the `rate_limit`
    %% key, and `client_ip` in logger and telemetry metadata. With
    %% `trusted_proxies`, a peer outside them is itself the client, so a
    %% client that bypasses the proxies cannot spoof its address.
    %% `trusted_hops` trusts every peer, so use it only when the listener is
    %% reachable through the proxies alone: a client connecting directly would
    %% choose its own address. With `proxy_protocol`, the address the PROXY
    %% header reports is the first hop.
    real_ip => #{
        trusted_proxies => [binary()],
        trusted_hops => pos_integer(),
        header => x_forwarded_for | forwarded
    },
    %% Opt in to a per-peer request-rate guard keyed on the client IP. A map
    %% `#{rate := pos_integer()}` (requests allowed per `period`, required) with
    %% optional `period` (window in seconds, default 1, so `rate` is per-second
    %% unless set), `burst` (bucket capacity in requests, default = `rate`),
    %% and `sweep_interval` (ms between passes that drop the buckets full
    %% again, default 10000; a bucket still refilling is kept, so a peer cannot
    %% reset its limit by waiting). A peer exceeding the rate gets `429 Too
    %% Many Requests` + `Retry-After` before the handler runs. Keyed on the real
    %% client IP, so accurate behind a balancer when `proxy_protocol` is set;
    %% an IPv6 client is keyed by its /64, as a host can use any address in
    %% the /64 it is given.
    %% The per-IP bucket is lock-free (last-write-wins), so concurrent
    %% connections from one IP can momentarily admit up to that many requests
    %% past `burst`; it bounds the sustained per-source rate, not exact
    %% simultaneity. A route can add a rate of its own on top
    %% (`roadrunner_router:rate_limit()`).
    rate_limit => #{
        rate := pos_integer(),
        period => pos_integer(),
        burst => pos_integer(),
        sweep_interval => pos_integer()
    },
    %% When set, the per-connection process auto-hibernates after
    %% `Ms` milliseconds of idle main-loop time. Most useful for
    %% long-lived keep-alive HTTP/1.1 connections that mostly sit
    %% idle between requests — drops process heap to ~1KB during
    %% the wait. Setting this routes `roadrunner_conn_loop`'s recv
    %% through the active-mode `recv_active/3` path so the
    %% receive's `after` clause has a window to call
    %% `erlang:hibernate/3`.
    hibernate_after => wait_ms(),
    %% Spawn config for every handler-running process — the connection process
    %% and the HTTP/2/3 stream workers. `opts` is a passthrough to `spawn_opt`
    %% (default `[{fullsweep_after, 0}]`): the default reclaims the
    %% per-connection heap that grows building a response (e.g. a JSON
    %% encoder's transient iolist) instead of hoarding it as old-gen garbage
    %% across keep-alive requests — at high connection counts the difference
    %% between hundreds of MB and a few GB of resident memory. Pass
    %% `{fullsweep_after, 65535}` to restore the BEAM default, paired with
    %% `hibernate_after` for pools of mostly-idle conns. Also useful
    %% here: `{max_heap_size, _}` (OOM/DoS cap), `{message_queue_data,
    %% off_heap}`, `{min_bin_vheap_size, _}`. `link`/`monitor` are rejected —
    %% roadrunner owns process linkage.
    handler_spawn => #{
        opts => [proc_lib:start_spawn_option()],
        heap_floor => false | #{max => pos_integer()}
    },
    %% Protocols this listener accepts. Each entry is either a bare
    %% atom (`http1` / `http2`) or a `{Proto, Opts}` tuple carrying
    %% protocol-specific tuning. Bare atom means "default opts".
    %% Default `[http1]`.
    %%
    %% On TLS listeners the list drives `alpn_preferred_protocols`
    %% automatically (`http1` → `~"http/1.1"`, `http2` → `~"h2"`),
    %% `h2` first whatever the order, so a client that speaks HTTP/2
    %% gets it. An explicit `alpn_preferred_protocols` inside `tls`
    %% overrides the derivation.
    %%
    %% On plain TCP, `[http1]` serves HTTP/1.1 only; `[http2]` serves
    %% h2c prior-knowledge (client sends the h2 connection preface
    %% `PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n` directly, no Upgrade
    %% negotiation). `[http1, http2]` on plain TCP serves both on the
    %% one port: a connection that opens with the preface is HTTP/2,
    %% any other is HTTP/1.1. `Upgrade: h2c` is not offered (RFC 9113
    %% deprecates it); a request carrying it is served as HTTP/1.1.
    %%
    %% HTTP/1 tunables live under the `http1` tuple's opts map (see
    %% `t:http1_opts/0`): `max_request_line`, `max_header_line`,
    %% `max_header_block`, `max_header_count` — the inbound request-size
    %% caps. An empty map keeps the defaults.
    %%
    %% HTTP/2 tunables live under the `http2` tuple's opts map:
    %%
    %% - `conn_window` — connection-level receive window peak (bytes,
    %%   `t:positive_limit/0`). Default `2^31-1`, the largest allowed, sent as
    %%   an early `WINDOW_UPDATE(0, peak - 65535)` after the server
    %%   SETTINGS (RFC 9113 §6.9.2 starts it at `65535`).
    %% - `stream_window` — the peak a stream's receive window grows to
    %%   (bytes, `t:positive_limit/0`). Default `16777216` (16 MB). Every stream
    %%   opens at the RFC `65535` and grows with its first refill once
    %%   its DATA is taken. An upload runs at most one window per round
    %%   trip. Setting above `conn_window` is allowed but not useful —
    %%   the conn-level peak is the binding constraint.
    %% - `window_refill_threshold` — refill trigger (bytes,
    %%   `pos_integer`). When a window drops below this, the conn
    %%   refills it back to its peak. Unset (the default), each window
    %%   refills below half its own peak.
    %% - `max_concurrent_streams` — cap on concurrent client-initiated
    %%   streams per connection (`pos_integer`), advertised in our
    %%   SETTINGS; HEADERS that would exceed it get
    %%   RST_STREAM(REFUSED_STREAM). Default `100`.
    %% - `max_header_block` — cumulative HEADERS+CONTINUATION block cap
    %%   (`pos_integer`); an over-cap request gets `431`, and a block over
    %%   the larger of this and `max_header_list_size` closes the conn
    %%   with GOAWAY(ENHANCE_YOUR_CALM). Default `16384`.
    %%
    %% Empty list, unknown protocol atoms, duplicate entries, bad
    %% tuple shape, unknown sub-option keys, or out-of-range sub-
    %% option values are rejected at `init/1`.
    protocols => [protocol_entry(), ...],
    tls => [ssl:tls_server_option()]
}.

%% The listener options as the caller passed them, before the start
%% checks each one against `t:opts/0`.
-type unchecked_opts() :: #{atom() => term()}.

-doc """
One protocol entry in the listener's `protocols` list. Either a
bare atom (`http1` / `http2` / `http3`) for default opts, or a tuple
`{Proto, ProtoOpts}` carrying protocol-specific tuning. HTTP/1 tunables
live under `t:http1_opts/0`, HTTP/2 under `t:http2_opts/0`, and HTTP/3
under `t:http3_opts/0`.

On TLS the list drives `alpn_preferred_protocols` for the TCP
protocols, `h2` before `http/1.1` whatever their order here, so a
client that speaks HTTP/2 gets it. An explicit
`alpn_preferred_protocols` in `tls` sets another preference, and is taken as
written: with `h2` in it a client may choose HTTP/2 although `http2` is not
listed here. On plain TCP, `[http2]` means prior-knowledge h2c (client
sends the h2 preface directly), and `[http1, http2]` serves both on
one port: a connection that opens with the HTTP/2 connection preface
(RFC 9113 §3.4) is HTTP/2, any other is HTTP/1.1. `Upgrade: h2c` is not
offered, as RFC 9113 deprecates it; a request carrying it is served as
HTTP/1.1.

HTTP/1.1 is served only where `http1` is listed. On another listener a
client that sends an HTTP/1.x request gets a `505` in HTTP/1.1 that says so,
and over TLS one that offers only other protocols with ALPN is refused in
the handshake (`no_application_protocol`). A TLS client that offers none may
still speak HTTP/2 there, told by the connection preface.

`http3` runs HTTP/3 over QUIC on the UDP port of the same number, and
requires `tls` (QUIC mandates TLS 1.3) — listing it without `tls`, or
with `versions` in `tls` that leave TLS 1.3 out, is rejected at
`init/1`. It co-listens with the TCP protocols: e.g.
`[http1, http2, http3]` serves h1/h2 over TCP and h3 over UDP on the
same port. The QUIC handshake advertises the `h3` ALPN itself, so
`http3` does not appear in the TCP `alpn_preferred_protocols`.

HTTP/3 takes only the certificate and key from `tls`, with the key's
`password`. The key can be RSA, RSA-PSS, P-256, P-384, P-521, Ed25519 or
Ed448. With another kind, such as secp256k1, a listener with `http3` does not
start. Of several `certs_keys` HTTP/3 serves the first with one of these.

A certificate that is renewed on disk needs no restart. Write both files anew: within two
minutes new connections get the new certificate, and those that are open go on with the one
they began with. For HTTP/1.1 and HTTP/2 `ssl` sees to that. If HTTP/3 can't use the new
files, it keeps the old certificate and says so in the log.

All of this goes for the files named in `tls` itself, also in `certs_keys`. HTTP/3 doesn't look
into `sni_hosts` and never calls a `sni_fun`, so it doesn't see what is renewed only there.
And one given as bytes, with `cert` and `key`, stays until the listener is started again,
over every protocol.

HTTP/3 asks no client for a certificate. So `http3` is refused on a
listener that requires one, which `{verify, verify_peer}` does in `tls` or
in one of its `sni_hosts`: serve HTTP/3 on a listener of its own there. With
`{fail_if_no_peer_cert, false}` as well, a client may send no
certificate, and HTTP/3 requests get `{error, no_peercert}` from
`roadrunner_req:peercert/1`, as those of any client that sent none. What
a `sni_fun` returns is not known at the start and is not checked: HTTP/3
never calls it, so do not require certificates there.
""".
-type protocol_entry() ::
    protocol() | {http1, http1_opts()} | {http2, http2_opts()} | {http3, http3_opts()}.

-doc "A protocol a listener serves, as `t:protocol_entry/0` names it.".
-type protocol() :: http1 | http2 | http3.

-doc """
HTTP/1.1 listener tunables (under `{http1, ThisMap}` in `protocols`).

The four `max_*` keys cap inbound request sizes; oversized input is
rejected before the handler runs (414 for the request line, 431 for
headers). Raise them for clients that send large headers (long JWTs /
cookies / tracing metadata); lower them to tighten the attack surface.

- `max_request_line` — request-line byte cap (method + target +
  version). Over-cap → `414 URI Too Long`. Default `8192`.
- `max_header_line` — per-header-line byte cap. Over-cap → `431`.
  Default `8192`.
- `max_header_block` — cumulative header-block byte cap. Over-cap →
  `431`. Default `10240`.
- `max_header_count` — maximum number of header lines. Over-cap →
  `431`. Default `100`.
- `linger_timeout` — after a response that closes the connection before
  the request was read to its end (a 413 over the body cap, a 431, a
  handler answering without reading its body, the response that reaches
  `max_keep_alive_requests` while the client may have pipelined more, a
  handler's `Connection: close` with a pipelined request already
  received), and after a WebSocket session ends, where the client may
  still be sending frames,
  how long in milliseconds
  the connection keeps reading and dropping what the client still sends
  before it closes. Closing with unread input makes the kernel reset the
  connection, which can wipe the response before the client reads it
  (RFC 9112 §9.6); lingering lets it through. It ends as soon as the
  client closes. `0` closes at once. Default `1000`.
- `active` — how a connection reads its socket: `once` or an integer in
  `1..32767`. With `N`, the socket delivers up to `N` reads before the
  connection asks for more, which saves a socket call per request (on
  TLS each one is a call into the TLS connection process). With `once`,
  it asks before every request. Unset, it is `16` on TLS and `once` on
  plain TCP, where `N` measured no faster. With `N`, the socket stays
  armed while a handler runs, so a handler's mailbox can hold the
  connection's own socket messages (the next pipelined request, a
  close); a handler that receives only what it waits for, as
  `gen_server:call/2` does, never sees them. A handler must not empty its
  mailbox (`receive _ -> ... end` in a loop): that throws away bytes of
  the client's, and what comes after them is read as if it were the start
  of a request. With `once` there are none to lose. Stream, loop and
  WebSocket responses get a passive socket, as with `once`.
""".
-type http1_opts() :: #{
    max_request_line => positive_limit(),
    max_header_line => positive_limit(),
    max_header_block => positive_limit(),
    max_header_count => positive_limit(),
    linger_timeout => limit(),
    active => active()
}.

-doc """
HTTP/2 listener tunables (under `{http2, ThisMap}` in `protocols`).

- `conn_window` — connection-level receive window peak in bytes
  (`t:positive_limit/0`). Default `2^31-1`, the largest allowed, sent as an
  early `WINDOW_UPDATE(0, peak - 65535)` after the server SETTINGS
  (RFC 9113 §6.9.2 starts it at `65535`). Its credit is returned as
  DATA arrives, so it bounds no memory.
- `stream_window` — the peak a stream's receive window grows to, in
  bytes (`t:positive_limit/0`). Default `16777216` (16 MB). Every stream
  opens at the RFC's `65535`, so a stream refused or rejected before
  its body is read can draw at most that much; its window grows to
  the peak with its first refill, once its DATA is taken. An upload
  sends at most one window per round trip, so this bounds its rate:
  16 MB allows about 160 MB/s over a 100 ms round trip, where the
  RFC's `65535` allows about 0.6 MB/s. A buffered body's credit is
  returned as it arrives, so the window bounds the rate, not the
  memory a body takes (`max_content_length` does). With manual body
  reading a stream holds at most its window until the handler reads
  it, up to `stream_window × max_concurrent_streams` per connection:
  lower `stream_window` if handlers read slowly and memory matters.
  Setting above `conn_window` is allowed but not useful — the
  conn-level peak is the binding constraint.
- `window_refill_threshold` — refill trigger in bytes. When a
  window drops below this, the conn refills it back to its peak.
  Unset (the default), each window refills once it drops below
  half its own peak.
- `max_concurrent_streams` — cap on concurrent client-initiated
  streams per connection, advertised via
  `SETTINGS_MAX_CONCURRENT_STREAMS`. HEADERS that would exceed it
  get `RST_STREAM(REFUSED_STREAM)`. A stream the client resets before
  its response is complete still counts while its handler runs, and a
  client that keeps opening streams while such handlers alone fill the
  limit gets `GOAWAY(ENHANCE_YOUR_CALM)` (the HTTP/2 rapid reset
  attack). The limit applies to new streams once the client
  acknowledges our SETTINGS: streams it opens before then, as in a burst
  sent with its preface, are held to 100 when the limit is lower (RFC
  9113 §6.5.2), and those over the limit wait their turn instead of all
  running, so at most the limit run at once while any wait (a handler
  still finishing after its response may briefly go past it, as at any
  time). A stream whose response waits for the client's flow-control
  window keeps its turn until the response is out or the stream is
  reset. Default `100`.
- `max_header_block` — cumulative cap on a request's assembled
  HEADERS+CONTINUATION block; an over-cap request gets `431` +
  `RST_STREAM(NO_ERROR)` and the connection serves on. A block over the
  larger of this and `max_header_list_size` is not read to its end (the
  CONTINUATION-flood guard): the connection is closed with
  `GOAWAY(ENHANCE_YOUR_CALM)`. A client that keeps to the advertised
  `max_header_list_size` and encodes its headers as usual stays under
  it. Default `16384`. This is the h2 counterpart to the `{http1, ...}`
  `max_header_block` opt, but the two are independent and default
  differently (h1 `10240`, h2 `16384`).
- `max_header_list_size` — cap on the *decoded* (uncompressed)
  header-list size (RFC 7541 §4.1: sum of name + value + 32 per
  field), advertised via `SETTINGS_MAX_HEADER_LIST_SIZE`; an
  over-cap request gets `431` + `RST_STREAM(NO_ERROR)`. Bounds a
  different unit than `max_header_block` (which caps the compressed
  block). Defaults to `2 * max_header_block`, so raising the encoded
  cap lifts this one too unless set explicitly. The other way round,
  response headers are kept within the limit a client sends in its own
  `SETTINGS_MAX_HEADER_LIST_SIZE` (see `t:roadrunner_handler:response/0`).
- `active`: how the connection reads its socket: `once` or an integer
  in `1..32767`. With `N`, the socket delivers up to `N` reads before
  the connection asks for more, which saves a socket call per read (on
  TLS each one is a call into the TLS connection process). With `once`,
  it asks after every read. A connection can hold up to `N` unread
  reads in its mailbox (each up to `recv_buffer` bytes on plain TCP),
  so a lower `N` bounds that memory more tightly. Default `16`. Change
  it only if you measure a reason to.
- `ping_policy`: how often a client may send PING, as gRPC servers
  enforce it (grpc-go's `EnforcementPolicy`), or `false` to answer every
  PING. A PING that comes less than `min_time` milliseconds after the
  client's last one is a strike, as is, unless `permit_without_stream`
  is `true`, one less than two hours after it with no request open.
  After `max_strikes` strikes the next one closes the connection with
  `GOAWAY(ENHANCE_YOUR_CALM)` and the debug data `too_many_pings`, which
  gRPC clients take as a sign to ping less. A PING that follows a
  response's HEADERS or DATA is never a strike, so a client that pings
  as it reads (to size its windows) is not closed for it. Keys left out
  take their default: `min_time` `1000` (1 s), `permit_without_stream`
  `true`, `max_strikes` `2`. The default is a PING flood guard that no
  usual client meets: HTTP/2 clients ping on network changes, to check a
  connection before they reuse it, or every few seconds at most. gRPC's
  own servers default to `#{min_time => 300000, permit_without_stream =>
  false}`; see [gRPC keepalive](grpc.md#keepalive).
- `control_frame_policy`: how many frames that serve no request a client
  may send (RFC 9113 §10.5), or `false` for no limit. These are SETTINGS
  (each one answered), WINDOW_UPDATE, PRIORITY, frames of an unknown
  type, DATA frames that carry nothing and do not end their stream,
  PING ACKs the server did not ask for, RST_STREAM or DATA frames on a stream already closed, a request reset
  while no handler runs for it, a request the server refuses or finds
  malformed, and header
  blocks on a stream the server reset. DATA the client sent on a stream
  before it saw the server reset it is not counted, up to the receive
  window the stream had left (each frame charged at least 16 KB), nor is
  a WINDOW_UPDATE that lets out DATA the server was holding back or gives
  back what DATA took from a window. On a stream that has ended every
  WINDOW_UPDATE is counted. A SETTINGS frame that changes the initial window counts more: with up to 100
  open streams once more for each, with more 100 times, or a quarter of their
  number if that is more, up to 500, and never less than once for each stream
  whose window it closes.
  Each HEADERS or
  DATA frame the server sends takes 4 off the count, so a client that
  opens its windows as it reads a response (a WINDOW_UPDATE or two per
  DATA frame) is never closed for it. The first `max` are free; past
  them a client may send `max` per `window` milliseconds, and one more
  within the window closes the connection with
  `GOAWAY(ENHANCE_YOUR_CALM)`. Keys left out take their default: `max`
  `1000`, `window` `10000` (10 s). Clients send a handful of these frames
  as they connect (a browser sends SETTINGS, WINDOW_UPDATE, the ACK of
  the server's SETTINGS, and maybe a few PRIORITY frames) and one or two
  per DATA frame they read, so no usual client comes near it. A flood
  with no response in between is closed at its 2001st frame. PINGs are
  left to `ping_policy`.
- `linger_timeout`: after the GOAWAY that closes the connection (a
  connection error, a flood guard, an idle or drained connection, the end
  of the `connection_age` grace), how
  long in milliseconds the connection keeps reading and dropping what the
  client still sends before it closes. Closing with unread input makes
  the kernel reset the connection, which can wipe the GOAWAY before the
  client reads it; lingering lets it through. It ends as soon as the
  client closes. `0` closes at once. Default `1000`.
- `send_stall_timeout`: how long, in milliseconds, a response may wait
  for the client's flow-control window with nothing sent, or `infinity`
  for no limit. A client opens its window as it reads (RFC 9113 §5.2);
  one that opens none (a `SETTINGS_INITIAL_WINDOW_SIZE` of 0 and no
  WINDOW_UPDATE) leaves the response waiting in the server. A stream
  whose response has waited this long is reset with
  `RST_STREAM(CANCEL)`: the rest of its body is dropped, and its handler,
  if it is still sending, stops as on a client reset. A stream waiting
  for its own window counts from when nothing more was sent on it; one
  waiting for the connection window counts from when no DATA at all went
  out on the connection, so a client reading one stream does not get the
  streams queued behind it reset. Each DATA frame sent starts the wait
  over, so a client that keeps opening its window is not reset for it,
  nor is a stream with nothing to send (an event stream waiting for its
  next event). Default `60000`
  (60 s), the default `keep_alive_timeout`: a client that reads nothing
  of a waiting response for a minute has stopped reading it. Raise it,
  or set `infinity`, for clients that stop reading for longer on purpose
  (a gRPC client that holds a server stream's window shut while it is
  busy).
- `connection_age`: how long a connection may live, as gRPC servers
  bound it (`MaxConnectionAge`), so long-lived clients spread over new
  servers as they come (behind a load balancer, say), or `false` (the
  default) to let it live as long as it is used. `max` is the age in
  milliseconds, drawn for each connection within 10% of it either way
  so the connections opened together do not all close together. At
  that age the connection closes gracefully, as on a drain: a GOAWAY that
  refuses nothing and a PING, then, once the client answers, the GOAWAY
  naming the last request served, after which new requests are refused
  and the connection closes once its requests are done. `grace` bounds
  that wait (`MaxConnectionAgeGrace`): the requests still open then are
  reset with `CANCEL` and the connection closes. It is `infinity` unless
  set, or milliseconds. `max` is required. The connection closes with
  the reason `connection_age`, or `connection_age_grace` when the grace
  ran out.
""".
-type http2_opts() :: #{
    conn_window => positive_limit(),
    stream_window => positive_limit(),
    window_refill_threshold => positive_limit(),
    max_concurrent_streams => positive_limit(),
    max_header_block => positive_limit(),
    max_header_list_size => positive_limit(),
    active => active(),
    ping_policy =>
        false
        | #{
            min_time => positive_timeout_ms(),
            permit_without_stream => boolean(),
            max_strikes => limit()
        },
    control_frame_policy =>
        false | #{max => positive_limit(), window => positive_timeout_ms()},
    send_stall_timeout => wait_ms(),
    linger_timeout => limit(),
    connection_age =>
        false | #{max := positive_timeout_ms(), grace => timeout_ms() | infinity}
}.

-doc """
HTTP/3 listener tunables (under `{http3, ThisMap}` in `protocols`).

- `listeners` — number of reuseport listener processes in the QUIC
  pool (`1..1024`). They bind the same UDP port and share one
  connection registry; the kernel spreads inbound datagrams across
  them, so inbound demux parallelizes across cores. Default 8, enough
  for about 16 cores. On a larger server that runs at its limit, try
  one for two cores: requests and uploads then wait less for the
  listener they fall to. More than that costs each small request a
  little more CPU. The listeners share what may wait for their
  connections (see "HTTP/3 framing limits" in
  [Resource limits](resource_limits.md)). `1` disables pooling (a
  single listener, no `SO_REUSEPORT`). Where a port cannot be shared
  the pool is one listener, whatever the value, and FreeBSD needs the
  listener option `reuseport` for more than one.
- `max_header_block` — cap on the encoded request field section (the
  HEADERS block); over-cap answers `431`. Default `16384`. The h3
  counterpart to the `{http1, ...}` / `{http2, ...}` `max_header_block`
  opts; the three are independent (h1 defaults to `10240`, h2/h3 to
  `16384`).
- `max_streams_bidi` — cap on concurrent client-initiated bidirectional
  (request) streams, advertised to the peer in the QUIC transport
  parameters. Credit for more comes back (`MAX_STREAMS`) as request
  streams close, and a request the client cancels does not close until
  its handler ends. Default `100`, the least RFC 9114 §6.1 says a
  server should allow. The h3 counterpart to the `{http2, ...}`
  `max_concurrent_streams` opt.
- `max_field_section_size` — cap on the *decoded* (uncompressed)
  field-section size (RFC 7541 §4.1: sum of name + value + 32 per field),
  advertised via `SETTINGS_MAX_FIELD_SECTION_SIZE` (so conformant clients
  self-limit, RFC 9114 §4.2.2) and enforced after QPACK decode: an
  over-cap request gets `431`. Bounds a different unit than
  `max_header_block` (which caps the compressed block). Defaults to
  `2 * max_header_block`, so raising the encoded cap lifts this one too
  unless set explicitly. The h3 counterpart to the `{http2, ...}`
  `max_header_list_size` opt. The other way round, response headers
  are kept within the limit a client sends in its own
  `SETTINGS_MAX_FIELD_SECTION_SIZE` (see `t:roadrunner_handler:response/0`).
- `qpack_max_table_capacity`: the most bytes of QPACK dynamic table
  (RFC 9204 §3.2) a client may set up to compress its request headers,
  advertised via `SETTINGS_QPACK_MAX_TABLE_CAPACITY`. Each connection
  holds at most this much table (counted as name + value + 32 per entry,
  §3.2.1). Default `4096`, the HTTP/2 HPACK default; `0` turns the
  dynamic table off. The server's own response headers always use the
  static table.
- `qpack_blocked_streams`: how many request streams of a connection may
  wait for dynamic table entries still on their way (RFC 9204 §2.1.2),
  advertised via `SETTINGS_QPACK_BLOCKED_STREAMS`. Most clients only put
  headers in the dynamic table when this is above `0`. A waiting request
  is read once the entries it needs arrive; it holds no in-flight slot
  until then. Default `16`; `0` allows none, so a client may only use
  entries it knows the server has.
- `send_stall_timeout`: how long, in milliseconds, a response may wait
  for the client's flow-control credit with nothing sent, or
  `infinity` for no limit. A client grants credit as it reads (RFC
  9000 §4.1); one that grants none leaves the response waiting in the
  server, for as long as it keeps the connection open (with a PING now
  and then, say). A stream whose response has waited this long is
  reset with `H3_REQUEST_CANCELLED`: the rest of the response is
  dropped, and its handler, if it is still sending, stops as on a
  client reset. A stream without credit of its own counts from when
  nothing more was sent on it; one that waits for the connection's
  credit counts from when no response data at all went out on the
  connection, so a client reading one stream does not get the streams
  queued behind it reset. Whatever is sent starts the wait over, so a
  client that keeps granting credit is not reset for it, nor is a
  stream with nothing to send (an event stream waiting for its next
  event). Default `60000` (60 s), as on HTTP/2; raise it, or set
  `infinity`, for clients that stop reading for longer on purpose.
- `secret` — a binary of at least 32 random bytes the QUIC keys of the
  listener derive from: the key of the stateless reset tokens (RFC 9000
  §10.3), so a client still talking to a connection the server has lost
  (after a restart, say) is told at once to stop rather than waiting out
  its idle timeout, and the key of the address validation tokens: those
  of a Retry (§8.1.2), and those sent with NEW_TOKEN (§8.1.3), so a client
  coming back within the hour skips the limit on what the server sends
  before its address is validated.
  Every listener of the pool shares it. Keep it as secret as the TLS key.
  Give another server the same secret only if every packet of a
  connection reaches the server holding it: a server sent a packet for a
  connection it does not have answers with a valid reset, so anyone who
  can route packets to it can close connections on the others (RFC 9000
  §10.3.2, §21.11). Unset, a random one is drawn when the listener
  starts, so a restarted listener can neither reset the connections of
  the one before it nor accept its tokens.
""".
-type http3_opts() :: #{
    listeners => 1..?MAX_H3_LISTENERS,
    max_header_block => positive_limit(),
    max_streams_bidi => positive_limit(),
    max_field_section_size => positive_limit(),
    qpack_max_table_capacity => limit(),
    qpack_blocked_streams => limit(),
    send_stall_timeout => wait_ms(),
    secret => binary()
}.

-doc """
WebSocket session tunables (under `ws` in the listener opts).

- `max_frame_size` — per-frame payload cap in bytes. An inbound
  frame declaring more than this closes the connection with code
  1009 before the payload is buffered. Default 1 MB.
- `max_message_size` — cap on a reassembled message in bytes: the
  running fragment total, and the decompressed size when
  permessage-deflate is negotiated. Over-cap closes with 1009. Must
  be `>= max_frame_size`. Default 1 MB, or `max_frame_size` when only
  that is set and is larger.
- `max_unfinished_bytes` — the bytes all of the listener's sessions
  together may hold in unfinished messages. A message that arrives in
  fragments holds what it has received until its final fragment, which
  a client can put off for as long as the connection lives, so
  `max_message_size` alone lets connections × cap pile up. Each
  fragment that leaves its message unfinished, the first included,
  counts as `max_message_size` counts it, and the message gives it all
  back when its final fragment arrives or its session ends. A fragment
  the budget cannot hold closes its connection with code 1013 (try
  again later) when the messages already held fill the budget, which
  frees up as they end, or with 1009 (message too big) when what the
  message would hold, this fragment included, is alone more than the
  whole budget, as a message under a larger `max_message_size` (the
  listener's or an upgrade's) can be. The final fragment takes nothing,
  so a message whose last fragment brings it past the budget still
  ends. A message sent in a single frame never counts, nor does one
  whose final fragment arrives in the same read as its first: it is
  handed on without waiting. Default 64 MB; `0` refuses every fragmented
  message that waits for more bytes, and `infinity` counts nothing. A
  frame still arriving is not counted either: `max_frame_size` bounds it
  per connection. A session killed while it holds part of a message (an
  exit signal from a linked process, `max_heap_size`, `exit(Pid, kill)`)
  gives its bytes back at the next `slot_reconciliation` tick, or, with
  that reaper off, when the listener restarts; a kill in the instant a
  fragment is counted, or a message given back, can leave that fragment
  or that message counted until the restart. Sessions that outlive their
  listener count against its budget, not the budget of a listener
  started after it. `info/1` reports the bytes counted against the
  budget and how many sessions were closed over it.
- `recv_buffer` — inet `buffer` (user-space receive buffer, bytes)
  applied to the socket when a connection upgrades to a WebSocket
  session — the session-level override of the top-level
  `recv_buffer` listener opt. The emulator keeps a buffer of this size alive per
  socket, so it bounds how many bytes one `{tcp, _, Data}` delivery
  carries AND what every connection pays in resident memory. Unset
  (the default), a session reading with `{active, once}` (plain TCP)
  adapts it: it starts reading with the listener's `idle_recv_buffer`
  (4 KB by default), grows the buffer to fit a frame whose header announces
  more than that (up to the listener's `recv_buffer`, 64 KB by
  default), keeps it while large and small messages mix, and goes
  back after 16 small messages in a row. An idle connection holds the
  small buffer, and large frames still arrive in one read. The resize
  rides on the re-arm the session makes per message anyway. A TLS
  session, whose records run up to 16 KB, and one reading with
  `{active, N}`, which cannot resize per message, read with the
  listener's `recv_buffer`. Set a size to fix the buffer at it instead.
- `hibernate_after` — idle milliseconds after which a WebSocket
  session hibernates (heap shrinks to the minimum until the next
  inbound event wakes it). The session-side counterpart of the
  top-level `hibernate_after` conn knob, with the same tradeoff:
  each wake costs a heap rebuild, so it suits mostly-idle sessions
  (presence, notifications, low-traffic subscriptions) where the
  per-connection heap held across long silences dominates. A busy
  session never pays — the next frame arrives before the timer.
  `infinity` (the default) never hibernates on idle; handlers can still
  opt in per event via the `hibernate` return option.
- `compress` — whether to accept a client's permessage-deflate offer
  (RFC 7692), and with which zlib settings (`t:roadrunner_ws:compress/0`):
  `false` (the default), `true`, or a map of `server_window_bits`,
  `client_window_bits` and `mem_level`. Compression shrinks text
  traffic several times over, but every compressed connection holds
  zlib state for its lifetime, about 290 KB with `true`, and browsers
  offer it on every connection. `#{server_window_bits => 12,
  client_window_bits => 12, mem_level => 4}` holds about 50 KB, at a
  lower ratio on traffic that repeats content more than 4 KB back.
- `idle_timeout` — close a session whose client sent nothing for this
  many milliseconds, with close code 1001; the handler's `terminate/2`
  gets `timeout`. The session checks once per interval, so a silent
  client is closed between one and two intervals after its last bytes.
  `infinity` (the default) never closes on idle.
- `active` — how a session reads its socket: `once` or an integer in
  `1..32767`. With `N`, the socket delivers up to `N` reads before the
  session asks for more, which saves a socket call per message (on TLS
  each one is a call into the TLS connection process). With `once`, it
  asks after every message. A session can hold up to `N` unread reads
  in its mailbox (each up to `recv_buffer` bytes on plain TCP), so a
  lower `N` bounds that memory more tightly. Unset (the default), a
  plain TCP session reads with `once`, where the gap between arms lets
  several frames gather into one delivery and the socket keeps the
  quickest wake-up, and a TLS session with `16`. A value set here
  applies to both.
- `heap_floor` — the session's heap floor: after a `handle_info/2`
  that needed at least `min` words of heap, the session keeps that heap
  (up to `max` words) as its `min_heap_size`, so a session building
  sizeable pushes starts each at the size the last one needed. `max`
  defaults to `handler_spawn`'s `heap_floor`, `min` to `2586` (about
  20 KB, so small messages leave the floor; `0` lets every message
  raise it). `false` turns it off. Inbound frames never raise it. A
  `max_heap_size`, from `handler_spawn` or the upgrade, turns it off as
  well. With the floor on, a session collects once as it starts when the heap it
  inherited from the connection is over its base, so it learns from its
  own data.

An upgrade can set each of these but `max_unfinished_bytes`, which all
the listener's sessions share, for its own session
(`t:roadrunner_ws_handler:upgrade_opts/0`).
""".
-type ws_opts() :: #{
    max_frame_size => limit(),
    max_message_size => limit(),
    max_unfinished_bytes => limit_or_infinity(),
    recv_buffer => positive_limit(),
    hibernate_after => wait_ms(),
    compress => roadrunner_ws:compress(),
    idle_timeout => wait_ms(),
    active => active(),
    heap_floor => heap_floor()
}.

%% The count of one route's `max_concurrent_requests`: its keeper, and the
%% tables and counts the listener owns so they outlive a keeper that
%% crashes (`roadrunner_route_keeper`). A route a reload dropped keeps its
%% count, `draining`, until the requests it still runs end.
-record(route_keeper, {
    pid :: pid(),
    table :: roadrunner_route_keeper:table(),
    counts :: atomics:atomics_ref(),
    draining = false :: boolean()
}).

%% What identifies a route's ceiling across reloads: its path and sorted
%% methods (`roadrunner_router:ceiling_key/1`).
-type ceiling_key() :: {binary(), [binary()] | undefined}.

%% A count the kernel may not tell.
-type told() :: non_neg_integer() | undefined.

%% A Unix domain socket's file, as `unix_socket_file/1` found it.
-type unix_socket_file() :: {binary() | string(), non_neg_integer(), non_neg_integer()} | undefined.

%% The option that lets a listener's listen sockets share its port and its
%% new connections (`port_sharing/2`, `checked_sharing/3`), or `none` where
%% the kernel or this OTP cannot.
-type port_sharing() :: {reuseport | reuseport_lb, true} | none.

-record(state, {
    %% `none` when the listener serves HTTP/3 only (no TCP socket);
    %% `closed` after `drain/2` shuts the TCP sockets on its way out. A TLS
    %% listen socket holds the options that it was opened with.
    listen_sockets :: roadrunner_secret:t([roadrunner_transport:socket(), ...] | closed | none),
    port :: inet:port_number(),
    proto_opts :: roadrunner_conn:proto_opts(),
    phase = accepting :: accepting | draining | stopped,
    %% Slot reconciliation (on by default, every 60 s). A periodic
    %% timer looks in the drain registry for conns that died of a
    %% `kill`-style exit, which bypasses their exit path, and releases
    %% the slot of each (`reap_dead/2`).
    reconciliation = disabled :: disabled | #{interval := pos_integer()},
    %% QUIC listener pool supervisor pid when `http3` is in `protocols`,
    %% else `undefined`. roadrunner owns its lifecycle (started in
    %% `init/1`, stopped in `terminate/1` / `finish_drain/2`); the pooled
    %% reuseport listeners drive the UDP sockets while roadrunner owns
    %% the h3 conn loop.
    %% Kept after the fields above so their positions are unchanged
    %% (some tests read `proto_opts` positionally via `element/2`).
    quic_listener = undefined :: pid() | undefined,
    %% The bucket store of the routes with their own `rate_limit`, created
    %% when the route table first has one (at start or on `reload_routes/2`)
    %% and kept for the life of the listener; `undefined` until then.
    route_buckets = undefined :: ets:table() | undefined,
    %% Shared by the QUIC pool's listeners; `start_drain/3` closes it so no new
    %% h3 connection starts while the open ones finish. `undefined` on a
    %% listener without `http3`.
    quic_accept_gate :: roadrunner_quic_listener:accept_gate() | undefined,
    %% How many datagrams the QUIC pool's listeners dropped because too much
    %% waited for their connection already. Stays at 0 without `http3`.
    dropped_datagrams :: atomics:atomics_ref(),
    %% While `drain/2` runs: its deadline and the callers waiting for its
    %% result. The listener keeps answering calls (`status/1`, `info/1`)
    %% and checks its connections on a timer (`drain_check`).
    drain = undefined ::
        undefined
        | #{
            deadline := integer(),
            waiters := [gen_server:from(), ...],
            %% Whether the connections were told (`tell_draining/1`).
            told := boolean()
        },
    %% The routes' ceilings: a keeper per route with a
    %% `max_concurrent_requests`, those the table has dropped among them
    %% until they drain, and the keys of the table's own, in table order.
    route_keepers = #{} :: #{ceiling_key() => #route_keeper{}},
    route_ceilings = [] :: [ceiling_key()],
    %% Keepers a failed reload started, told to stop, with their tables,
    %% until their exit arrives: the table goes then, and the exit is known
    %% not to be a crash.
    route_stopping = #{} :: #{pid() => roadrunner_route_keeper:table()},
    %% The file a listener on a Unix domain socket made when it bound
    %% (`unix_socket_file/1`), removed when it closes its socket.
    unix_socket_file = undefined :: unix_socket_file(),
    %% When acceptors were replaced that ended by a fault, in monotonic
    %% milliseconds: too many too fast stop the listener.
    acceptor_faults = [] :: [integer()],
    %% How the certificate's files looked when HTTP/3 read them, `none` without
    %% `http3` or files.
    quic_cert_files = none :: quic_cert_files(),
    %% The acceptors on `listen_sockets` that have not ended yet, each with its
    %% number in the pool: they do once those close.
    acceptors = #{} :: #{pid() => pos_integer()}
}).

%% Where the certificate of HTTP/3 is, the options that name its files, and how those looked.
-type quic_cert_files() ::
    none
    | {
        roadrunner_quic_cert:store(),
        roadrunner_secret:t([ssl:tls_server_option()]),
        roadrunner_quic_cert:seen()
    }.

-doc """
Start a named listener that binds the given TCP port.

`port => 0` lets the kernel choose an ephemeral port — query it back
with `port/1`.

`Opts` can be a function that returns the options. Use one when you put a
listener with `tls` under a supervisor of your own: a supervisor shows the
arguments of its children in its reports, and the options can hold a private
key or a password. Name an exported function,
`start_link(Name, fun ?MODULE:web_opts/0)`: an anonymous one can no longer be
called once its module was loaded again twice, and then a restart fails.
`roadrunner:start_listener/2` takes care of this itself.

Start no application in such a function: before OTP 29 a stop of the
application that the listener is supervised in would wait for ever if it came
at that moment.
""".
-spec start_link(Name :: atom(), opts() | fun(() -> opts())) -> {ok, pid()} | {error, term()}.
start_link(Name, Opts) when is_atom(Name), is_function(Opts, 0) ->
    gen_server:start_link({local, Name}, ?MODULE, Opts, []);
start_link(Name, Opts) when is_atom(Name) ->
    start_link(Name, roadrunner_secret:new(Opts));
start_link(_Name, _Opts) ->
    %% A clause that nothing matched would show the options.
    error(listener_name_is_no_atom).

-doc """
Stop a listener and release its port, without waiting for its connections.

With `graceful_drain` on (the default), the open connections wind down
as on `drain/2`, but none is waited on or killed. An HTTP/1.1 connection
closes once it has answered the requests it already read, and at once
when it has none (idle, or still receiving one, which gets no answer).
An HTTP/2 connection sends GOAWAY and closes once its running handlers
finish. A `{loop, ...}` handler sees `{roadrunner_drain, Deadline}` in
`handle_info/3`, and a WebSocket handler can wind down in
`handle_drain/2`, the moment of the stop as the deadline; one that
ignores it runs on. HTTP/3 connections close with the listener's QUIC
sockets, so a loop handler still running on one gets
`{roadrunner_disconnect, conn_down}` and ends, not always after the
drain message. A listener's exit for any other reason (a crash its
supervisor restarts it from, a supervisor shutdown) tells its
connections the same way, unless it is killed outright (`exit(Pid,
kill)`): that runs no cleanup and tells none, and its routes stay
published until a later start under its name gets as far as its own
routes (one that fails before then, on a bad option or route, leaves
them).

A connection can still read a request once its listener is gone: one sent
before the connection heard of the stop, or any on a `graceful_drain =>
false` listener, which keeps no registry to tell its connections by. Such
a request is refused before any handler runs if it needs the listener's
routes or `rate_limit`: `503` and a close on HTTP/1.1, `REFUSED_STREAM`
(safe to retry, RFC 9113 §8.7) and a GOAWAY on HTTP/2. An HTTP/2 request
whose body was still arriving at the stop is refused this way once its
body is in. One that needs neither (a single handler and no `rate_limit`)
is served. After a restart under the same name, the old run's own
`rate_limit` still refuses such a request as above, its buckets gone with
that run. Without one, a request that needs the routes goes through the
new run's routes, and spends from their `rate_limit`s, found by that
name, or is refused as above when the new run has none; one on a single
handler keeps being served by it. The new run's own `rate_limit` applies
to neither.

In queue mode (`overload_mode`), as the listener goes, each request it had
parked takes a slot if one is free and is refused otherwise, and from then
on a request over the ceiling is refused instead of parked.
""".
-spec stop(Name :: atom()) -> ok.
stop(Name) ->
    gen_server:stop(Name).

-doc """
Graceful shutdown. Closes the listen sockets immediately so no new
connections are accepted (one that still waits in the kernel's listen
queue is dropped), broadcasts `{roadrunner_drain, Deadline}` to
every active conn, and then polls the live-connection counter until it
hits zero or `Timeout` milliseconds elapse. Conns still alive at the
deadline are hard-killed via `exit(Pid, kill)`, which a conn running
a handler that traps exits (a WebSocket session does, if its handler
turns `trap_exit` on) cannot turn into a message and outlive. A
`graceful_drain => false` listener keeps no registry of its conns, so it
neither tells nor kills them: the HTTP/1.1 and HTTP/2 ones still open at
the deadline outlive it, and their requests are handled as after
`stop/1`; HTTP/3 ones close with its QUIC connections.

A process added with `register_for_drain/2` gets the same message, and,
when the drain runs out with conns still open, the same kill, whatever
the listener's `graceful_drain`. The drain does not wait for it, though:
it ends as soon as the conns are gone, and a drain that ends that way
kills no such process.

An idle HTTP/1.1 conn closes, as does one still receiving a request,
which gets no answer, and an HTTP/2 or HTTP/3 conn sends GOAWAY,
refuses new requests and closes once its in-flight requests finish. On
HTTP/2 the close takes two steps (RFC 9113 §6.8): a first GOAWAY that
refuses nothing and a PING, then, once the client answers the PING (or
after a second if it doesn't, so that one that has vanished doesn't hold
the drain up), the GOAWAY that names the last request served, so a
request the client sent before it saw the first GOAWAY is served rather
than refused. An HTTP/3 conn closes once its client has acknowledged all
of its responses and the GOAWAY, or, with only the GOAWAY left, after
about a second without an answer. A conn still waiting for its
PROXY protocol header (`proxy_protocol`) closes too on plain TCP; on a
TLS listener it is read without looking for the drain, so it ends at
its `tls_handshake_timeout`, or is killed at the drain's deadline. The
handler of every in-flight request gets the same message on every
protocol: on HTTP/1.1 it runs in the conn process itself, and an HTTP/2
or HTTP/3 conn passes the message on to each of its stream workers, so
a `{loop, ...}` handler sees it in `handle_info/3` (see
`roadrunner_handler`) and can wind down, as a WebSocket handler can in
`handle_drain/2`.

Returns `{ok, drained}` when the counter reached zero before the
deadline, or `{timeout, Remaining}` with the count that was still
alive when the timeout fired (with `graceful_drain` on, those processes
are torn down before returning).

While it drains, the listener still answers calls: `status/1` returns
`draining`, `info/1` counts the connections still open, and another
`drain/2` waits for the same result. The listener then exits, and
`drain/2` returns only once it is gone, so the name is free and a
`roadrunner:start_listener/2` or `start_link/2` right after it starts a
fresh listener.
""".
-spec drain(Name :: atom(), Timeout :: non_neg_integer()) ->
    {ok, drained} | {timeout, non_neg_integer()}.
drain(Name, Timeout) ->
    %% The listener replies, then stops. Wait for it to be gone so a
    %% caller that restarts it right away doesn't race its exit.
    Mon = monitor(process, Name),
    Reply = gen_server:call(Name, {drain, Timeout}, Timeout + 5000),
    receive
        {'DOWN', Mon, process, _, _} -> Reply
    end.

-doc """
Broadcast a `{roadrunner_drain, Deadline}` notification to every conn /
WS session in the listener's drain registry **without** stopping the
listener or waiting on the counter.

Use for soft-drain workflows — telling long-lived sessions to wind down
ahead of a deploy, or in test suites that want to observe drain
behavior without losing the listener for subsequent cases. Unlike
`drain/2`, the listener keeps accepting new connections. Handlers get
the message as they do from `drain/2`.

Like every other call into a listener, exits with `noproc` when no
listener by that name is running.
""".
-spec notify_drain(Name :: atom(), Deadline :: integer()) -> ok.
notify_drain(Name, Deadline) when is_atom(Name), is_integer(Deadline) ->
    gen_server:call(Name, {notify_drain, Deadline}).

-doc """
Register `Pid` in the listener's drain registry so `drain/2`,
`notify_drain/2` and `stop/1` reach it with `{roadrunner_drain, Deadline}`.
Connections are registered as they start, unless `graceful_drain =>
false`; this is for a process that
lives outside the conn lifecycle (a long-lived worker, say) and wants
the same notification. Exits with `noproc` when no listener by that
name is running.

`drain/2` treats `Pid` as it treats a conn when it runs out with conns
still open: if `Pid` is still alive then, it is killed with
`exit(Pid, kill)`, which trapping exits does not stop. `drain/2` does not
wait for `Pid`, so a drain that ends once its conns are gone leaves `Pid`
running. Register only a process that may be killed with the listener's
conns.
""".
-spec register_for_drain(Name :: atom(), pid()) -> ok.
register_for_drain(Name, Pid) when is_atom(Name), is_pid(Pid) ->
    gen_server:call(Name, {register_for_drain, Pid}).

-doc """
Return the actual TCP port the listener is bound to. A listener on a Unix
domain socket (`ip => {local, Path}`) has no port and returns `0`.
""".
-spec port(Name :: atom()) -> inet:port_number().
port(Name) ->
    gen_server:call(Name, port).

-doc """
Return the UDP port the listener serves HTTP/3 on, or `undefined` when it
serves no HTTP/3. With a fixed `port` it is the same number as the TCP
port. With `port => 0` the UDP port is picked apart from the TCP one, so a
client (or a test) reads it here.
""".
-spec quic_port(Name :: atom()) -> inet:port_number() | undefined.
quic_port(Name) ->
    gen_server:call(Name, quic_port).

-doc """
Return runtime introspection for a listener:

- `active_clients` — current number of connections held open.
- `max_clients` — the configured cap.
- `requests_served` — cumulative count of requests the listener took
  on since it started, on every protocol it serves, whatever answered
  them: the handler, the router (404, 405), a refusal (429, 503,
  `REFUSED_STREAM`) or a 500 for a crashed handler. Excludes wire-level
  parse failures, idle keep-alive timeouts, and silent slow-client
  closes. HTTP/1.1 counts a request once its head parses. HTTP/2 and
  HTTP/3 count one once its body is in, or at its headers under
  `body_buffering => manual`, so there a request whose body never
  completes (cut off, too slow and answered 408, or over its cap and
  answered 413 by the connection) is not counted. One refused for
  `max_concurrent_requests` before its body counts as it is refused.
- `rejected` — cumulative count of connections dropped because the
  listener was at its `max_clients` cap when they arrived. A rising
  `rejected` means the cap is the binding limit and should be raised.
  Also emitted in real time as `listener_conn_rejected`.
- `waiting_clients`: current number of connections in the listen
  sockets' queues in the kernel, which no acceptor has taken yet. Close
  to 0 unless more clients connect at once than the server takes in.
  `undefined` where the system does not tell: only Linux does, and not
  for a Unix domain socket, and in the moment a drain closes the
  sockets. 0 while the listener drains, and for an HTTP/3-only one,
  which has no such queue.
- `max_waiting_clients`: how many fit in those queues, `socket_backlog`
  for each listen socket or the kernel's own limit where that is lower
  (`net.core.somaxconn` on Linux, which lets one more into each). A
  connection that finds its queue full is dropped, and its client only
  tries again a second later. `undefined` or 0 where `waiting_clients`
  always is.
- `dropped_clients`: how many connection attempts the kernel dropped since
  the listener started, because the queue they came to was full. It counts
  attempts and not clients: one that tries again is counted each time. Some
  clients never get in, so where it rises, raise `socket_backlog`. A few
  can have other causes, such as a kernel short of memory. `undefined` or 0
  where `waiting_clients` is, so back to 0 while the listener drains.
- `accept_turns` — cumulative count of the turns the acceptors gave
  the connections they had just started, during a burst of new
  connections that each held a large request before they were read (see
  "Accepting connections" in [Resource limits](resource_limits.md)). It
  stays at 0 under ordinary traffic, and does not count the turns given
  only because many connections came at once.
- `max_concurrent_requests` — the configured in-flight ceiling
  (`infinity` when off).
- `throttled` — cumulative count of requests refused (or, in `shed`
  mode, answered 503) because the listener was at its
  `max_concurrent_requests` ceiling. A rising `throttled`
  means the in-flight cap is binding. Also emitted in real time as
  `request_throttled`.
- `rate_limited`: cumulative count of requests refused at a
  `rate_limit`, the listener's or a route's.
- `max_lingering`: the cap on connections lingering at once.
- `lingering`: current number of connections lingering before their
  close.
- `lingers_skipped`: cumulative count of closes that skipped their
  linger because `max_lingering` connections were already lingering. A
  rising `lingers_skipped` under normal traffic means the cap is too low
  for the refusals the listener sends, or for the WebSocket sessions
  that end at once.
- `dropped_datagrams`: cumulative count of HTTP/3 datagrams dropped
  because too much waited already for the process of their connection
  (see "HTTP/3 framing limits" in [Resource limits](resource_limits.md)).
  Their clients send again what was in them. A rising
  `dropped_datagrams` under normal traffic means the server has too
  little CPU for what its clients send. Stays at 0 without `http3`.
- `routes`: one map per route with its own `max_concurrent_requests`, in
  table order: its `path` and `methods` (sorted, `undefined` for every
  method) as the route declares them, the `max_concurrent_requests`, the
  requests running now (`in_flight`) and waiting now (`queued`), and the
  cumulative count turned away at the route's ceiling (`throttled`, also
  emitted as `request_throttled` with the reason
  `route_max_concurrent_requests`). Empty for a listener without such
  routes.
- `ws`: the WebSocket sessions' budget for unfinished messages: the
  configured `max_unfinished_bytes` (`infinity` when off), the bytes
  counted against it now (`unfinished_bytes`: what the sessions hold in
  unfinished messages, plus, for an instant, a fragment being refused,
  so it can briefly read over the budget), and the cumulative count of
  sessions closed because the budget could not hold a fragment
  (`unfinished_rejected`, also emitted as `ws_frame_rejected` with the
  reason `max_unfinished_bytes`). Both counts stay 0 with `infinity`,
  which counts nothing. A rising `unfinished_rejected` under normal
  traffic means the budget is too low for the fragmented messages the
  clients send.

Useful for ops dashboards / health endpoints.
""".
-spec info(Name :: atom()) ->
    #{
        active_clients := non_neg_integer(),
        max_clients := pos_integer(),
        requests_served := non_neg_integer(),
        rejected := non_neg_integer(),
        waiting_clients := non_neg_integer() | undefined,
        max_waiting_clients := non_neg_integer() | undefined,
        dropped_clients := non_neg_integer() | undefined,
        accept_turns := non_neg_integer(),
        max_concurrent_requests := request_cap(),
        throttled := non_neg_integer(),
        rate_limited := non_neg_integer(),
        max_lingering := pos_integer(),
        lingering := non_neg_integer(),
        lingers_skipped := non_neg_integer(),
        dropped_datagrams := non_neg_integer(),
        routes := [
            #{
                path := binary(),
                methods := [binary()] | undefined,
                max_concurrent_requests := pos_integer(),
                in_flight := non_neg_integer(),
                queued := non_neg_integer(),
                throttled := non_neg_integer()
            }
        ],
        ws := #{
            max_unfinished_bytes := limit_or_infinity(),
            unfinished_bytes := non_neg_integer(),
            unfinished_rejected := non_neg_integer()
        }
    }.
info(Name) ->
    {Info, LSockets} = gen_server:call(Name, info),
    %% Read here and not in the listener: with TLS, and on Erlang's `socket`
    %% backend, a listen socket is asked through another process, which on a
    %% busy node would hold up the listener once for each socket.
    {Waiting, MaxWaiting, Dropped} = roadrunner_redact:with_secret(LSockets, fun(Opened) ->
        waiting(Opened, os:type())
    end),
    Info#{
        waiting_clients => Waiting,
        max_waiting_clients => MaxWaiting,
        dropped_clients => Dropped
    }.

-doc """
Return the listener's lifecycle phase:

- `accepting` — normal serving; new connections are being accepted.
- `draining` — `drain/2` is in progress; the listen sockets are
  closed and active conns are finishing.

After `drain/2` (or `stop/1`) returns the listener has exited and
this call would fail with a `noproc`.
""".
-spec status(Name :: atom()) -> accepting | draining.
status(Name) ->
    gen_server:call(Name, status).

-doc """
Atomically swap the listener's compiled route table without
restarting it. The new `Routes` are compiled via
`roadrunner_router:compile/2` (with the listener's `middlewares`
re-baked) and published to `persistent_term`;
in-flight conns keep using whatever they read at request-resolve
time, but every subsequent dispatch sees the new table.

Returns `ok` on success, `{error, no_routes}` if the listener was
started in single-handler mode (`routes => Module` or no `routes`
opt) since there's no router table to reload, or
`{error, Reason}` carrying a `t:roadrunner_router:validation_error/0`
if the replacement table cannot work. A rejected table is refused
whole: the listener keeps serving the routes it already had, and
nothing about the running table changes. The same holds when a hook
that runs for the new table fails, a per-route middleware's `init/1` or
a handler's `init_route/1` (such as `roadrunner_static` rejecting an
option): the reload returns `{error, {init_failed, Reason}}` and the
listener keeps its current routes. At listener start the same failure
stops the start, since there is no table to keep.
Both run again for the new table, once per route.

A route with its own `max_concurrent_requests` keeps its count across the
reload when the new table has a route with the same path and methods, and
takes the new ceiling at once. A route the new table drops keeps counting
the requests it still runs until they end; one whose path or methods
change counts afresh, so the old and new can run up to twice the
ceiling until the old requests end. A table whose queued routes reach the
listener's own `max_concurrent_requests` is refused with
`{error, {route_queues_reach_max_concurrent_requests, Sum, Max}}`.

A table with an option that a route does not know is refused with
`{error, {unknown_listener_opts, Count, [{Where, Name, Hint}]}}`.

Each call performs one global `persistent_term` swap, which scans every
process heap to reclaim the old table. That cost is acceptable for a
whole-table swap at deploy time, but callers should batch route changes
into a single `reload_routes/2` rather than calling it per route.
""".
-spec reload_routes(Name :: atom(), roadrunner_router:routes()) ->
    ok
    | {error, no_routes}
    | {error, routes_are_no_list}
    | {error, roadrunner_router:validation_error()}
    | {error, {route_queues_reach_max_concurrent_requests, pos_integer(), pos_integer()}}
    | {error,
        {unknown_listener_opts, pos_integer(), [
            {Where :: term(), Name :: atom(), Hint :: string()}
        ]}}
    | {error, {init_failed, term()}}.
reload_routes(Name, Routes) when length(Routes) >= 0 ->
    gen_server:call(Name, {reload_routes, Routes});
reload_routes(Name, _NoList) ->
    %% Without what was given, as the error of a call that fails shows it.
    gen_server:call(Name, {reload_routes, no_list}).

%% --- gen_server callbacks ---
-doc false.
-spec init(fun(() -> term())) -> {ok, #state{}} | {stop, {listen_failed, term()}}.
init(Opts) ->
    try
        init_opts(reveal_opts(Opts))
    catch
        %% What it raises is returned and logged, and `Opts` can hold keys.
        Class:Reason:Stack -> roadrunner_redact:raise(Class, Reason, Stack)
    end.

%% The options can come from a function of the user's own, which can fail, as on
%% a variable that is not set.
-spec reveal_opts(fun(() -> term())) -> term().
reveal_opts(Opts) ->
    try
        roadrunner_secret:reveal(Opts)
    catch
        Class:Reason:Stack -> erlang:raise(Class, {listener_opts_failed, Reason}, Stack)
    end.

-spec init_opts(term()) -> {ok, #state{}} | {stop, {listen_failed, term()}}.
init_opts(#{port := Port} = Opts) ->
    %% Trap exits so a supervisor shutdown runs `terminate/2`, which erases
    %% what `publish_routes/3` puts in `persistent_term`. A linked process
    %% (acceptor, overload queue, QUIC pool) exiting abnormally still takes
    %% the listener down with it (`handle_info/2`).
    _ = process_flag(trap_exit, true),
    ok = validate_socket_opts(Opts),
    ok = validate_ipv6_v6only(Opts),
    ok = ensure_ssl_started(Opts),
    ListenerName = listener_name(),
    ProtoOpts = build_proto_opts(Opts, ListenerName),
    %% Checked, its timer armed, before anything is published: a start that
    %% fails on it leaves no routes behind.
    Reconciliation = setup_reconciliation(Opts),
    #proto_opts{protocols = Protocols} = ProtoOpts,
    %% Read before anything is published too: a certificate that cannot
    %% be loaded raises here, leaving no routes behind.
    {QuicCert, QuicCertFiles} = quic_cert(Protocols, Opts),
    #{redact := Redact, max_crash_size := CrashSize} = log_opts(Opts),
    ok = refuse_unknown(roadrunner_unknown_opts:find(Opts)),
    {RouteBuckets, RouteKeepers, RouteCeilings} = publish_routes(ListenerName, Opts, ProtoOpts),
    ok = roadrunner_crash_log:set(ListenerName, Redact, CrashSize),
    proc_lib:set_label({roadrunner_listener, ListenerName, Port}),
    %% TCP (`http1`/`http2`) and QUIC (`http3`) are independent
    %% transports that co-listen on the same port number. Bring up
    %% whichever the `protocols` list selects; an `http3`-only listener
    %% has no TCP socket (`none`), and a TCP-only listener no QUIC pid.
    QuicAcceptGate = new_quic_accept_gate(Protocols),
    DroppedDatagrams = atomics:new(1, [{signed, false}]),
    case start_tcp(Port, Opts, Protocols) of
        {ok, LSockets, NumAcceptors} ->
            UnixFile = unix_socket_file(Opts),
            case start_quic(Port, QuicCert, Opts, ProtoOpts, QuicAcceptGate, DroppedDatagrams) of
                {ok, QuicListener} ->
                    ok = setup_rate_limit_sweep(ProtoOpts),
                    ok = look_at_certificate_later(QuicCertFiles),
                    BoundPort = bound_port(Opts, LSockets, QuicListener),
                    %% Last, as nothing can fail any more: until then clients wait in the
                    %% queue of the sockets, and a start that fails has served none.
                    Acceptors = spawn_acceptors(LSockets, ProtoOpts, NumAcceptors),
                    {ok, #state{
                        listen_sockets = roadrunner_secret:new(LSockets),
                        acceptors = Acceptors,
                        unix_socket_file = UnixFile,
                        quic_listener = QuicListener,
                        port = BoundPort,
                        proto_opts = ProtoOpts,
                        reconciliation = Reconciliation,
                        route_buckets = RouteBuckets,
                        route_keepers = RouteKeepers,
                        route_ceilings = RouteCeilings,
                        quic_accept_gate = QuicAcceptGate,
                        dropped_datagrams = DroppedDatagrams,
                        quic_cert_files = QuicCertFiles
                    }};
                {error, Reason} ->
                    %% TCP bound but QUIC failed — release the TCP port
                    %% so the failed start doesn't leave it held.
                    ok = close_sockets(LSockets, UnixFile),
                    ok = unpublish(ProtoOpts),
                    {stop, {listen_failed, Reason}}
            end;
        {error, Reason} ->
            %% A failed start never reaches `terminate/2`.
            ok = unpublish(ProtoOpts),
            {stop, {listen_failed, Reason}}
    end;
init_opts(#{}) ->
    error({invalid_listener_opt, port, missing});
init_opts(_) ->
    error(listener_opts_are_no_map).

%% `ssl` is not one of roadrunner's start-up applications: a plain-HTTP node
%% would load its modules for nothing, and code loading is most of the time
%% to a first response. A listener with `tls` (every `http3` one has it)
%% starts it here instead, so a release serving TLS must include `ssl`.
%%
%% The application controller is asked only when `ssl` is not up, and not for
%% ever (`ask_within/2`). Before OTP 29 it answers nobody while
%% `application:stop/1` stops an application, and stopping the one this
%% listener is supervised in waits for a start that is in here. So let nothing
%% else in the start of a listener call it (`application:get_env/2,3` reads a
%% table and is fine). A handler's `init_route/1` or a middleware's `init/1`
%% that does can still hold up such a stop.
-spec ensure_ssl_started(opts()) -> ok.
ensure_ssl_started(#{tls := _}) ->
    case ssl_runs() of
        true ->
            ok;
        false ->
            case ask_within(fun() -> application:ensure_all_started(ssl) end, ?START_SSL_MS) of
                {ok, _} -> ok;
                {error, Reason} -> error({cannot_start_ssl, Reason})
            end
    end;
ensure_ssl_started(#{}) ->
    ok.

%% `Ask`, by a process of its own, so that the listener can give up when no answer
%% comes. Its supervisor goes on then: it ends if it was told to stop, and tries
%% again if not. Exported for a direct test.
-doc false.
-spec ask_within(fun(() -> {ok, Answer} | {error, term()}), non_neg_integer()) ->
    {ok, Answer} | {error, term()}.
ask_within(Ask, Ms) ->
    {Pid, Ref} = spawn_monitor(?MODULE, answer, [Ask]),
    receive
        {'DOWN', Ref, process, Pid, {answer, Answer}} -> Answer;
        {'DOWN', Ref, process, Pid, Reason} -> {error, Reason}
    after Ms ->
        true = demonitor(Ref, [flush]),
        true = exit(Pid, kill),
        {error, timeout}
    end.

%% The process that `ask_within/2` starts. It ends with the answer, so that none
%% comes when nobody waits for it any more.
-doc false.
-spec answer(fun(() -> term())) -> no_return().
answer(Ask) ->
    exit({answer, Ask()}).

%% Asked of the supervisor of `ssl` itself, which has its name before its
%% children run and answers once they do.
-spec ssl_runs() -> boolean().
ssl_runs() ->
    try supervisor:count_children(ssl_sup) of
        _ -> true
    catch
        exit:_ -> false
    end.

%% Open the TCP listen sockets when the listener serves any TCP protocol
%% (`http1`/`http2`), and say how many acceptors they get. An HTTP/3-only
%% listener skips the TCP socket entirely and returns `none`.
-spec start_tcp(inet:port_number(), opts(), [protocol(), ...]) ->
    {ok, [roadrunner_transport:socket(), ...] | none, NumAcceptors :: non_neg_integer()}
    | {error, term()}.
start_tcp(Port, Opts, Protocols) ->
    case [P || P <- Protocols, P =/= http3] of
        [] ->
            {ok, none, 0};
        TcpProtocols ->
            Acceptors =
                case Opts of
                    #{num_acceptors := N} -> N;
                    #{} -> default_num_acceptors()
                end,
            Sharing0 = port_sharing(),
            {Wanted, Backlog} = listen_sockets(Opts, Sharing0, Acceptors, schedulers()),
            {Sharing, NumSockets} =
                case Opts of
                    #{reuseport := true} ->
                        {Sharing0, Wanted};
                    #{} ->
                        %% Only a listener that binds several sockets asks
                        %% whether this OTP has the `socket` module its port
                        %% check binds through.
                        checked_sharing(
                            Sharing0,
                            Wanted,
                            Wanted > 1 andalso socket:is_supported(options, {socket, reuseaddr})
                        )
                end,
            WithBacklog = maps:merge(#{socket_backlog => Backlog}, Opts),
            case open_listen_sockets(Port, WithBacklog, TcpProtocols, Sharing, NumSockets) of
                {ok, LSockets} ->
                    %% Every socket needs an acceptor, or the connections the
                    %% kernel gives it would never be taken.
                    {ok, LSockets, max(Acceptors, length(LSockets))};
                {error, _} = Error ->
                    Error
            end
    end.

%% The socket option that lets the listener's sockets share its port and
%% spreads new connections over them, or `none` where the kernel does not:
%% `SO_REUSEPORT` does on Linux, with the `inet` backend and with the
%% `socket` one from OTP 29 (before it, `gen_tcp` on that backend raises
%% `badarg` for `reuseport`), and `SO_REUSEPORT_LB` (`reuseport_lb`, which
%% the `socket` backend does not take) on FreeBSD. Only the clauses the
%% running OTP can use are compiled. Exported for a direct test of each
%% system.
-doc false.
-spec port_sharing({atom(), atom()}, inet | socket) -> port_sharing().
-if(?OTP_RELEASE >= 29).
port_sharing({unix, linux}, _Backend) -> {reuseport, true};
port_sharing({unix, freebsd}, inet) -> {reuseport_lb, true};
port_sharing(_OsType, _Backend) -> none.
-else.
port_sharing({unix, linux}, inet) -> {reuseport, true};
port_sharing({unix, freebsd}, inet) -> {reuseport_lb, true};
port_sharing(_OsType, _Backend) -> none.
-endif.

%% `port_sharing/2` for the system this listener runs on.
-spec port_sharing() -> port_sharing().
port_sharing() ->
    {OsType, _OsVersion} = listen_os(),
    port_sharing(OsType, inet_backend()).

%% The sharing and socket count a listener ends up with: the port check
%% before sharing (`roadrunner_port_claim`) binds through the `socket`
%% module, so an OTP built without it (`SocketModule` false) binds one
%% socket. A listener that wants one socket does not ask. Exported for a
%% direct test of each case.
-doc false.
-spec checked_sharing(port_sharing(), pos_integer(), boolean()) ->
    {port_sharing(), pos_integer()}.
checked_sharing(_Sharing, 1, _SocketModule) -> {none, 1};
checked_sharing(Sharing, Wanted, true) -> {Sharing, Wanted};
checked_sharing(_Sharing, _Wanted, false) -> {none, 1}.

%% How many listen sockets the TCP side binds, and the `socket_backlog` of
%% each unless the caller set one. One socket where the port cannot be shared
%% (`port_sharing/2`) and for a Unix domain socket. Acceptors on one socket
%% take its connections one at a time, and under connection churn on a
%% many-core server that single queue limits how many connections a second
%% the listener takes in, while the ones not taken yet wait with their first
%% request sent, so `auto` binds more on a larger machine
%% (`auto_listen_sockets/2`). A TLS listener (no PROXY header first) binds one under
%% `auto`: OTP keeps what a client needs to resume its session per listen
%% socket, so it could not do so on another one.
%%
%% Where `auto` decides, the queues have room for the default backlog of
%% every acceptor, however few sockets share them: a burst of clients that
%% finds its queue full waits a second for the next try.
%% Exported for a direct test of each case.
-doc false.
-spec listen_sockets(
    unchecked_opts(), port_sharing(), Acceptors :: pos_integer(), Schedulers :: pos_integer()
) -> {Sockets :: pos_integer(), Backlog :: pos_integer()}.
listen_sockets(_Opts, none, _Acceptors, _Schedulers) ->
    {1, ?DEFAULT_SOCKET_BACKLOG};
listen_sockets(#{ip := {local, _}}, _Sharing, _Acceptors, _Schedulers) ->
    {1, ?DEFAULT_SOCKET_BACKLOG};
listen_sockets(#{num_listen_sockets := N}, _Sharing, _Acceptors, _Schedulers) when is_integer(N) ->
    {N, ?DEFAULT_SOCKET_BACKLOG};
listen_sockets(#{tls := _} = Opts, Sharing, Acceptors, Schedulers) ->
    case Opts of
        #{proxy_protocol := true} ->
            listen_sockets(maps:remove(tls, Opts), Sharing, Acceptors, Schedulers);
        #{} ->
            {1, ?DEFAULT_SOCKET_BACKLOG}
    end;
listen_sockets(#{}, _Sharing, Acceptors, Schedulers) ->
    Sockets = auto_listen_sockets(Acceptors, Schedulers),
    {Sockets, ?DEFAULT_SOCKET_BACKLOG * Acceptors div Sockets}.

%% The listen sockets of a listener that leaves the number to us. Each one's
%% acceptors take connections in at `high` priority, so in a flood they can
%% keep a scheduler busy. With a socket for each of 10 acceptors on 12
%% schedulers, the p99 of clients already connected was 100 ms in a flood.
%% With 2 sockets it was 4 ms, and clients that reconnect were served as fast
%% as with 10. A larger machine needs more: 64 schedulers get 10, one per
%% acceptor. Exported for a direct test.
-doc false.
-spec auto_listen_sockets(Acceptors :: pos_integer(), Schedulers :: pos_integer()) ->
    pos_integer().
auto_listen_sockets(Acceptors, Schedulers) ->
    min(Acceptors, max(1, Schedulers div ?SCHEDULERS_PER_LISTEN_SOCKET)).

%% Common Test builds let a test set another number, to cover a large machine
%% on a small one.
-spec schedulers() -> pos_integer().
-ifdef(COMMON_TEST).
schedulers() ->
    persistent_term:get(?SCHEDULERS_KEY, erlang:system_info(schedulers_online)).
-else.
schedulers() ->
    erlang:system_info(schedulers_online).
-endif.

%% Bind the listen sockets. More than one share the port (`Sharing`), and
%% then the kernel no longer keeps a second listener off it: that one would
%% join these sockets and take a share of their connections. So the listener
%% first makes sure that it is alone on the port (`roadrunner_port_claim`),
%% unless the caller wants the port shared (`reuseport`).
-spec open_listen_sockets(
    inet:port_number(),
    opts(),
    [http1 | http2, ...],
    port_sharing(),
    pos_integer()
) ->
    {ok, [roadrunner_transport:socket(), ...]} | {error, term()}.
open_listen_sockets(Port, #{reuseport := true} = Opts, Protocols, Sharing, NumSockets) ->
    open_more_listen_sockets(Port, Opts, Protocols, Sharing, NumSockets, []);
open_listen_sockets(Port, Opts, Protocols, _Sharing, 1) ->
    open_more_listen_sockets(Port, Opts, Protocols, none, 1, []);
open_listen_sockets(Port, Opts, Protocols, Sharing, NumSockets) ->
    %% The first listen socket claims the port if it can be told apart from
    %% the kernel's other ones. Where it cannot, a socket of its own holds the
    %% port until the listen sockets are bound, and a client that reaches it
    %% in that moment is reset.
    ClaimsItself = is_listed_socket(Opts),
    Open = fun(Free) -> open_claim(ClaimsItself, Free, Opts, Protocols, Sharing) end,
    case roadrunner_port_claim:claim(tcp, Port, bind_opts(Opts, []), Open) of
        {ok, Free, Claim} when ClaimsItself ->
            open_more_listen_sockets(
                Free, Opts, Protocols, Sharing, NumSockets - 1, [{gen_tcp, Claim}]
            );
        {ok, Free, Claim} ->
            Opened = open_more_listen_sockets(Free, Opts, Protocols, Sharing, NumSockets, []),
            ok = gen_tcp:close(Claim),
            Opened;
        {error, unproven} ->
            case Opts of
                #{num_listen_sockets := Set} when is_integer(Set) ->
                    {error, {listener_opt_conflict, num_listen_sockets, Set, needs_reuseport}};
                #{} ->
                    ok = notice_one_socket(tcp),
                    open_listen_sockets(Port, Opts, Protocols, none, 1)
            end;
        {error, _} = Error ->
            Error
    end.

%% Whether the listen sockets can be found in the kernel's list, which takes
%% their file descriptor: `ssl` does not give it out, nor does `inet` on the
%% `socket` backend. Behind the PROXY protocol the listen sockets of a TLS
%% listener are plain ones.
-spec is_listed_socket(opts()) -> boolean().
is_listed_socket(Opts) ->
    Plain = not is_map_key(tls, Opts) orelse maps:get(proxy_protocol, Opts, false),
    Plain andalso inet_backend() =:= inet.

%% The socket that claims the port: the first listen socket, or one that only
%% holds the port.
-spec open_claim(
    IsListenSocket :: boolean(),
    inet:port_number(),
    opts(),
    [http1 | http2, ...],
    port_sharing()
) -> {ok, gen_tcp:socket()} | {error, term()}.
open_claim(true, Port, Opts, Protocols, Sharing) ->
    maybe
        {ok, {gen_tcp, Socket}} ?= open_listen_socket(Port, Opts, Protocols, Sharing),
        {ok, Socket}
    end;
open_claim(false, Port, Opts, _Protocols, Sharing) ->
    gen_tcp:listen(Port, [{inet_backend, inet}, Sharing | bind_opts(Opts, [{reuseaddr, true}])]).

%% Bind `N` more sockets to `Port`. The first one gets a free port for 0, and
%% the rest that one. A failure closes the ones already bound, so a listener
%% that fails to start holds none of them.
-spec open_more_listen_sockets(
    inet:port_number(),
    opts(),
    [http1 | http2, ...],
    port_sharing(),
    non_neg_integer(),
    [roadrunner_transport:socket()]
) -> {ok, [roadrunner_transport:socket()]} | {error, term()}.
open_more_listen_sockets(_Port, _Opts, _Protocols, _Sharing, 0, Bound) ->
    {ok, Bound};
open_more_listen_sockets(Port, Opts, Protocols, Sharing, N, Bound) ->
    case open_listen_socket(Port, Opts, Protocols, Sharing) of
        {ok, LSocket} ->
            {ok, BoundPort} = roadrunner_transport:port(LSocket),
            open_more_listen_sockets(BoundPort, Opts, Protocols, Sharing, N - 1, [LSocket | Bound]);
        {error, _} = Error ->
            _ = [ok = roadrunner_transport:close(S) || S <- Bound],
            Error
    end.

%% Several sockets were wanted and could share the port, but this system does
%% not show who else shares it (`roadrunner_port_claim`), so the listener
%% binds one, where the kernel guards the port.
-spec notice_one_socket(tcp | http3) -> ok.
notice_one_socket(Transport) ->
    logger:notice(#{
        msg =>
            "roadrunner_listener binds one socket: this system does not show whether another "
            "server shares the port, set reuseport to true to bind several",
        listener_name => listener_name(),
        transport => Transport
    }).

%% The HTTP/3 certificate, chain and key, when the listener serves HTTP/3, and the files
%% they came from.
-spec quic_cert([protocol(), ...], opts()) ->
    {{roadrunner_quic_cert:cert(), roadrunner_quic_cert:store()} | undefined, quic_cert_files()}.
quic_cert(Protocols, Opts) ->
    case lists:member(http3, Protocols) of
        false ->
            {undefined, none};
        true ->
            #{tls := UserTlsOpts} = Opts,
            Look = roadrunner_quic_cert:look(UserTlsOpts),
            Cert = roadrunner_quic_cert:load(UserTlsOpts),
            Store = roadrunner_quic_cert:new_store(Cert),
            Files =
                case Look of
                    none -> none;
                    Seen -> {Store, roadrunner_secret:new(UserTlsOpts), Seen}
                end,
            {{Cert, Store}, Files}
    end.

%% `ssl` looks as often whether a file of its own changed.
-spec look_at_certificate_later(quic_cert_files()) -> ok.
look_at_certificate_later(none) ->
    ok;
look_at_certificate_later({_Store, _TlsOpts, _Seen}) ->
    _ = erlang:send_after(?LOOK_AT_CERTIFICATE, self(), look_at_certificate),
    ok.

%% Start the native QUIC listener pool roadrunner owns when `http3` is
%% requested. `roadrunner_quic_listener_sup` is a self-contained supervisor
%% (no OTP application to boot; `crypto` + `ssl` are already up as roadrunner's
%% own deps), started directly by this gen_server via `start_quic_pool/2`.
%% Each accepted QUIC connection is handed to a fresh
%% `roadrunner_conn_loop_http3` owner via the arity-1 `connection_handler`; the
%% listener then transfers ownership to the returned pid. `http3` having been
%% validated to require `tls`, the `tls` opt is always present here.
-spec start_quic(
    inet:port_number(),
    {roadrunner_quic_cert:cert(), roadrunner_quic_cert:store()} | undefined,
    opts(),
    roadrunner_conn:proto_opts(),
    roadrunner_quic_listener:accept_gate(),
    atomics:atomics_ref()
) -> {ok, pid() | undefined} | {error, term()}.
start_quic(_Port, undefined, _Opts, _ProtoOpts, _AcceptGate, _DroppedDatagrams) ->
    {ok, undefined};
start_quic(Port, {QuicCert, Store}, Opts, ProtoOpts, AcceptGate, DroppedDatagrams) ->
    {Cert, CertChain, Signer} = QuicCert,
    Handler = fun(ConnPid) -> roadrunner_conn_loop_http3:start(ConnPid, ProtoOpts) end,
    %% Start a POOL of reuseport listeners (the native pool sup enables
    %% SO_REUSEPORT when there is more than one listener and shares one
    %% connection registry across them) so inbound demux parallelizes
    %% across cores rather than funnelling through one listener process.
    %% `roadrunner_quic_listener_sup:start_link` links the pool supervisor to
    %% this gen_server for shared fate; an `init`-time bind failure
    %% comes back as `{error, _}` from the synchronous start (so
    %% `init/1` can still close the already-opened TCP socket).
    %% A reuseport pool needs a CONCRETE port: binding port 0 on
    %% each listener would hand out a different ephemeral port. So
    %% one socket claims the port first, a free one for port 0
    %% (`claim_quic_port/3`), and closes once the pool has bound it.
    #proto_opts{
        http3_listeners = Wanted,
        http3_max_streams_bidi = MaxStreamsBidi,
        keep_alive_timeout = KeepAliveTimeout,
        max_clients = MaxClients,
        tls_handshake_timeout = HandshakeTimeout
    } = ProtoOpts,
    maybe
        {ok, QuicPort, Listeners, Claim} ?= claim_quic_port(Port, Wanted, Opts),
        PoolOpts = #{
            cert => Cert,
            signer => Signer,
            cert_chain => CertChain,
            cert_store => Store,
            alpn => [~"h3"],
            max_streams_bidi => MaxStreamsBidi,
            %% As on HTTP/2, at least 1 s: 0 means "no keep-alive wait" on
            %% HTTP/1.1, but a QUIC max_idle_timeout of 0 means no limit.
            max_idle_timeout => max(KeepAliveTimeout, ?MIN_QUIC_IDLE_TIMEOUT),
            connection_handler => Handler,
            pool_size => Listeners - 1,
            %% In manual body mode a request stream's credit is granted
            %% as its handler reads the body, not as the body arrives.
            stream_credit => stream_credit(ProtoOpts),
            send_stall => send_stall(ProtoOpts),
            send_timeout => send_timeout(Opts),
            accept_gate => AcceptGate,
            dropped_datagrams => DroppedDatagrams,
            %% A client whose address is not validated costs a handshake's
            %% computation, and may hold its slot for the whole handshake
            %% timeout, without being at the address it names. So only so many
            %% of them may start without finishing, and never more than a quarter
            %% of `max_clients` in that timeout: further ones are asked to
            %% validate their address first (a Retry, RFC 9000 §8.1.2).
            max_unvalidated => {
                min(Listeners * ?UNVALIDATED_PER_LISTENER, max(1, MaxClients div 4)),
                max(?UNVALIDATED_PERIOD, HandshakeTimeout)
            },
            conn_opts => #{
                busy_heap => busy_quic_heap(ProtoOpts),
                hibernate_after => roadrunner_conn:hibernate_wait(ProtoOpts)
            }
        },
        %% Bind the QUIC pool like the TCP socket when `ip`,
        %% `ipv6_v6only` and `reuseport` are set, so an h3 listener
        %% honors them too.
        PoolOptsIp = maps:merge(PoolOpts, maps:with([ip, ipv6_v6only, reuseport], Opts)),
        Res = start_quic_pool(QuicPort, with_quic_secret(Opts, PoolOptsIp)),
        ok = close_quic_claim(Claim),
        Res
    end.

%% The most heap a busy QUIC connection's process works on: `handler_spawn`'s
%% `heap_floor` holds for it, and a `max_heap_size` there turns that off, as for
%% every other process, though the options themselves do not reach this one.
-spec busy_quic_heap(roadrunner_conn:proto_opts()) -> pos_integer() | undefined.
busy_quic_heap(#proto_opts{heap_floor = HeapFloor, handler_spawn_opts = SpawnOpts}) ->
    case roadrunner_stream_worker:max_heap_size_set(SpawnOpts) of
        true -> undefined;
        false -> HeapFloor
    end.

%% The `{http3, #{secret := _}}` secret (validated with the rest of the
%% http3 opts) goes to the QUIC pool straight from the listener opts. It is
%% kept out of the flattened proto opts, which every connection process
%% holds and a crash report would print.
-spec with_quic_secret(opts(), map()) -> map().
with_quic_secret(#{protocols := Protocols}, PoolOpts) ->
    case lists:keyfind(http3, 1, Protocols) of
        {http3, #{secret := Secret}} -> PoolOpts#{secret => roadrunner_secret:new(Secret)};
        _ -> PoolOpts
    end.

-spec stream_credit(roadrunner_conn:proto_opts()) -> on_receipt | on_read.
stream_credit(#proto_opts{body_buffering = manual}) -> on_read;
stream_credit(_ProtoOpts) -> on_receipt.

%% A response the client grants no credit for is cancelled, which RFC 9114
%% §4.1.1 has H3_REQUEST_CANCELLED for.
-spec send_stall(roadrunner_conn:proto_opts()) -> roadrunner_quic_conn_state:send_stall().
send_stall(#proto_opts{http3_send_stall_timeout = infinity}) -> infinity;
send_stall(#proto_opts{http3_send_stall_timeout = Timeout}) -> {Timeout, ?H3_REQUEST_CANCELLED}.

%% The pool is a supervisor, so it can only be `start_link`ed - which
%% makes this gen_server its parent (the pool then lives as long as the
%% listener, and they share fate). The listener traps exits (`init/1`), so
%% a bind failure surfaces as `{error, _}` rather than the supervisor's
%% startup EXIT killing it, and `init/1` then stops.
-spec start_quic_pool(inet:port_number(), map()) -> {ok, pid()} | {error, term()}.
start_quic_pool(Port, PoolOpts) ->
    roadrunner_quic_listener_sup:start_link(Port, PoolOpts).

%% The port the QUIC pool binds, how many listeners it gets, and the socket
%% that holds the port until they are bound (`undefined` when there is none).
%%
%% Several listeners share the port, so the pool first makes sure that it is
%% alone on it, as the TCP sockets do (`open_listen_sockets/5`). A second
%% server that joined them would get packets of the first one's connections.
%% A single listener binds the port itself, where the kernel guards it, and
%% picks a free one for port 0. So does the pool on a system that does not
%% spread a port's packets over its sockets.
-spec claim_quic_port(inet:port_number(), pos_integer(), opts()) ->
    {ok, inet:port_number(), pos_integer(), gen_udp:socket() | undefined} | {error, term()}.
claim_quic_port(0, Wanted, #{reuseport := true} = Opts) ->
    maybe
        {ok, Free} ?= roadrunner_port_claim:free_port(udp, 0, bind_opts(Opts, [])),
        {ok, Free, Wanted, undefined}
    end;
claim_quic_port(Port, Wanted, #{reuseport := true}) ->
    {ok, Port, Wanted, undefined};
claim_quic_port(Port, Wanted, Opts) ->
    case port_sharing() of
        Sharing when Sharing =:= none; Wanted =:= 1 ->
            {ok, Port, 1, undefined};
        Sharing ->
            BindOpts = bind_opts(Opts, []),
            Open = fun(Free) ->
                gen_udp:open(Free, [{inet_backend, inet}, {active, false}, Sharing | BindOpts])
            end,
            case roadrunner_port_claim:claim(udp, Port, BindOpts, Open) of
                {ok, Free, Claim} -> {ok, Free, Wanted, Claim};
                {error, unproven} -> unproven_quic_port(Port, Opts);
                {error, _} = Error -> Error
            end
    end.

%% This system does not show who else shares the port: a listener count the
%% caller set fails the start, the default becomes one listener.
-spec unproven_quic_port(inet:port_number(), opts()) ->
    {ok, inet:port_number(), 1, undefined} | {error, term()}.
unproven_quic_port(Port, #{protocols := Protocols}) ->
    case lists:keyfind(http3, 1, Protocols) of
        {http3, #{listeners := Set}} ->
            Entry = {http3, #{listeners => Set}},
            {error, {listener_opt_conflict, protocols, Entry, needs_reuseport}};
        _ ->
            ok = notice_one_socket(http3),
            {ok, Port, 1, undefined}
    end.

-spec close_quic_claim(gen_udp:socket() | undefined) -> ok.
close_quic_claim(undefined) -> ok;
close_quic_claim(Claim) -> gen_udp:close(Claim).

%% The bound port comes from whichever transport owns it. TCP wins when
%% present (co-listen reuses the same number for UDP); an HTTP/3-only
%% listener reads it back from the QUIC listener. A Unix domain socket has
%% no port: `0`, the `port` it was given.
-spec bound_port(opts(), [roadrunner_transport:socket(), ...] | none, pid() | undefined) ->
    inet:port_number().
bound_port(#{ip := {local, _}}, _LSockets, _QuicListener) ->
    0;
bound_port(_Opts, none, QuicPool) ->
    quic_pool_port(QuicPool);
bound_port(_Opts, [LSocket | _], _QuicListener) ->
    {ok, BoundPort} = roadrunner_transport:port(LSocket),
    BoundPort.

%% Every listener in the pool shares the one UDP port.
-spec quic_pool_port(pid()) -> inet:port_number().
quic_pool_port(QuicPool) ->
    [Listener | _] = roadrunner_quic_listener_sup:get_listeners(QuicPool),
    roadrunner_quic_listener:get_port(Listener).

%% Only an `http3` listener has a QUIC accept gate, so a TCP-only listener
%% never loads `roadrunner_quic_listener`: startup time is dominated by
%% code loading.
-spec new_quic_accept_gate([protocol(), ...]) ->
    roadrunner_quic_listener:accept_gate() | undefined.
new_quic_accept_gate(Protocols) ->
    case lists:member(http3, Protocols) of
        true -> roadrunner_quic_listener:new_accept_gate();
        false -> undefined
    end.

-spec close_quic_accept_gate(roadrunner_quic_listener:accept_gate() | undefined) -> ok.
close_quic_accept_gate(undefined) -> ok;
close_quic_accept_gate(Gate) -> roadrunner_quic_listener:close_accept_gate(Gate).

-spec close_tcp(
    roadrunner_secret:t([roadrunner_transport:socket(), ...] | none | closed), unix_socket_file()
) -> ok.
close_tcp(LSockets, UnixFile) ->
    roadrunner_redact:with_secret(LSockets, fun(Opened) -> close_sockets(Opened, UnixFile) end).

-spec close_sockets([roadrunner_transport:socket(), ...] | none | closed, unix_socket_file()) ->
    ok.
close_sockets(NoSockets, _UnixFile) when NoSockets =:= none; NoSockets =:= closed ->
    ok;
close_sockets(LSockets, UnixFile) ->
    _ = [ok = roadrunner_transport:close(LSocket) || LSocket <- LSockets],
    remove_unix_socket(UnixFile).

%% Wait for processes to end, `Ms` milliseconds at most. Exported for a direct
%% test.
%%
%% A stop waits for its acceptors so, as a drain hears of it when they end
%% (`linked_exit/3`). Each ends at its next accept once its listen socket is
%% closed, and has by then registered every connection it took
%% (`roadrunner_conn_loop:start/2`), so what is sent to the registry afterwards
%% reaches them all.
-doc false.
-spec await_ends([pid()], non_neg_integer()) -> ok.
await_ends(Pids, Ms) ->
    Refs = [monitor(process, Pid) || Pid <- Pids],
    await_ends_until(Refs, erlang:monotonic_time(millisecond) + Ms).

-spec await_ends_until([reference()], integer()) -> ok.
await_ends_until([], _Deadline) ->
    ok;
await_ends_until([Ref | Refs], Deadline) ->
    receive
        {'DOWN', Ref, process, _Pid, _Reason} -> ok
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        true = demonitor(Ref, [flush])
    end,
    await_ends_until(Refs, Deadline).

%% The connections waiting in the queues of all listen sockets, how many fit
%% there, and how many the kernel dropped at them. None once they are closed (a
%% drain), or for an HTTP/3-only listener, which has none.
-spec waiting([roadrunner_transport:socket(), ...] | closed | none, {atom(), atom()}) ->
    {Waiting :: told(), Most :: told(), Dropped :: told()}.
waiting([_ | _] = LSockets, OsType) ->
    {Waiting, Most, Dropped} = lists:unzip3([queue(LSocket, OsType) || LSocket <- LSockets]),
    {all_told(Waiting), all_told(Most), all_told(Dropped)};
waiting(NoSockets, _OsType) when NoSockets =:= closed; NoSockets =:= none ->
    {0, 0, 0}.

-spec queue(roadrunner_transport:socket(), {atom(), atom()}) ->
    {Waiting :: told(), Most :: told(), Dropped :: told()}.
queue(LSocket, OsType) ->
    case roadrunner_transport:listen_queue(LSocket, OsType) of
        {Waiting, Most} ->
            {Waiting, Most, roadrunner_transport:listen_drops(LSocket, OsType)};
        undefined ->
            {undefined, undefined, undefined}
    end.

%% The sum, if every socket told its part: a drain can close them while they
%% are read.
-spec all_told([told()]) -> told().
all_told(Counts) ->
    case lists:member(undefined, Counts) of
        true -> undefined;
        false -> lists:sum(Counts)
    end.

%% The file a Unix domain socket listener made at its path when it bound,
%% as `{Path, Inode, Device}`, so that closing removes that file and no
%% other: a server that took the path over meanwhile (one that removes the
%% file and binds again, as a redeploy can) keeps its own. `undefined` for
%% any other listener, and for an abstract socket (a path that starts with
%% a zero byte, Linux), which has no file.
-spec unix_socket_file(unchecked_opts()) -> unix_socket_file().
unix_socket_file(#{ip := {local, <<0, _/binary>>}}) ->
    undefined;
unix_socket_file(#{ip := {local, [0 | _]}}) ->
    undefined;
unix_socket_file(#{ip := {local, Path}}) ->
    {ok, #file_info{inode = Inode, major_device = Device}} = file:read_link_info(Path),
    {Path, Inode, Device};
unix_socket_file(#{}) ->
    undefined.

%% A Unix domain socket's file outlives its socket, and would make the
%% next listener on its path fail with `eaddrinuse`. The listener made it
%% when it bound, so it removes it once its socket is closed, while the file
%% at the path is still that one, and never before it binds: a file there
%% may be another server's live socket.
-spec remove_unix_socket(unix_socket_file()) -> ok.
remove_unix_socket({Path, Inode, Device}) ->
    case file:read_link_info(Path) of
        {ok, #file_info{inode = Inode, major_device = Device}} ->
            _ = file:delete(Path),
            ok;
        {_, _} ->
            ok
    end;
remove_unix_socket(undefined) ->
    ok.

%% `graceful_drain => false` leaves no registry to find a killed conn in. So
%% the reaper is off on such a listener, and asking for it explicitly there
%% is a conflict rather than a silent no-op.
-spec setup_reconciliation(opts()) -> disabled | #{interval := pos_integer()}.
setup_reconciliation(#{graceful_drain := false, slot_reconciliation := Explicit}) when
    Explicit =/= disabled
->
    error({listener_opt_conflict, slot_reconciliation, Explicit, no_drain_registry});
setup_reconciliation(#{graceful_drain := false}) ->
    disabled;
setup_reconciliation(#{slot_reconciliation := disabled}) ->
    disabled;
setup_reconciliation(#{slot_reconciliation := #{interval := IntervalMs}}) when
    is_integer(IntervalMs), IntervalMs > 0
->
    arm_reconciliation(IntervalMs);
setup_reconciliation(#{slot_reconciliation := Other}) ->
    error({invalid_listener_opt, slot_reconciliation, Other});
setup_reconciliation(_Opts) ->
    arm_reconciliation(?DEFAULT_SLOT_RECONCILIATION_INTERVAL).

-spec arm_reconciliation(pos_integer()) -> #{interval := pos_integer()}.
arm_reconciliation(IntervalMs) ->
    _ = erlang:send_after(IntervalMs, self(), reconcile_slots),
    #{interval => IntervalMs}.

%% Arm the periodic per-peer rate-limit bucket sweep when the guard is on. Like
%% `setup_reconciliation`, the `erlang:send_after` timer auto-cancels when the
%% listener exits, so there is no `terminate/2` cleanup; the ETS table dies with
%% its owner (this gen_server) for the same reason.
-spec setup_rate_limit_sweep(roadrunner_conn:proto_opts()) -> ok.
setup_rate_limit_sweep(#proto_opts{rate_limit = #{sweep_interval := IntervalMs}}) ->
    _ = erlang:send_after(IntervalMs, self(), rate_limit_sweep),
    ok;
setup_rate_limit_sweep(_ProtoOpts) ->
    ok.

%% Compile + publish to `persistent_term` once, at listener start. The
%% conn reads via `persistent_term:get/1` on every request, so the
%% lookup is O(1) and the table is shared across all conns of this
%% listener without copying. A table with a route `rate_limit` gets its
%% bucket store first (`new_route_buckets/2`), returned for the state. A
%% store an earlier listener of this name left behind (one whose start
%% failed ends without `terminate/2`) is dropped rather than reused: its
%% table died with that listener. The routes with a `max_concurrent_requests`
%% get their keepers first, also returned for the state, with the keys of
%% their ceilings in table order.
-spec publish_routes(atom(), opts(), roadrunner_conn:proto_opts()) ->
    {ets:table() | undefined, #{ceiling_key() => #route_keeper{}}, [ceiling_key()]}.
publish_routes(ListenerName, #{routes := Routes} = Opts, ProtoOpts) when is_list(Routes) ->
    ok =
        case check_route_queues(Routes, ProtoOpts) of
            ok -> ok;
            {error, Reason} -> error(Reason)
        end,
    Specs = route_ceilings(Routes, ProtoOpts),
    {Keepers, _Started} = start_route_keepers(Specs, #{}),
    Compiled = roadrunner_router:compile(
        Routes,
        maps:get(middlewares, Opts, []),
        maps:get(body_buffering, Opts, auto),
        route_ceiling_counts(Specs, Keepers, ListenerName)
    ),
    RouteBuckets =
        case route_rate_limited(Routes) of
            true ->
                new_route_buckets(ListenerName, ProtoOpts);
            false ->
                _ = persistent_term:erase({roadrunner_route_rate_limit, ListenerName}),
                undefined
        end,
    persistent_term:put({roadrunner_routes, ListenerName}, Compiled),
    {RouteBuckets, Keepers, [Key || {Key, _Max, _Mode} <- Specs]};
publish_routes(ListenerName, _Opts, _ProtoOpts) ->
    %% A run killed before this one, which ran no cleanup, may have left its
    %% routes and their bucket store published under the name.
    _ = persistent_term:erase({roadrunner_routes, ListenerName}),
    _ = persistent_term:erase({roadrunner_route_rate_limit, ListenerName}),
    {undefined, #{}, []}.

%% The routes' ceilings, with a queue's `timeout` defaulting to the
%% listener's `request_timeout` (at least 1 ms), as for the listener's own
%% queue.
-spec route_ceilings(roadrunner_router:routes(), roadrunner_conn:proto_opts()) ->
    [
        {
            ceiling_key(),
            pos_integer(),
            {shed, #{retry_after := pos_integer()}}
            | {queue, #{max_queued := pos_integer(), timeout := pos_integer()}}
        }
    ].
route_ceilings(Routes, #proto_opts{request_timeout = RequestTimeout}) ->
    [
        {Key, Max, queue_timeout(Mode, max(RequestTimeout, 1))}
     || {Key, Max, Mode} <- roadrunner_router:ceilings(Routes)
    ].

-spec queue_timeout(
    {shed, #{retry_after := pos_integer()}}
    | {queue, #{max_queued := pos_integer(), timeout => pos_integer()}},
    pos_integer()
) ->
    {shed, #{retry_after := pos_integer()}}
    | {queue, #{max_queued := pos_integer(), timeout := pos_integer()}}.
queue_timeout({queue, Queue}, RequestTimeout) ->
    {queue, maps:merge(#{timeout => RequestTimeout}, Queue)};
queue_timeout(Shed, _RequestTimeout) ->
    Shed.

%% Start a keeper for each ceiling that has none yet, returning every
%% keeper and the keys of the new ones.
-spec start_route_keepers(
    [{ceiling_key(), pos_integer(), term()}], #{ceiling_key() => #route_keeper{}}
) -> {#{ceiling_key() => #route_keeper{}}, [ceiling_key()]}.
start_route_keepers(Specs, Keepers) ->
    lists:foldl(
        fun
            ({Key, _Max, _Mode}, {Acc, Started}) when is_map_key(Key, Acc) ->
                {Acc, Started};
            ({Key, Max, Mode}, {Acc, Started}) ->
                {Pid, Table, Counts} = roadrunner_route_keeper:new(Max, queue_depth(Mode), false),
                {Acc#{Key => #route_keeper{pid = Pid, table = Table, counts = Counts}}, [
                    Key | Started
                ]}
        end,
        {Keepers, []},
        Specs
    ).

%% How many requests a route's mode lets wait: none when it sheds.
-spec queue_depth({shed, map()} | {queue, #{max_queued := pos_integer()}}) -> non_neg_integer().
queue_depth({queue, #{max_queued := MaxQueued}}) -> MaxQueued;
queue_depth({shed, _Shed}) -> 0.

%% The ceilings the compiled routes carry, by key.
-spec route_ceiling_counts(
    [{ceiling_key(), pos_integer(), term()}], #{ceiling_key() => #route_keeper{}}, atom()
) -> #{ceiling_key() => roadrunner_route_keeper:ceiling()}.
route_ceiling_counts(Specs, Keepers, ListenerName) ->
    #{
        Key => roadrunner_route_keeper:ceiling(Table, Counts, Mode, ListenerName)
     || {Key, _Max, Mode} <- Specs,
        #route_keeper{table = Table, counts = Counts} <- [maps:get(Key, Keepers)]
    }.

%% Once a reload's table compiled: the routes it keeps take their new
%% ceiling and queue depth, one it brings back stops draining, and one it
%% dropped drains. A new route's keeper (`Started`) is already configured.
-spec settle_route_keepers(
    [{ceiling_key(), pos_integer(), term()}],
    #{ceiling_key() => #route_keeper{}},
    [ceiling_key()]
) -> #{ceiling_key() => #route_keeper{}}.
settle_route_keepers(Specs, Keepers, Started) ->
    Kept = #{Key => {Max, queue_depth(Mode)} || {Key, Max, Mode} <- Specs},
    maps:map(
        fun(Key, #route_keeper{pid = Pid, counts = Counts, draining = Draining} = Keeper) ->
            case {Kept, Draining} of
                {#{Key := Limits}, _} ->
                    ok = configure_route_keeper(lists:member(Key, Started), Pid, Counts, Limits),
                    ok = draining_route_keeper(Draining, false, Pid),
                    Keeper#route_keeper{draining = false};
                {#{}, false} ->
                    ok = roadrunner_route_keeper:set_draining(Pid, true),
                    Keeper#route_keeper{draining = true};
                {#{}, true} ->
                    Keeper
            end
        end,
        Keepers
    ).

-spec configure_route_keeper(
    boolean(), pid(), atomics:atomics_ref(), {pos_integer(), non_neg_integer()}
) -> ok.
configure_route_keeper(true, _Pid, _Counts, _Limits) ->
    ok;
configure_route_keeper(false, Pid, Counts, Limits) ->
    roadrunner_route_keeper:configure(Pid, Counts, Limits).

-spec draining_route_keeper(boolean(), boolean(), pid()) -> ok.
draining_route_keeper(Draining, Draining, _Pid) ->
    ok;
draining_route_keeper(_Was, Draining, Pid) ->
    roadrunner_route_keeper:set_draining(Pid, Draining).

%% Stop the route keepers a failed reload started. Each moves to
%% `route_stopping` until its exit arrives, when its table goes.
-spec stop_route_keepers([ceiling_key()], #state{}) -> #state{}.
stop_route_keepers(Keys, #state{route_keepers = Keepers, route_stopping = Stopping} = State) ->
    {Keepers1, Stopping1} = lists:foldl(
        fun(Key, {KeepersAcc, StoppingAcc}) ->
            #{Key := #route_keeper{pid = Pid, table = Table}} = KeepersAcc,
            true = exit(Pid, shutdown),
            {maps:remove(Key, KeepersAcc), StoppingAcc#{Pid => Table}}
        end,
        {Keepers, Stopping},
        Keys
    ),
    State#state{route_keepers = Keepers1, route_stopping = Stopping1}.

%% The route keeper `Pid` is, if any.
-spec route_keeper_key(pid(), #{ceiling_key() => #route_keeper{}}) -> {ok, ceiling_key()} | error.
route_keeper_key(Pid, Keepers) ->
    case [Key || Key := #route_keeper{pid = P} <- Keepers, P =:= Pid] of
        [Key] -> {ok, Key};
        [] -> error
    end.

%% A route queue waits while its request already holds a listener slot (on
%% HTTP/2 and HTTP/3 the connection takes that slot before the request is
%% routed), so the routes' queues and the requests they let run must leave
%% the listener's ceiling room for the other routes: were they to fill it, a
%% request to a cheap route would find no slot while every slot is held by
%% a request running on, or waiting for, an expensive one. With a finite
%% `max_concurrent_requests`, the sum over the queued routes of their
%% `max_concurrent_requests` and `max_queued` must stay below it. A shed
%% route waits for nothing.
-spec check_route_queues(roadrunner_router:routes(), roadrunner_conn:proto_opts()) ->
    ok | {error, {route_queues_reach_max_concurrent_requests, pos_integer(), pos_integer()}}.
check_route_queues(_Routes, #proto_opts{max_concurrent_requests = infinity}) ->
    ok;
check_route_queues(Routes, #proto_opts{max_concurrent_requests = Max}) ->
    case
        lists:sum([
            Running + Queued
         || {_Key, Running, {queue, #{max_queued := Queued}}} <- roadrunner_router:ceilings(Routes)
        ])
    of
        Held when Held >= Max ->
            {error, {route_queues_reach_max_concurrent_requests, Held, Max}};
        _Held ->
            ok
    end.

%% Whether any route sets its own `rate_limit`.
-spec route_rate_limited(roadrunner_router:routes()) -> boolean().
route_rate_limited(Routes) ->
    lists:any(
        fun
            (#{rate_limit := _}) -> true;
            (_Route) -> false
        end,
        Routes
    ).

%% Create the bucket store of the route rate limits and publish it, with
%% the counter its refusals add to, under the name the conns look it up by
%% (`roadrunner_route_rate_limit`). It is published before the routes
%% that use it, so no request matches such a route without it. Like the
%% listener's own store, the table is owned by this gen_server and dies with
%% it, and the sweep timer cancels itself.
-spec new_route_buckets(atom(), roadrunner_conn:proto_opts()) -> ets:table().
new_route_buckets(
    ListenerName, #proto_opts{rate_limited_counter = Counter, unix_socket = Unix}
) ->
    Table = ets:new(roadrunner_route_rate_limit, [set, public, {write_concurrency, auto}]),
    %% `Unix`: a Unix domain socket listener, whose requests with no client
    %% address share one bucket per route (`roadrunner_route_rate_limit`).
    persistent_term:put({roadrunner_route_rate_limit, ListenerName}, {Table, Counter, Unix}),
    _ = erlang:send_after(?ROUTE_RATE_LIMIT_SWEEP_INTERVAL, self(), route_rate_limit_sweep),
    Table.

%% Recover the registered name we were started with. `start_link/2` always
%% calls `gen_server:start_link({local, Name}, ...)` so the name is set
%% before `init/1` runs.
-spec listener_name() -> atom().
listener_name() ->
    {registered_name, Name} = process_info(self(), registered_name),
    Name.

-spec open_listen_socket(
    inet:port_number(), opts(), [http1 | http2, ...], port_sharing()
) -> {ok, roadrunner_transport:socket()} | {error, term()}.
open_listen_socket(Port, #{tls := _, proxy_protocol := true} = Opts, _Protocols, Share) ->
    %% TLS behind a PROXY-protocol balancer: the header arrives in plaintext
    %% before the ClientHello, so the listen socket is plain TCP and the conn
    %% reads the header off the raw stream, then upgrades the socket with the
    %% `tls_upgrade` options carried in proto_opts (`maybe_tls_upgrade/3`).
    roadrunner_transport:listen(
        Port, slice_sends(share(Share, base_listen_opts(Opts, validate_recv_buffer(Opts))))
    );
open_listen_socket(Port, #{tls := UserTlsOpts} = Opts, Protocols, Share) ->
    %% TLS path — caller supplies cert/key. ALPN is derived from the
    %% normalized `protocols` list (`http2` → `~"h2"`, `http1` →
    %% `~"http/1.1"`) unless the user supplied
    %% `alpn_preferred_protocols` explicitly, in which case the
    %% explicit value wins. Hardened defaults are layered underneath
    %% (user values win), and the standard transport options sit on
    %% top so accepted sockets behave like the plain-TCP variant.
    TlsOpts = roadrunner_transport:build_tls_opts(Protocols, UserTlsOpts),
    roadrunner_transport:listen_tls(
        Port,
        slice_sends(TlsOpts ++ share(Share, base_listen_opts(Opts, validate_recv_buffer(Opts))))
    );
open_listen_socket(Port, Opts, _Protocols, Share) ->
    %% Plain TCP. The legacy `inet_drv` backend (gen_tcp default) has
    %% lower per-call overhead than the OTP-27 `socket` backend on
    %% short-lived connections. fprof on `connection_storm` shows the
    %% `socket` backend's `prim_socket:is_supported_option` + the
    %% `maps:fold_1` walking it costs ~46% of per-conn own time
    %% (~106 lookups per connection). The new backend's
    %% async I/O wins are real for long-lived connections; revisit
    %% if/when the workload mix shifts there.
    %%
    %% A plain-TCP socket starts at `idle_recv_buffer` and its connection
    %% grows it to `recv_buffer` for a large request body (`maybe_grow/1`).
    roadrunner_transport:listen(
        Port, slice_sends(share(Share, base_listen_opts(Opts, idle_recv_buffer(Opts))))
    ).

%% `ListenOpts` with the option that shares the port with the listener's
%% other listen sockets (`port_sharing/2`), when there are others.
-spec share(port_sharing(), [Opt]) -> [Opt | port_sharing()].
share(none, ListenOpts) -> ListenOpts;
share(Sharing, ListenOpts) -> [Sharing | ListenOpts].

%% A listen socket's final options, the user's `tls` ones among them, once
%% they have turned on sliced sends where they carry the emulator's own
%% `send_timeout` (`roadrunner_transport:slice_sends/1`).
-spec slice_sends([Opt]) -> [Opt].
slice_sends(ListenOpts) ->
    ok = roadrunner_transport:slice_sends(ListenOpts),
    ListenOpts.

-spec base_listen_opts(opts(), pos_integer()) -> [gen_tcp:listen_option()].
base_listen_opts(Opts, Buffer) ->
    %% `nodelay` disables Nagle's algorithm on accepted sockets.
    %% RFC 9113 §5.2 doesn't mandate it, but every production h2
    %% server (nginx, h2o, cowboy, …) sets it because h2 responses
    %% emit multiple small frames per request (HEADERS + DATA),
    %% and Nagle holds the second write until the client ACKs the
    %% first — hitting Linux's 40 ms delayed-ACK timer and
    %% capping per-request latency at ~50 ms. h1 isn't affected
    %% (one `ssl:send/2` per response) but `nodelay` is the right
    %% default for any HTTP server.
    %%
    %% `backlog` overrides OTP's default of 5. With 5, a burst of
    %% concurrent connects (real apps, load tests, health-check
    %% storms) overflows the kernel listen queue and the new SYNs
    %% get dropped — `gen_tcp:connect` succeeds (kernel SYN-cookie
    %% path), then the first `send` returns `{error, closed}`
    %% because the conn was never queued for `accept`. The default is
    %% in `listen_sockets/4`, overridable via the `socket_backlog`
    %% listener opt. Linux clamps the effective value at
    %% `net.core.somaxconn` (typically 4096).
    %%
    %% `buffer` is the emulator's user-space buffer: how many bytes one
    %% read without a length (`recv(S, 0)`, every `{active, ...}`
    %% delivery) carries. The driver allocates it when a read is armed,
    %% before any data is there, and keeps it while the read waits, so
    %% every connection waiting to read holds one. It also keeps the
    %% buffers it frees on a small per-thread stack and hands any of them
    %% out again to a read asking for no more than its size, so lowering
    %% one socket's buffer after it has read with a larger one does not
    %% shrink what it holds: the size has to be small from the first
    %% read. A plain-TCP HTTP/1.1 socket therefore starts at
    %% `idle_recv_buffer` (4 KB), which holds a typical request head, and
    %% grows to `recv_buffer` (64 KB) for good the first time a larger body
    %% is on its way (`roadrunner_conn_loop:grow_buffer/3`): a connection
    %% that only sees small requests holds 4 KB instead of 64 KB while it
    %% waits, and uploads read as before. A connection whose request head
    %% did not fit grows to 16 KB for the heads that follow
    %% (`roadrunner_conn_loop:grow_for_head/1`). Exact-length body reads,
    %% which would let every connection stay small, measured 7% slower
    %% on a streamed upload: the driver hands nothing over until the
    %% whole length is in. A prior-knowledge h2c socket, which reads
    %% `{active, N}`, starts small too and grows at its first DATA
    %% payload (`roadrunner_conn_loop_http2:grow_buffer/3`): a fixed 16 KB
    %% cut HTTP/2 upload throughput by about a quarter. A TLS socket keeps
    %% `recv_buffer`: its TLS connection process leaves it unarmed while
    %% idle, so an idle TLS connection holds no read buffer anyway. See
    %% `erlang/otp#9423` and `ninenines/cowlib#143` for the upstream
    %% context.
    {OsType, OsVersion} = listen_os(),
    Base = [
        binary,
        {active, false},
        {reuseaddr, true},
        {packet, raw},
        {backlog, backlog(Opts, inet_backend())}
        | nodelay(
            Opts,
            kernel_recv_buffer(Opts, [{buffer, Buffer} | send_opts(Opts, OsType, OsVersion)])
        )
    ],
    %% Both `gen_tcp:listen/2` and `ssl:listen/2` accept the bind
    %% options, and the TLS path builds on this list, so a loopback bind
    %% covers HTTP and HTTPS alike.
    bind_opts(Opts, Base).

%% `SocketOpts` with `nodelay`, except on a Unix domain socket: it has no TCP
%% options. Erlang's `inet` backend drops them there without a word, and the
%% `socket` one fails the listen with `enotsup`.
-spec nodelay(opts(), [Opt]) -> [Opt | {nodelay, true}].
nodelay(#{ip := {local, _}}, SocketOpts) -> SocketOpts;
nodelay(_Opts, SocketOpts) -> [{nodelay, true} | SocketOpts].

%% `inet_drv` reads the backlog as 16 bits and would take 65536 for 0, a
%% listen socket without a queue, so it gets the most it can pass on. The
%% `socket` backend takes any.
-doc false.
-spec backlog(opts(), inet | socket) -> pos_integer().
backlog(Opts, inet) ->
    min(maps:get(socket_backlog, Opts, ?DEFAULT_SOCKET_BACKLOG), 65535);
backlog(Opts, socket) ->
    maps:get(socket_backlog, Opts, ?DEFAULT_SOCKET_BACKLOG).

%% The backend `gen_tcp` runs on. The `kernel` parameter sets it, where every
%% value but `socket` means `inet`, as for `gen_tcp` itself.
-doc false.
-spec inet_backend() -> inet | socket.
inet_backend() ->
    case application:get_env(kernel, inet_backend) of
        {ok, socket} -> socket;
        _ -> inet
    end.

%% `SocketOpts` with the `recbuf` the `kernel_recv_buffer` opt sets, when
%% set; every accepted socket inherits it from the listen socket. The inet
%% `buffer` keeps its size: `recbuf` raises it only on a socket whose
%% `buffer` was never set, and these listen options always set it.
-spec kernel_recv_buffer(unchecked_opts(), [Opt]) -> [Opt | {recbuf, positive_limit()}].
kernel_recv_buffer(Opts, SocketOpts) ->
    case Opts of
        #{kernel_recv_buffer := N} when is_integer(N), N >= 1, N =< ?MAX_LIMIT ->
            [{recbuf, N} | SocketOpts];
        #{kernel_recv_buffer := Bad} ->
            error({invalid_listener_opt, kernel_recv_buffer, Bad});
        #{} ->
            SocketOpts
    end.

%% The system the listener runs on, as `os:type/0` and `os:version/0` give
%% it. Common Test builds let a test set another under `?LISTEN_OS_KEY` to
%% start a listener with the send options of that system; other builds
%% have no such key (only `rebar3 ct` defines `COMMON_TEST`).
-spec listen_os() -> {{atom(), atom()}, os_version()}.
-ifdef(COMMON_TEST).
listen_os() ->
    case persistent_term:get(?LISTEN_OS_KEY, undefined) of
        undefined -> {os:type(), os:version()};
        Os -> Os
    end.
-else.
listen_os() ->
    {os:type(), os:version()}.
-endif.

%% The options that bound what a connection holds for a client that reads
%% slowly or not at all. `send_timeout` is the kernel's `TCP_USER_TIMEOUT`
%% on a Linux that closes a client that stops reading with it (see
%% send_timeout_by/2): the kernel closes a connection whose queued data has
%% waited that long behind a closed receive window, or whose sent data that
%% long for its acknowledgement, which covers `sendfile` too and costs
%% nothing per write. The emulator's own `send_timeout` arms a timer each
%% time a write finds the socket's queue full, which measured 5% more CPU
%% on a 110 KB page, so it is set only where the kernel option is missing
%% or does not close such a client; there a send that waits that long fails
%% and closes the socket (`send_timeout_close`), and large sends go out in
%% slices (`roadrunner_transport:slice_sends/1`). `max_unsent_bytes` is the
%% kernel's `TCP_NOTSENT_LOWAT`: a write waits while more than this is queued
%% in the kernel and not sent yet. Without it the kernel grows a socket's
%% send buffer to megabytes and fills it for a client that does not read (a
%% static file of a few hundred KB sat in the kernel whole for each such
%% connection). Bytes in flight are not counted, so a client that reads at
%% full speed is not slowed. Accepted sockets inherit both from the listen
%% socket. Both kernel options are TCP's, so on a Unix domain socket the
%% emulator enforces `send_timeout`, whatever the system, and the kernel's
%% own fixed socket buffer bounds what is unsent.
-doc false.
-spec send_opts(opts(), {atom(), atom()}, os_version()) -> [gen_tcp:option()].
send_opts(#{ip := {local, _}} = Opts, _OsType, _OsVersion) ->
    send_timeout_opts(send_timeout(Opts), emulator, []);
send_opts(Opts, OsType, OsVersion) ->
    send_timeout_opts(
        send_timeout(Opts),
        send_timeout_by(OsType, OsVersion),
        unsent_opts(max_unsent_bytes(Opts), OsType)
    ).

%% Who enforces `send_timeout`. Linux 5.1 to 5.10.10 and 5.4.0 to 5.4.92
%% have `TCP_USER_TIMEOUT` but do not close a client that acknowledges
%% data while it reads none (a zero receive window); kernel commit
%% 9d9b1ee0b2d1 fixed it in 5.11, 5.10.11 and 5.4.93. A Linux not known
%% to have the fix, a distribution kernel reporting only its base version
%% among them, sets both, so the emulator closes that client; the emulator
%% alone everywhere else.
-spec send_timeout_by({atom(), atom()}, os_version()) -> send_timeout_by().
send_timeout_by({unix, linux}, Version) when is_tuple(Version), Version >= {5, 11, 0} -> kernel;
send_timeout_by({unix, linux}, {5, 10, Release}) when Release >= 11 -> kernel;
send_timeout_by({unix, linux}, {5, 4, Release}) when Release >= 93 -> kernel;
send_timeout_by({unix, linux}, _Version) -> both;
send_timeout_by(_OsType, _Version) -> emulator.

%% `TCP_USER_TIMEOUT` is Linux's option 18, at the TCP level (6).
-spec send_timeout_opts(positive_limit_or_infinity(), send_timeout_by(), [gen_tcp:option()]) ->
    [gen_tcp:option()].
send_timeout_opts(infinity, _By, Rest) ->
    Rest;
send_timeout_opts(Timeout, kernel, Rest) ->
    [{raw, 6, 18, <<Timeout:32/native>>} | Rest];
send_timeout_opts(Timeout, emulator, Rest) ->
    [{send_timeout, Timeout}, {send_timeout_close, true} | Rest];
send_timeout_opts(Timeout, both, Rest) ->
    [
        {raw, 6, 18, <<Timeout:32/native>>},
        {send_timeout, Timeout},
        {send_timeout_close, true}
        | Rest
    ].

%% `TCP_NOTSENT_LOWAT` is Linux's option 25 and macOS's 0x201, at the TCP
%% level (6). Other systems keep their default.
-spec unsent_opts(positive_limit_or_infinity(), {atom(), atom()}) -> [gen_tcp:option()].
unsent_opts(infinity, _OsType) ->
    [];
unsent_opts(Bytes, {unix, linux}) ->
    [{raw, 6, 25, <<Bytes:32/native>>}];
unsent_opts(Bytes, {unix, darwin}) ->
    [{raw, 6, 16#201, <<Bytes:32/native>>}];
unsent_opts(_Bytes, _OsType) ->
    [].

-spec send_timeout(unchecked_opts()) -> positive_limit_or_infinity().
send_timeout(Opts) ->
    case maps:get(send_timeout, Opts, ?DEFAULT_SEND_TIMEOUT) of
        infinity -> infinity;
        Ms when is_integer(Ms), Ms >= 1, Ms =< ?MAX_LIMIT -> Ms;
        Other -> error({invalid_listener_opt, send_timeout, Other})
    end.

-spec max_unsent_bytes(unchecked_opts()) -> positive_limit_or_infinity().
max_unsent_bytes(Opts) ->
    case maps:get(max_unsent_bytes, Opts, ?DEFAULT_MAX_UNSENT_BYTES) of
        infinity -> infinity;
        Bytes when is_integer(Bytes), Bytes >= 1, Bytes =< ?MAX_LIMIT -> Bytes;
        Other -> error({invalid_listener_opt, max_unsent_bytes, Other})
    end.

%% `SocketOpts` with the options for the address a listener binds,
%% `{ip, IP}` and `{ipv6_v6only, Bool}`, each only when the caller set it,
%% so the default bind (every IPv4 interface) is unchanged. The TCP listen
%% socket and the QUIC port probe both bind with them.
-spec bind_opts(opts(), [Opt]) ->
    [Opt | {ip, inet:socket_address()} | {ipv6_v6only, boolean()}].
bind_opts(Opts, SocketOpts) ->
    maps:fold(
        fun(Key, Value, Acc) -> [{Key, Value} | Acc] end,
        SocketOpts,
        maps:with([ip, ipv6_v6only], Opts)
    ).

%% `ipv6_v6only` is an IPv6 socket option, so it needs an IPv6 `ip`: unset,
%% the listener binds IPv4, where the option does not exist.
-spec validate_ipv6_v6only(unchecked_opts()) -> ok.
validate_ipv6_v6only(#{ipv6_v6only := V6Only} = Opts) when is_boolean(V6Only) ->
    case Opts of
        #{ip := {_, _, _, _, _, _, _, _}} -> ok;
        #{} -> error({listener_opt_conflict, ipv6_v6only, V6Only, no_ipv6_ip})
    end;
validate_ipv6_v6only(#{ipv6_v6only := Other}) ->
    error({invalid_listener_opt, ipv6_v6only, Other});
validate_ipv6_v6only(#{}) ->
    ok.

%% One acceptor per online scheduler, at most ?MAX_DEFAULT_NUM_ACCEPTORS.
%% Acceptors that share a listen socket contend for it (a listener has one
%% where its port is not shared, and by default on TLS), so acceptors beyond the
%% schedulers only add contention: measured on one socket over sustained
%% connection churn, matching one or two schedulers accepted 35-55% more
%% connections a second than 10 acceptors, with less CPU per connection and a
%% third of the p99; at eight schedulers eight and 10 were even, so larger
%% machines keep 10.
-spec default_num_acceptors() -> pos_integer().
default_num_acceptors() ->
    min(erlang:system_info(schedulers_online), ?MAX_DEFAULT_NUM_ACCEPTORS).

%% The acceptors, dealt over the listen sockets in turn, so each socket
%% gets `N div length(LSockets)` of them or one more. Acceptors on one
%% socket all call accept on it; the kernel hands each pending connection
%% to one of them.
-spec spawn_acceptors(
    [roadrunner_transport:socket(), ...] | none, roadrunner_conn:proto_opts(), non_neg_integer()
) -> #{pid() => pos_integer()}.
spawn_acceptors(LSockets, ProtoOpts, N) ->
    maps:from_list([
        begin
            {ok, Pid} = start_acceptor(LSockets, ProtoOpts, Number),
            {Pid, Number}
        end
     || Number <- lists:seq(1, N)
    ]).

%% The acceptor with this number in the pool. The sockets take turns, so each has
%% as many as the others, or one more.
-spec start_acceptor(
    [roadrunner_transport:socket(), ...], roadrunner_conn:proto_opts(), pos_integer()
) -> {ok, pid()}.
start_acceptor(LSockets, ProtoOpts, Number) ->
    LSocket = lists:nth((Number - 1) rem length(LSockets) + 1, LSockets),
    roadrunner_acceptor:start_link(LSocket, ProtoOpts, Number).

%% Queue and shed modes only mean something when there is a ceiling to
%% queue behind or shed at, so asking for either without
%% `max_concurrent_requests` is a configuration error rather than a
%% silent no-op.
%%
%% Both knobs are derived when absent, so `{queue, #{}}` is usable
%% without inventing numbers. `timeout` follows `request_timeout`,
%% because a request already carries that deadline and waiting past it
%% only produces a response nobody is left to read. `max_queued` follows
%% the ceiling, so at most as many requests wait as run: total requests
%% in the system stay under twice the ceiling, and the worst-case wait
%% stays around one service time per queued request.
%%
%% Shed mode's `retry_after` defaults to one second: a slot frees as soon
%% as one in-flight request ends, so the shortest wait `Retry-After` can
%% express (RFC 9110 §10.2.3, whole seconds) is the one that fits.
-spec validate_overload_mode(term(), request_cap(), pos_integer()) ->
    refuse
    | {queue, #{max_queued := pos_integer(), timeout := pos_integer()}}
    | {shed, #{retry_after := pos_integer()}}.
validate_overload_mode(refuse, _Max, _RequestTimeout) ->
    refuse;
validate_overload_mode({Kind, _Opts} = Mode, infinity, _RequestTimeout) when
    Kind =:= queue; Kind =:= shed
->
    error({invalid_listener_opt, overload_mode, {Mode, requires_max_concurrent_requests}});
validate_overload_mode({queue, Queue}, Max, RequestTimeout) when is_map(Queue) ->
    MaxQueued = maps:get(max_queued, Queue, Max),
    Timeout = maps:get(timeout, Queue, RequestTimeout),
    case
        is_integer(MaxQueued) andalso MaxQueued > 0 andalso is_integer(Timeout) andalso Timeout > 0
    of
        true ->
            {queue, #{max_queued => MaxQueued, timeout => Timeout}};
        false ->
            error({invalid_listener_opt, overload_mode, {queue, Queue}})
    end;
validate_overload_mode({shed, Shed}, _Max, _RequestTimeout) when is_map(Shed) ->
    case maps:get(retry_after, Shed, ?DEFAULT_SHED_RETRY_AFTER) of
        RetryAfter when is_integer(RetryAfter), RetryAfter > 0 ->
            {shed, #{retry_after => RetryAfter}};
        _ ->
            error({invalid_listener_opt, overload_mode, {shed, Shed}})
    end;
validate_overload_mode(Other, _Max, _RequestTimeout) ->
    error({invalid_listener_opt, overload_mode, Other}).

%% The overload mode as the conns carry it, and the listener's slot keeper.
%% A finite ceiling gets a keeper in every mode: a closing conn hands it the
%% slots of the workers still running, so they stay counted until those
%% workers end. In queue mode the same process parks waiters.
%%
%% `refuse` costs nothing at all on the release path; the queue form
%% carries the process, the atomic that counts the parked requests, the
%% wait deadline and `max_queued`, so the hot path never reads proto_opts
%% again.
%% The shed form carries only its `Retry-After`, and like `refuse` has
%% nothing to wake on release.
-spec setup_overload(
    refuse
    | {queue, #{max_queued := pos_integer(), timeout := pos_integer()}}
    | {shed, #{retry_after := pos_integer()}},
    request_cap(),
    counters:counters_ref()
) -> {roadrunner_conn:overload(), pid() | undefined}.
setup_overload(refuse, infinity, _Counter) ->
    {refuse, undefined};
setup_overload(refuse, Max, Counter) ->
    {refuse, start_slot_keeper(Max, Counter, Max, normal)};
setup_overload({queue, #{max_queued := MaxQueued, timeout := Timeout}}, Max, Counter) ->
    Pid = start_slot_keeper(Max, Counter, MaxQueued, high),
    {{queue, Pid, roadrunner_overload_queue:waiters_ref(Pid), Timeout, MaxQueued}, Pid};
setup_overload({shed, #{retry_after := RetryAfter}}, Max, Counter) ->
    {{shed, RetryAfter}, start_slot_keeper(Max, Counter, Max, normal)}.

-spec keeper_stopping(pid() | undefined) -> atomics:atomics_ref() | undefined.
keeper_stopping(undefined) -> undefined;
keeper_stopping(Keeper) -> roadrunner_overload_queue:stopping_ref(Keeper).

%% `MaxQueued` matters in queue mode only; nothing parks otherwise. A
%% queue's keeper runs at high priority: it hands freed slots out only as
%% fast as it gets to run, and on a server busy with the very requests it
%% counts a normal-priority keeper would wait its turn behind them while the
%% slots sat free. A request over a full queue with every slot taken is
%% refused by the connection without a message to it
%% (`roadrunner_conn:acquire_request_slot/5`), so a flood cannot keep it
%% busy. In the other modes it only counts the handlers closing connections
%% leave behind, and runs at normal priority.
-spec start_slot_keeper(pos_integer(), counters:counters_ref(), pos_integer(), high | normal) ->
    pid().
start_slot_keeper(Max, Counter, MaxQueued, Priority) ->
    {ok, Pid} = roadrunner_overload_queue:start_link(Max, Counter, MaxQueued, Priority),
    Pid.

%% A TLS listener that also reads the PROXY protocol cannot hand its
%% sockets out through `ssl:listen`: the header arrives in plaintext before
%% the ClientHello and has to come off the raw socket first. Such a
%% listener accepts plain TCP (`open_listen_socket/3`) and the connection
%% process upgrades each socket with these options once the header is in
%% (`roadrunner_conn_loop:shot/4`). Every other listener leaves
%% the field `undefined`, so the `ssl:listen` path is untouched.
-spec maybe_tls_upgrade(
    roadrunner_conn:proto_opts(), opts(), [protocol(), ...]
) -> roadrunner_conn:proto_opts().
maybe_tls_upgrade(#proto_opts{proxy_protocol = true} = ProtoOpts, #{tls := UserTlsOpts}, Protocols) ->
    TcpProtocols = [P || P <- Protocols, P =/= http3],
    ProtoOpts#proto_opts{
        tls_upgrade = roadrunner_secret:new(
            roadrunner_transport:build_tls_opts(TcpProtocols, UserTlsOpts)
        )
    };
maybe_tls_upgrade(ProtoOpts, _Opts, _Protocols) ->
    ProtoOpts.

%% A timeout option in ms, from `Min` up to the longest a `receive` waits
%% (`?MAX_TIMEOUT_MS`), as every connection arms its waits from it.
-spec timeout_opt(atom(), unchecked_opts(), non_neg_integer(), 0 | 1) -> non_neg_integer().
timeout_opt(Key, Opts, Default, Min) ->
    case maps:get(Key, Opts, Default) of
        Ms when is_integer(Ms), Ms >= Min, Ms =< ?MAX_TIMEOUT_MS -> Ms;
        Other -> error({invalid_listener_opt, Key, Other})
    end.

%% A top-level option that is a whole number of at least `Min`, or
%% `Default` when unset. A value of another type would compare above every
%% integer (an atom, a binary), so a cap given as one would cap nothing.
-spec int_opt(atom(), unchecked_opts(), non_neg_integer(), 0 | 1) -> non_neg_integer().
int_opt(Key, Opts, Default, Min) ->
    case maps:get(Key, Opts, Default) of
        N when is_integer(N), N >= Min -> N;
        Other -> error({invalid_listener_opt, Key, Other})
    end.

%% The top-level `hibernate_after`, `0` when off (`infinity`, the default).
-spec hibernate_after(unchecked_opts()) -> non_neg_integer().
hibernate_after(#{hibernate_after := infinity}) -> 0;
hibernate_after(#{hibernate_after := _} = Opts) -> timeout_opt(hibernate_after, Opts, 0, 1);
hibernate_after(#{}) -> 0.

%% Validate `max_concurrent_requests`: a count of requests, or `infinity`.
-spec max_concurrent_requests(unchecked_opts()) -> request_cap().
max_concurrent_requests(Opts) ->
    case maps:get(max_concurrent_requests, Opts, ?DEFAULT_MAX_CONCURRENT_REQUESTS) of
        infinity -> infinity;
        N when is_integer(N), N >= 1 -> N;
        Bad -> error({invalid_listener_opt, max_concurrent_requests, Bad})
    end.

%% The listener's `middlewares`: a list, whose entries the pipeline
%% compile checks (`roadrunner_middleware`).
-spec listener_middlewares(unchecked_opts()) -> roadrunner_middleware:middlewares().
listener_middlewares(Opts) ->
    case maps:get(middlewares, Opts, []) of
        Middlewares when is_list(Middlewares) -> Middlewares;
        Other -> error({invalid_listener_opt, middlewares, Other})
    end.

-spec body_buffering(unchecked_opts()) -> body_buffering().
body_buffering(Opts) ->
    case maps:get(body_buffering, Opts, auto) of
        auto -> auto;
        manual -> manual;
        Other -> error({invalid_listener_opt, body_buffering, Other})
    end.

-spec graceful_drain(unchecked_opts()) -> boolean().
graceful_drain(Opts) ->
    case maps:get(graceful_drain, Opts, true) of
        Drain when is_boolean(Drain) -> Drain;
        Other -> error({invalid_listener_opt, graceful_drain, Other})
    end.

-type log_opts() :: #{
    query := boolean(),
    redact := boolean(),
    max_crash_size := roadrunner_shorten:size()
}.

%% The `log` map over its defaults. The error has only the key that is wrong or
%% unknown.
-spec log_opts(unchecked_opts()) -> log_opts().
log_opts(Opts) ->
    case maps:get(log, Opts, #{}) of
        Log when is_map(Log) ->
            maps:foreach(
                fun(Key, Value) ->
                    valid_log_opt(Key, Value) orelse
                        error({invalid_listener_opt, log, #{Key => Value}})
                end,
                Log
            ),
            maps:merge(log_defaults(), Log);
        Other ->
            error({invalid_listener_opt, log, Other})
    end.

-spec log_defaults() -> log_opts().
log_defaults() ->
    #{query => false, redact => true, max_crash_size => roadrunner_shorten:default_size()}.

-spec valid_log_opt(term(), term()) -> boolean().
valid_log_opt(query, Query) ->
    is_boolean(Query);
valid_log_opt(redact, Redact) ->
    is_boolean(Redact);
valid_log_opt(max_crash_size, infinity) ->
    true;
valid_log_opt(max_crash_size, Size) ->
    is_integer(Size) andalso Size >= 1 andalso Size =< ?MAX_LIMIT;
valid_log_opt(_Key, _Value) ->
    false.

%% An option that the listener does not know would not apply, and nobody would
%% notice.
-spec refuse_unknown(roadrunner_unknown_opts:told()) -> ok.
refuse_unknown({0, []}) ->
    ok;
refuse_unknown({Count, Unknown}) ->
    error({unknown_listener_opts, Count, Unknown}).

-spec known_in_routes(roadrunner_router:routes()) ->
    ok | {error, {unknown_listener_opts, pos_integer(), [roadrunner_unknown_opts:found()]}}.
known_in_routes(Routes) ->
    case roadrunner_unknown_opts:in_routes(Routes) of
        {0, []} -> ok;
        {Count, Unknown} -> {error, {unknown_listener_opts, Count, Unknown}}
    end.

%% The options the listen sockets and the acceptors are made from, checked
%% before the listener publishes anything, since they are read only once
%% the routes are up: `port`, `ip`, `tls`, `num_acceptors`,
%% `num_listen_sockets`, `reuseport`, `socket_backlog`, `send_timeout`,
%% `max_unsent_bytes` and `kernel_recv_buffer`. The last three are checked
%% by the functions that read them as the sockets open, which raise on a
%% bad value; on a listener without TCP this is their only check.
-spec validate_socket_opts(unchecked_opts()) -> ok.
validate_socket_opts(Opts) ->
    ok =
        maybe
            ok ?= valid_socket_opt(port, Opts, fun is_port_number/1),
            ok ?= valid_socket_opt(ip, Opts, fun is_socket_address/1),
            ok ?= valid_socket_opt(tls, Opts, fun is_proper_list/1),
            ok ?= valid_socket_opt(num_acceptors, Opts, fun is_pos_integer/1),
            ok ?= valid_socket_opt(num_listen_sockets, Opts, fun is_auto_or_pos_integer/1),
            ok ?= valid_socket_opt(reuseport, Opts, fun is_boolean/1),
            ok ?= valid_socket_opt(socket_backlog, Opts, fun is_pos_integer/1),
            ok ?= unix_socket_port(Opts)
        else
            {conflict, Port} ->
                error({listener_opt_conflict, port, Port, unix_socket_needs_port_0});
            {Key, Bad} ->
                error({invalid_listener_opt, Key, Bad})
        end,
    ok = validate_reuseport(Opts),
    _ = send_timeout(Opts),
    _ = max_unsent_bytes(Opts),
    _ = kernel_recv_buffer(Opts, []),
    ok.

%% A caller that asks for a shared port must not believe it has one where
%% the kernel does not spread clients over the sockets.
-spec validate_reuseport(unchecked_opts()) -> ok.
validate_reuseport(#{reuseport := true, ip := {local, _}}) ->
    error({listener_opt_conflict, reuseport, true, unix_socket_has_no_port});
validate_reuseport(#{reuseport := true}) ->
    {OsType, _OsVersion} = listen_os(),
    Backend = inet_backend(),
    case port_sharing(OsType, Backend) of
        none -> error({listener_opt_conflict, reuseport, true, {no_port_sharing, OsType, Backend}});
        _ -> ok
    end;
validate_reuseport(#{}) ->
    ok.

%% A Unix domain socket has no port: `gen_tcp` binds one only with port 0.
-spec unix_socket_port(unchecked_opts()) -> ok | {conflict, pos_integer()}.
unix_socket_port(#{ip := {local, _}, port := Port}) when Port =/= 0 -> {conflict, Port};
unix_socket_port(#{}) -> ok.

-spec valid_socket_opt(atom(), unchecked_opts(), fun((term()) -> boolean())) ->
    ok | {atom(), term()}.
valid_socket_opt(Key, Opts, Valid) ->
    case Opts of
        #{Key := Value} ->
            case Valid(Value) of
                true -> ok;
                false -> {Key, Value}
            end;
        #{} ->
            ok
    end.

-spec is_pos_integer(term()) -> boolean().
is_pos_integer(N) -> is_integer(N) andalso N >= 1.

-spec is_proper_list(term()) -> boolean().
is_proper_list(List) when length(List) >= 0 -> true;
is_proper_list(_) -> false.

-spec is_auto_or_pos_integer(term()) -> boolean().
is_auto_or_pos_integer(auto) -> true;
is_auto_or_pos_integer(N) -> is_pos_integer(N).

%% What `gen_tcp`'s `ip` option takes: an address, `any`, `loopback`, or
%% `{local, Path}` for a Unix domain socket.
-spec is_socket_address(term()) -> boolean().
is_socket_address(any) -> true;
is_socket_address(loopback) -> true;
is_socket_address({local, Path}) -> is_binary(Path) orelse is_list(Path);
is_socket_address(Ip) -> inet:is_ip_address(Ip).

%% HTTP/3's UDP socket binds an address only: `any`, `loopback` and a
%% Unix domain socket are for the TCP protocols.
-spec validate_quic_ip(unchecked_opts(), [protocol(), ...]) -> ok.
validate_quic_ip(#{ip := Ip}, Protocols) ->
    case lists:member(http3, Protocols) andalso not inet:is_ip_address(Ip) of
        true -> error({listener_opt_conflict, ip, Ip, http3_needs_an_ip_address});
        false -> ok
    end;
validate_quic_ip(#{}, _Protocols) ->
    ok.

-spec is_port_number(term()) -> boolean().
is_port_number(N) -> is_integer(N) andalso N >= 0 andalso N =< 65535.

%% Validate `max_keep_alive_requests`: a count of requests, or `infinity`.
-spec max_keep_alive_requests(unchecked_opts()) -> request_cap().
max_keep_alive_requests(Opts) ->
    case maps:get(max_keep_alive_requests, Opts, ?DEFAULT_MAX_KEEP_ALIVE) of
        infinity -> infinity;
        N when is_integer(N), N >= 1 -> N;
        Bad -> error({invalid_listener_opt, max_keep_alive_requests, Bad})
    end.

%% Validate the opt-in `proxy_protocol` listener opt. It is a TCP-stream
%% feature (an L4 balancer prepends the header before the first byte), so it
%% conflicts with an HTTP/3-only (UDP) listener; on a mixed `[http1, http3]`
%% listener the TCP side honors it and h3 ignores it. On a TLS listener the
%% header precedes the ClientHello, which is why such a listener accepts
%% plain TCP and upgrades per connection (`maybe_tls_upgrade/3`).
-spec validate_proxy_protocol(term(), [protocol(), ...]) -> boolean().
validate_proxy_protocol(false, _Protocols) ->
    false;
validate_proxy_protocol(true, [http3]) ->
    error({listener_opt_conflict, proxy_protocol, true, no_tcp_listener});
validate_proxy_protocol(true, _Protocols) ->
    true;
validate_proxy_protocol(Other, _Protocols) ->
    error({invalid_listener_opt, proxy_protocol, Other}).

%% Validate the `accept_priority` listener opt: `high` (prompt accept,
%% guarded at `max_clients`, see `roadrunner_acceptor`) or `normal`.
-spec validate_accept_priority(term()) -> high | normal.
validate_accept_priority(high) ->
    high;
validate_accept_priority(normal) ->
    normal;
validate_accept_priority(Other) ->
    error({invalid_listener_opt, accept_priority, Other}).

-spec build_proto_opts(opts(), atom()) -> roadrunner_conn:proto_opts().
build_proto_opts(Opts, ListenerName) ->
    %% Validate + normalize the `protocols` list. Public input may
    %% nest `{http2, #{...}}` for protocol-specific tuning;
    %% `flatten_protocol_opts/2` flattens each protocol's sub-opts onto
    %% its `http1_*` / `http2_*` / `http3_*` fields so the hot path reads
    %% each knob without a nested map dive.
    {Protocols, Entries} = normalize_protocols(Opts),
    ok = validate_quic_ip(Opts, Protocols),
    %% Before `build_dispatch/2` and the router read it as a list.
    Middlewares = listener_middlewares(Opts),
    %% Per-listener counters: live-connection counter (acceptors bump on
    %% accept; conns decrement on exit), a cumulative requests-served
    %% counter (conn bumps on each handler dispatch), and a cumulative
    %% rejected-connections counter (acceptor bumps when a connection is
    %% dropped at the `max_clients` cap). `client_counter` uses the
    %% `counters` module with `write_concurrency` so each scheduler bumps a
    %% private sub-counter (lock-free, no cache-line ping-pong across
    %% cores). `counters:get/2` returns an eventually-consistent sum, which
    %% matches the bounded-overshoot contract `try_acquire_slot/1` already
    %% documents.
    ClientCounter = counters:new(1, [write_concurrency]),
    RequestsCounter = atomics:new(1, [{signed, false}]),
    RejectedCounter = atomics:new(1, [{signed, false}]),
    %% Bytes counted toward the acceptors' turns, and the turns given for
    %% them (`roadrunner_acceptor`).
    AcceptSteps = atomics:new(2, [{signed, false}]),
    MaxClients = int_opt(max_clients, Opts, ?DEFAULT_MAX_CLIENTS, 1),
    %% Per-listener drain registry: every conn is inserted as it starts (by
    %% its acceptor on HTTP/1.1 and HTTP/2, by itself on HTTP/3) and deletes
    %% itself on exit, which is how `drain/2`, `notify_drain/2` and
    %% `terminate/2` find the processes to notify. A `write_concurrency` set
    %% owned by this process (it dies with the listener), so a join is a
    %% lock-free insert rather than a call into a registry process: 512
    %% simultaneous connection starts queued 3-4 ms behind the single `pg`
    %% scope this replaces. The by-name entry points (`notify_drain/2`,
    %% `register_for_drain/2`) go through this process instead of a shared
    %% pointer: they are rare, and a call to a stopped listener fails as
    %% `noproc` rather than reaching a table that died with it.
    DrainTable = ets:new(roadrunner_drain, [set, public, {write_concurrency, true}]),
    %% `inflight_counter` is the live in-flight-request gauge (h2/h3 stream
    %% workers acquire before spawn, release on `DOWN`), same lock-free
    %% `write_concurrency` shape as `client_counter`. `throttled_counter`
    %% is the cumulative count of streams refused at the
    %% `max_concurrent_requests` ceiling, mirroring `rejected_counter`.
    InflightCounter = counters:new(1, [write_concurrency]),
    ThrottledCounter = atomics:new(1, [{signed, false}]),
    %% `rate_limited_counter` is the cumulative count of requests refused at the
    %% per-peer `rate_limit`, mirroring `throttled_counter`. Always created (so
    %% `info/1` surfaces it as 0 when the guard is off); the per-peer bucket
    %% store is created only when `rate_limit` is configured.
    RateLimitedCounter = atomics:new(1, [{signed, false}]),
    RateLimit = build_rate_limit(maps:get(rate_limit, Opts, undefined)),
    MaxConcurrentRequests = max_concurrent_requests(Opts),
    %% `overload_mode` decides what happens to a request that arrives over
    %% the ceiling. A finite ceiling needs the slot keeper (queue mode parks
    %% waiters in it too); it is started here, linked to the listener, and
    %% stopped with it in `terminate/2`.
    {Overload, SlotKeeper} = setup_overload(
        validate_overload_mode(
            maps:get(overload_mode, Opts, refuse),
            MaxConcurrentRequests,
            timeout_opt(request_timeout, Opts, ?DEFAULT_REQUEST_TIMEOUT, 0)
        ),
        MaxConcurrentRequests,
        InflightCounter
    ),
    %% Public `ws` opts are a nested map; flatten to the `ws_*`
    %% proto_opts keys the hot path reads, mirroring the `{http2, #{}}`
    %% → `http2_*` flattening above.
    #{
        max_frame_size := WsFrame,
        max_message_size := WsMsg,
        max_unfinished_bytes := WsMaxUnfinished,
        recv_buffer := WsBuffer,
        hibernate_after := WsHibernateAfter,
        compress := WsCompress,
        idle_timeout := WsIdleTimeout,
        active := WsActive,
        heap_floor := WsHeapFloor
    } =
        validate_ws_opts(maps:get(ws, Opts, #{})),
    %% Flatten the nested `handler_spawn` opt to top-level proto_opts keys the
    %% spawn sites read directly, mirroring the `ws` / `http2` flattening above.
    HandlerSpawnOpts = resolve_handler_spawn(Opts),
    %% After `resolve_handler_spawn/1`, which rejects a malformed
    %% `handler_spawn` before its `heap_floor` is read here.
    {WsHeapFloorMin, WsHeapFloorMax} = ws_heap_floor(WsHeapFloor, Opts),
    Base = #proto_opts{
        dispatch = build_dispatch(Opts, ListenerName),
        middlewares = Middlewares,
        max_content_length = int_opt(max_content_length, Opts, ?DEFAULT_MAX_CONTENT_LENGTH, 0),
        ws_max_frame_size = WsFrame,
        ws_max_message_size = WsMsg,
        %% The budget's table is owned by this process, as the drain
        %% registry is, and dies with the listener.
        ws_unfinished = roadrunner_ws_session:new_unfinished_budget(WsMaxUnfinished),
        ws_buffer = ws_buffer(WsBuffer, idle_recv_buffer(Opts), validate_recv_buffer(Opts)),
        ws_hibernate_after = WsHibernateAfter,
        ws_compress = roadrunner_ws:compress_config(WsCompress),
        ws_idle_timeout = WsIdleTimeout,
        ws_active = WsActive,
        ws_heap_floor_min = WsHeapFloorMin,
        ws_heap_floor_max = WsHeapFloorMax,
        request_timeout = timeout_opt(request_timeout, Opts, ?DEFAULT_REQUEST_TIMEOUT, 0),
        tls_handshake_timeout =
            timeout_opt(tls_handshake_timeout, Opts, ?DEFAULT_TLS_HANDSHAKE_TIMEOUT, 1),
        keep_alive_timeout =
            timeout_opt(keep_alive_timeout, Opts, ?DEFAULT_KEEP_ALIVE_TIMEOUT, 0),
        max_keep_alive_requests = max_keep_alive_requests(Opts),
        max_clients = MaxClients,
        accept_priority = validate_accept_priority(maps:get(accept_priority, Opts, high)),
        max_concurrent_requests = MaxConcurrentRequests,
        overload = Overload,
        slot_keeper = SlotKeeper,
        slot_keeper_stopping = keeper_stopping(SlotKeeper),
        client_counter = ClientCounter,
        drain_table = DrainTable,
        requests_counter = RequestsCounter,
        rejected_counter = RejectedCounter,
        accept_steps = AcceptSteps,
        linger_budget = roadrunner_conn:new_linger_budget(
            max_lingering(Opts)
        ),
        inflight_counter = InflightCounter,
        throttled_counter = ThrottledCounter,
        rate_limited_counter = RateLimitedCounter,
        rate_limit = RateLimit,
        min_bytes_per_second =
            int_opt(min_bytes_per_second, Opts, ?DEFAULT_MIN_BYTES_PER_SECOND, 0),
        body_buffering = body_buffering(Opts),
        listener_name = ListenerName,
        graceful_drain = graceful_drain(Opts),
        log_query = maps:get(query, log_opts(Opts)),
        handler_spawn_opts = HandlerSpawnOpts,
        floor_spawn_opts = roadrunner_stream_worker:floor_spawn_opts(HandlerSpawnOpts),
        proxy_protocol = validate_proxy_protocol(maps:get(proxy_protocol, Opts, false), Protocols),
        protocols = Protocols,
        alt_svc = maybe_alt_svc(Protocols, Opts),
        grow_recv_buffer = maybe_grow(Opts),
        heap_floor = heap_floor(Opts),
        %% Optional `hibernate_after`: `roadrunner_conn_loop` routes the
        %% recv path through `recv_active/3` so the conn auto-hibernates
        %% after Ms of idle time. Off (`0`) by default because hibernation
        %% has a per-wake CPU cost (~tens of microseconds for the GC); only
        %% worth enabling for workloads with mostly-idle keep-alive conns
        %% where the heap-shrink win dominates.
        hibernate_after = hibernate_after(Opts),
        %% Optional `real_ip`, compiled (and validated) here so a bad config
        %% fails the listener start; `undefined` when off, the default, so a
        %% listener without it never loads `roadrunner_real_ip`.
        real_ip =
            case Opts of
                #{real_ip := RealIpOpts} when RealIpOpts =/= undefined ->
                    roadrunner_real_ip:compile(RealIpOpts);
                #{} ->
                    undefined
            end,
        unix_socket =
            case Opts of
                #{ip := {local, _}} -> true;
                #{} -> false
            end
    },
    maybe_tls_upgrade(flatten_protocol_opts(Entries, Base), Opts, Protocols).

%% The `max_lingering` opt, `?DEFAULT_MAX_LINGERING` unless set: a fixed
%% count, not a share of `max_clients`, since what a lingering connection
%% costs is its kernel receive buffer, which the client keeps full, and its
%% process, so the cap bounds memory, and the refused requests of normal
%% traffic need far fewer.
-spec max_lingering(unchecked_opts()) -> positive_limit().
max_lingering(Opts) ->
    case maps:get(max_lingering, Opts, ?DEFAULT_MAX_LINGERING) of
        N when is_integer(N), N >= 1, N =< ?MAX_LIMIT -> N;
        Other -> error({invalid_listener_opt, max_lingering, Other})
    end.

%% Resolve the public `handler_spawn` opt into the spawn options the spawn
%% sites read: the caller's `opts` merged over the defaults.
%% `link`/`monitor` are rejected — roadrunner owns process linkage (the conn is
%% intentionally unlinked, stream workers are monitored), so honoring them would
%% break that crash-isolation contract.
resolve_handler_spawn(Opts) ->
    case maps:get(handler_spawn, Opts, #{}) of
        HandlerSpawn when is_map(HandlerSpawn) ->
            UserOpts = maps:get(opts, HandlerSpawn, []),
            ok = validate_handler_spawn_opts(UserOpts, HandlerSpawn),
            merge_spawn_opts(?DEFAULT_HANDLER_SPAWN_OPTS, UserOpts);
        Other ->
            error({invalid_listener_opt, handler_spawn, Other})
    end.

validate_handler_spawn_opts(SpawnOpts, Raw) when is_list(SpawnOpts) ->
    case lists:any(fun is_reserved_spawn_opt/1, SpawnOpts) of
        true -> error({invalid_listener_opt, handler_spawn, Raw});
        false -> ok
    end;
validate_handler_spawn_opts(_SpawnOpts, Raw) ->
    error({invalid_listener_opt, handler_spawn, Raw}).

%% A caller's option wins per key and the rest of the defaults stay.
%% Replacing the list wholesale would mean setting any one option
%% silently drops the others — and dropping `fullsweep_after` alone
%% roughly doubles a listener's memory, with nothing in the config to
%% suggest why. To get the emulator's generational behaviour, name
%% `fullsweep_after` explicitly rather than passing an empty list.
merge_spawn_opts(Defaults, UserOpts) ->
    lists:foldr(
        fun(Default, Acc) ->
            Key = spawn_opt_key(Default),
            case lists:any(fun(Opt) -> spawn_opt_key(Opt) =:= Key end, UserOpts) of
                true -> Acc;
                false -> [Default | Acc]
            end
        end,
        UserOpts,
        Defaults
    ).

%% Everything reaching the merge is a `{Key, Value}` pair: `link` is the
%% only bare-atom spawn option and it is reserved below, rejected before
%% this runs.
spawn_opt_key(Opt) -> element(1, Opt).

is_reserved_spawn_opt(link) -> true;
is_reserved_spawn_opt(monitor) -> true;
is_reserved_spawn_opt({monitor, _}) -> true;
is_reserved_spawn_opt(_) -> false.

%% `grow_recv_buffer` for a plain-TCP listener, whose sockets start at
%% `idle_recv_buffer`: an HTTP/1.1 conn grows its socket to `recv_buffer`
%% before it reads a large body, an h2c one at the first DATA frame that may
%% carry one. TLS sockets read with `recv_buffer` from the start (the
%% TLS connection process leaves an idle one unarmed, so it holds no read
%% buffer), and one lowered to `idle_recv_buffer` has nowhere to grow, so
%% those leave it `undefined`.
-spec maybe_grow(opts()) -> {pos_integer(), pos_integer()} | undefined.
maybe_grow(#{tls := _}) ->
    undefined;
maybe_grow(Opts) ->
    case {idle_recv_buffer(Opts), validate_recv_buffer(Opts)} of
        {Idle, Max} when Idle < Max -> {Idle, Max};
        _ -> undefined
    end.

%% The connection loops' heap floor cap: the most heap, in words, a
%% connection raises its `min_heap_size` to
%% (`roadrunner_conn_loop:raise_heap_floor/1`). `undefined` when
%% `handler_spawn.heap_floor` is `false`.
-spec heap_floor(opts()) -> pos_integer() | undefined.
heap_floor(Opts) ->
    case maps:get(handler_spawn, Opts, #{}) of
        #{heap_floor := false} ->
            undefined;
        #{heap_floor := #{max := Words} = Floor} when
            map_size(Floor) =:= 1, is_integer(Words), Words > 0
        ->
            Words;
        #{heap_floor := Floor} when Floor =:= #{} ->
            ?DEFAULT_HEAP_FLOOR;
        #{heap_floor := _} = HandlerSpawn ->
            error({invalid_listener_opt, handler_spawn, HandlerSpawn});
        #{} ->
            ?DEFAULT_HEAP_FLOOR
    end.

%% Precompute the `Alt-Svc` response-header value (RFC 7838) when the
%% listener co-serves HTTP/3 alongside a TCP protocol on a fixed port,
%% so h1/h2 responses advertise the h3 endpoint and browsers upgrade to
%% QUIC. Skipped on ephemeral (`port => 0`) listeners: there is no
%% stable port to advertise, and TCP/UDP would not even share one.
-spec maybe_alt_svc([protocol(), ...], opts()) -> binary() | undefined.
maybe_alt_svc(Protocols, #{port := Port}) ->
    case h3_co_served(Protocols) andalso is_integer(Port) andalso Port > 0 of
        true -> alt_svc_value(Port);
        false -> undefined
    end.

-spec h3_co_served([protocol(), ...]) -> boolean().
h3_co_served(Protocols) ->
    lists:member(http3, Protocols) andalso lists:any(fun(P) -> P =/= http3 end, Protocols).

%% RFC 7838 §3: advertise h3 on the same host at `Port`; `ma` caps how
%% long clients cache the mapping (24h).
-spec alt_svc_value(inet:port_number()) -> binary().
alt_svc_value(Port) ->
    <<"h3=\":", (integer_to_binary(Port))/binary, "\"; ma=86400">>.

%% `routes` is the unified dispatch option. Single-handler forms
%% (bare atom, `{Mod, State}` tuple, or `#{handler := Mod, ...}` map)
%% all compile to a `{handler, Mod, Pipeline, State}` dispatch tag
%% where `Pipeline` is the pre-composed `next()` fun (listener mws
%% ++ per-handler mws, optionally wrapped in a state-injecting
%% closure, ending in `fun Mod:handle/1`) and `State` is the user's
%% attached state (or `undefined`) exposed alongside for callers
%% that need to introspect outside the request flow. A list of route
%% entries uses the router. When `routes` is omitted, fall back to
%% the default hello-world handler. List-form routes are published
%% to `persistent_term` by `publish_routes/3` — the dispatch tag
%% carries the listener name so the conn can look the table up.
-spec build_dispatch(opts(), atom()) -> roadrunner_conn:dispatch().
%% Validate + normalize the `protocols` opt. Returns a 2-tuple:
%%
%% - `Protocols :: [http1 | http2, ...]` — the enabled protocols as a
%%   flat atom list in user-supplied order (ALPN preference).
%% - `Entries`: each enabled protocol with its sub-opts, defaults
%%   filled, for `flatten_protocol_opts/2`.
%%
%% Error shapes follow the existing `{invalid_listener_opt, K, V}` /
%% `{listener_opt_conflict, ...}` convention:
%%
%% - `{invalid_listener_opt, protocols, V}` for a bad list shape:
%%   empty list, non-list, unknown atom, malformed tuple, unknown
%%   sub-option key, out-of-range sub-option value, or duplicate
%%   entries.
%% - `{listener_opt_conflict, protocols, V, http3_requires_tls}` for
%%   `http3` on a listener without `tls`.
%% - `{listener_opt_conflict, protocols, V, http3_requires_tls_1_3}` for
%%   `http3` with `versions` in `tls` that leave TLS 1.3 out.
%% - `{listener_opt_conflict, protocols, V, http3_has_no_client_certs}`
%%   for `http3` on a listener that requires a client certificate.
-spec normalize_protocols(opts()) -> {[protocol(), ...], [protocol_entry_norm(), ...]}.
normalize_protocols(Opts) ->
    Raw = maps:get(protocols, Opts, [http1]),
    HasTls = maps:is_key(tls, Opts),
    Entries = normalize_protocols_list(Raw),
    Names = [N || {N, _} <- Entries],
    %% QUIC mandates TLS 1.3, so `http3` without `tls` is a config error.
    ok = require_tls_for_h3(Names, HasTls, Raw),
    ok = require_tls_1_3_for_h3(Names, maps:get(tls, Opts, []), Raw),
    ok = refuse_client_certs_with_h3(Names, maps:get(tls, Opts, []), Raw),
    {Names, Entries}.

%% Flatten each enabled protocol's sub-opts onto its fields of the
%% connection options; a protocol left out keeps its fields' defaults.
-spec flatten_protocol_opts([protocol_entry_norm(), ...], roadrunner_conn:proto_opts()) ->
    roadrunner_conn:proto_opts().
flatten_protocol_opts(Entries, ProtoOpts) ->
    lists:foldl(fun flatten_protocol_entry/2, ProtoOpts, Entries).

-spec require_tls_for_h3([protocol(), ...], boolean(), term()) -> ok.
require_tls_for_h3(Names, HasTls, Raw) ->
    case lists:member(http3, Names) of
        true when not HasTls ->
            error({listener_opt_conflict, protocols, Raw, http3_requires_tls});
        _ ->
            ok
    end.

%% QUIC speaks TLS 1.3 and nothing older (RFC 9001 §4.2). `versions` without
%% it would have HTTP/3 run on a version the user left out.
-spec require_tls_1_3_for_h3([protocol(), ...], [ssl:tls_server_option()], term()) -> ok.
require_tls_1_3_for_h3(Names, TlsOpts, Raw) ->
    Versions = last_opt(versions, TlsOpts, ['tlsv1.3']),
    case lists:member(http3, Names) andalso not lists:member('tlsv1.3', Versions) of
        true -> error({listener_opt_conflict, protocols, Raw, http3_requires_tls_1_3});
        false -> ok
    end.

%% HTTP/3 asks no client for a certificate, so on a listener that turns away
%% clients without one, for every server name or for some, it would let them
%% in.
-spec refuse_client_certs_with_h3([protocol(), ...], [ssl:tls_server_option()], term()) -> ok.
refuse_client_certs_with_h3(Names, TlsOpts, Raw) ->
    case lists:member(http3, Names) andalso requires_client_cert(TlsOpts) of
        true -> error({listener_opt_conflict, protocols, Raw, http3_has_no_client_certs});
        false -> ok
    end.

%% `ssl` turns a client without a certificate away once `verify` is
%% `verify_peer`, unless `fail_if_no_peer_cert` is `false`. A server name in
%% `sni_hosts` starts from the options around it, but one that turns
%% `verify_peer` on itself starts from the default `fail_if_no_peer_cert`.
-spec requires_client_cert([ssl:tls_server_option()]) -> boolean().
requires_client_cert(TlsOpts) ->
    Base = client_cert_opts(TlsOpts, {verify_none, true}),
    lists:any(
        fun({Verify, Fail}) -> Verify =:= verify_peer andalso Fail end,
        [
            Base
            | [client_cert_opts(Opts, Base) || {_Host, Opts} <- last_opt(sni_hosts, TlsOpts, [])]
        ]
    ).

-spec client_cert_opts([ssl:tls_server_option()], {verify_none | verify_peer, boolean()}) ->
    {verify_none | verify_peer, boolean()}.
client_cert_opts(Opts, {BaseVerify, BaseFail}) ->
    Verify = last_opt(verify, Opts, BaseVerify),
    Default = Verify =/= BaseVerify orelse BaseFail,
    {Verify, last_opt(fail_if_no_peer_cert, Opts, Default)}.

%% The value `ssl` takes for an option given more than once: the last.
-spec last_opt(atom(), [ssl:tls_server_option()], term()) -> term().
last_opt(Key, Opts, Default) ->
    lists:foldl(
        fun
            ({K, Value}, _Last) when K =:= Key -> Value;
            (_, Last) -> Last
        end,
        Default,
        Opts
    ).

-type protocol_entry_norm() ::
    {http1, http1_opts()} | {http2, http2_opts()} | {http3, http3_opts()}.

-spec normalize_protocols_list(term()) -> [protocol_entry_norm(), ...].
normalize_protocols_list(L) when is_list(L), L =/= [] ->
    Entries = [normalize_protocol_entry(E, L) || E <- L],
    Names = [N || {N, _} <- Entries],
    case length(lists:usort(Names)) =:= length(Names) of
        true -> Entries;
        false -> error({invalid_listener_opt, protocols, L})
    end;
normalize_protocols_list(L) ->
    error({invalid_listener_opt, protocols, L}).

-spec normalize_protocol_entry(term(), term()) -> protocol_entry_norm().
normalize_protocol_entry(http1, _Raw) ->
    {http1, http1_defaults()};
normalize_protocol_entry(http2, _Raw) ->
    {http2, http2_defaults()};
normalize_protocol_entry({http1, Opts}, Raw) when is_map(Opts) ->
    {http1, validate_http1_opts(Opts, Raw)};
normalize_protocol_entry({http2, Opts}, Raw) when is_map(Opts) ->
    {http2, validate_http2_opts(Opts, Raw)};
normalize_protocol_entry(http3, _Raw) ->
    {http3, http3_defaults()};
normalize_protocol_entry({http3, Opts}, Raw) when is_map(Opts) ->
    {http3, validate_http3_opts(Opts, Raw)};
normalize_protocol_entry(_, Raw) ->
    error({invalid_listener_opt, protocols, Raw}).

-spec http1_defaults() -> http1_opts().
http1_defaults() ->
    #{
        max_request_line => 8192,
        max_header_line => 8192,
        max_header_block => 10240,
        max_header_count => 100,
        linger_timeout => 1000
    }.

-spec validate_http1_opts(map(), term()) -> http1_opts().
validate_http1_opts(Opts, Raw) ->
    Defaults = http1_defaults(),
    maps:fold(
        fun(K, V, Acc) ->
            %% `active` has no default entry: unset, the connection picks
            %% by transport (`roadrunner_conn_loop:read_mode/2`).
            case K =:= active orelse is_map_key(K, Defaults) of
                false -> error({invalid_listener_opt, protocols, Raw});
                true when K =:= active -> Acc#{K => validate_http2_active(V, Raw)};
                true when K =:= linger_timeout, V =:= 0 -> Acc#{K => V};
                true when is_integer(V), V >= 1, V =< ?MAX_LIMIT -> Acc#{K => V};
                true -> error({invalid_listener_opt, protocols, Raw})
            end
        end,
        Defaults,
        Opts
    ).

%% Flatten one protocol's sub-opts onto its `http1_*`, `http2_*` or
%% `http3_*` fields.
-spec flatten_protocol_entry(protocol_entry_norm(), roadrunner_conn:proto_opts()) ->
    roadrunner_conn:proto_opts().
flatten_protocol_entry(
    {http1,
        #{
            max_request_line := ReqLine,
            max_header_line := HdrLine,
            max_header_block := HdrBlock,
            max_header_count := HdrCount,
            linger_timeout := Linger
        } = Http1},
    ProtoOpts
) ->
    ProtoOpts#proto_opts{
        http1_max_request_line = ReqLine,
        http1_max_header_line = HdrLine,
        http1_max_header_block = HdrBlock,
        http1_max_header_count = HdrCount,
        http1_linger_timeout = Linger,
        %% Unset, the conn picks the read mode by transport.
        http1_active = maps:get(active, Http1, undefined)
    };
flatten_protocol_entry(
    {http2,
        #{
            conn_window := Conn,
            stream_window := Stream,
            max_concurrent_streams := MaxStreams,
            max_header_block := MaxHeaderBlock,
            max_header_list_size := MaxHeaderListSize,
            active := Active,
            ping_policy := PingPolicy,
            control_frame_policy := ControlFramePolicy,
            send_stall_timeout := SendStallTimeout,
            linger_timeout := Linger,
            connection_age := Age
        } = Http2},
    ProtoOpts
) ->
    ProtoOpts1 = flatten_control_frame_policy(ControlFramePolicy, ProtoOpts),
    flatten_connection_age(
        Age,
        flatten_ping_policy(PingPolicy, ProtoOpts1#proto_opts{
            http2_conn_window = Conn,
            http2_stream_window = Stream,
            %% Unset, each window refills at half its peak.
            http2_window_refill_threshold = maps:get(window_refill_threshold, Http2, undefined),
            http2_max_concurrent_streams = MaxStreams,
            http2_max_header_block = MaxHeaderBlock,
            http2_max_header_list_size = MaxHeaderListSize,
            http2_active = Active,
            http2_send_stall_timeout = SendStallTimeout,
            http2_linger_timeout = Linger
        })
    );
flatten_protocol_entry(
    {http3, #{
        listeners := Listeners,
        max_header_block := MaxHeaderBlock,
        max_streams_bidi := MaxStreamsBidi,
        max_field_section_size := MaxFieldSection,
        qpack_max_table_capacity := QpackMaxTableCapacity,
        qpack_blocked_streams := QpackBlockedStreams,
        send_stall_timeout := SendStallTimeout
    }},
    ProtoOpts
) ->
    ProtoOpts#proto_opts{
        http3_listeners = Listeners,
        http3_max_header_block = MaxHeaderBlock,
        http3_max_streams_bidi = MaxStreamsBidi,
        http3_max_field_section_size = MaxFieldSection,
        http3_qpack_max_table_capacity = QpackMaxTableCapacity,
        http3_qpack_blocked_streams = QpackBlockedStreams,
        http3_send_stall_timeout = SendStallTimeout
    }.

-spec http2_defaults() -> http2_opts().
http2_defaults() ->
    #{
        conn_window => ?MAX_LIMIT,
        stream_window => 16777216,
        max_concurrent_streams => 100,
        max_header_block => 16384,
        %% Placeholder: resolved to `2 * max_header_block` when not set
        %% explicitly (see `resolve_max_header_list_size/2`).
        max_header_list_size => 32768,
        active => 16,
        ping_policy => ?DEFAULT_PING_POLICY,
        control_frame_policy => ?DEFAULT_CONTROL_FRAME_POLICY,
        send_stall_timeout => 60000,
        linger_timeout => 1000,
        connection_age => false
    }.

-spec validate_http2_opts(map(), term()) -> http2_opts().
validate_http2_opts(Opts, Raw) ->
    Defaults = http2_defaults(),
    Merged = maps:fold(
        fun(K, V, Acc) ->
            %% `window_refill_threshold` has no default entry: unset,
            %% each window refills at half its own peak.
            case K =:= window_refill_threshold orelse is_map_key(K, Defaults) of
                false ->
                    error({invalid_listener_opt, protocols, Raw});
                true when K =:= active -> Acc#{K => validate_http2_active(V, Raw)};
                true when K =:= ping_policy -> Acc#{K => validate_ping_policy(V, Raw)};
                true when K =:= control_frame_policy ->
                    Acc#{K => validate_control_frame_policy(V, Raw)};
                true when K =:= connection_age -> Acc#{K => validate_connection_age(V, Raw)};
                true when K =:= send_stall_timeout ->
                    Acc#{K => validate_send_stall_timeout(V, Raw)};
                true when K =:= linger_timeout, V =:= 0 -> Acc#{K => V};
                true when is_integer(V), V >= 1, V =< ?MAX_LIMIT -> Acc#{K => V};
                true ->
                    error({invalid_listener_opt, protocols, Raw})
            end
        end,
        Defaults,
        Opts
    ),
    resolve_max_header_list_size(Merged, Opts).

%% `false`, or a map whose keys left out take the default's.
-spec validate_ping_policy(term(), term()) -> false | map().
validate_ping_policy(false, _Raw) ->
    false;
validate_ping_policy(Policy, Raw) when is_map(Policy) ->
    maps:fold(
        fun(K, V, Acc) ->
            case valid_ping_policy_opt(K, V) of
                true -> Acc#{K => V};
                false -> error({invalid_listener_opt, protocols, Raw})
            end
        end,
        ?DEFAULT_PING_POLICY,
        Policy
    );
validate_ping_policy(_Policy, Raw) ->
    error({invalid_listener_opt, protocols, Raw}).

%% Milliseconds, or `infinity` for no limit.
-spec validate_send_stall_timeout(term(), term()) -> wait_ms().
validate_send_stall_timeout(infinity, _Raw) ->
    infinity;
validate_send_stall_timeout(Timeout, _Raw) when
    is_integer(Timeout), Timeout >= 1, Timeout =< ?MAX_TIMEOUT_MS
->
    Timeout;
validate_send_stall_timeout(_Timeout, Raw) ->
    error({invalid_listener_opt, protocols, Raw}).

%% `false`, or a map whose keys left out take the default's.
-spec validate_control_frame_policy(term(), term()) -> false | map().
validate_control_frame_policy(false, _Raw) ->
    false;
validate_control_frame_policy(Policy, Raw) when is_map(Policy) ->
    case maps:merge(?DEFAULT_CONTROL_FRAME_POLICY, Policy) of
        #{max := Max, window := Window} = Policy1 when
            map_size(Policy1) =:= 2,
            is_integer(Max),
            Max >= 1,
            Max =< ?MAX_LIMIT,
            is_integer(Window),
            Window >= 1,
            Window =< ?MAX_TIMEOUT_MS
        ->
            Policy1;
        #{} ->
            error({invalid_listener_opt, protocols, Raw})
    end;
validate_control_frame_policy(_Policy, Raw) ->
    error({invalid_listener_opt, protocols, Raw}).

%% The `control_frame_policy` fields, left `undefined` when it is off.
-spec flatten_control_frame_policy(false | map(), roadrunner_conn:proto_opts()) ->
    roadrunner_conn:proto_opts().
flatten_control_frame_policy(false, ProtoOpts) ->
    ProtoOpts;
flatten_control_frame_policy(#{max := Max, window := Window}, ProtoOpts) ->
    ProtoOpts#proto_opts{http2_control_frame_max = Max, http2_control_frame_window = Window}.

%% `false`, or a map with `max` and maybe `grace` (`infinity` unless set).
-spec validate_connection_age(term(), term()) -> false | map().
validate_connection_age(false, _Raw) ->
    false;
validate_connection_age(#{max := Max} = Age, Raw) when
    is_integer(Max), Max >= 1, Max =< ?MAX_TIMEOUT_MS
->
    case maps:merge(#{grace => infinity}, Age) of
        #{grace := Grace} = Age1 when
            map_size(Age1) =:= 2,
            (Grace =:= infinity orelse
                (is_integer(Grace) andalso Grace >= 0 andalso Grace =< ?MAX_TIMEOUT_MS))
        ->
            Age1;
        #{} ->
            error({invalid_listener_opt, protocols, Raw})
    end;
validate_connection_age(_Age, Raw) ->
    error({invalid_listener_opt, protocols, Raw}).

-spec valid_ping_policy_opt(term(), term()) -> boolean().
valid_ping_policy_opt(min_time, V) -> is_integer(V) andalso V >= 1 andalso V =< ?MAX_TIMEOUT_MS;
valid_ping_policy_opt(permit_without_stream, V) -> is_boolean(V);
valid_ping_policy_opt(max_strikes, V) -> is_integer(V) andalso V >= 0 andalso V =< ?MAX_LIMIT;
valid_ping_policy_opt(_Key, _V) -> false.

%% `true` is rejected: an always-active socket has no bound on unread
%% data, so a fast peer could fill the mailbox. `32767` is the largest
%% count `inet:setopts/2` and `ssl:setopts/2` accept. HTTP/1's `active`
%% takes the same values.
-spec validate_http2_active(term(), term()) -> active().
validate_http2_active(once, _Raw) ->
    once;
validate_http2_active(N, _Raw) when is_integer(N), N >= 1, N =< 32767 ->
    N;
validate_http2_active(_, Raw) ->
    error({invalid_listener_opt, protocols, Raw}).

%% MAX_HEADER_LIST_SIZE defaults to 2x the resolved encoded-block cap so
%% raising `max_header_block` lifts both gates together; an explicit value
%% (already range-checked above) is kept as-is.
-spec resolve_max_header_list_size(http2_opts(), map()) -> http2_opts().
resolve_max_header_list_size(Merged, Opts) when is_map_key(max_header_list_size, Opts) ->
    Merged;
resolve_max_header_list_size(#{max_header_block := MaxHeaderBlock} = Merged, _Opts) ->
    Merged#{max_header_list_size => 2 * MaxHeaderBlock}.

%% The `connection_age` fields, left `undefined` when it is off.
-spec flatten_connection_age(false | map(), roadrunner_conn:proto_opts()) ->
    roadrunner_conn:proto_opts().
flatten_connection_age(false, ProtoOpts) ->
    ProtoOpts;
flatten_connection_age(#{max := Max, grace := Grace}, ProtoOpts) ->
    ProtoOpts#proto_opts{http2_connection_age_max = Max, http2_connection_age_grace = Grace}.

%% The `ping_policy` fields, left `undefined` when the policy is off.
-spec flatten_ping_policy(false | map(), roadrunner_conn:proto_opts()) ->
    roadrunner_conn:proto_opts().
flatten_ping_policy(false, ProtoOpts) ->
    ProtoOpts;
flatten_ping_policy(
    #{min_time := MinTime, permit_without_stream := Permit, max_strikes := MaxStrikes},
    ProtoOpts
) ->
    ProtoOpts#proto_opts{
        http2_ping_min_time = MinTime,
        http2_ping_permit_without_stream = Permit,
        http2_ping_max_strikes = MaxStrikes
    }.

-spec http3_defaults() -> http3_opts().
http3_defaults() ->
    #{
        listeners => ?DEFAULT_H3_LISTENERS,
        max_header_block => 16384,
        max_streams_bidi => ?H3_MAX_STREAMS_BIDI,
        %% Placeholder: resolved to `2 * max_header_block` when not set
        %% explicitly (see `resolve_max_field_section_size/2`).
        max_field_section_size => 32768,
        qpack_max_table_capacity => 4096,
        qpack_blocked_streams => 16,
        send_stall_timeout => 60000
    }.

-spec validate_http3_opts(map(), term()) -> http3_opts().
validate_http3_opts(Opts, Raw) ->
    Defaults = http3_defaults(),
    Merged = maps:fold(
        fun
            (secret, V, Acc) when is_binary(V), byte_size(V) >= ?MIN_H3_SECRET ->
                Acc#{secret => V};
            (send_stall_timeout, V, Acc) ->
                Acc#{send_stall_timeout => validate_send_stall_timeout(V, Raw)};
            (K, V, Acc) ->
                validate_http3_int_opt(K, V, Acc, Defaults, Raw)
        end,
        Defaults,
        Opts
    ),
    resolve_max_field_section_size(Merged, Opts).

%% One integer-valued http3 opt (anything else, a short or non-binary
%% `secret` included, is invalid).
-spec validate_http3_int_opt(term(), term(), http3_opts(), http3_opts(), term()) -> http3_opts().
validate_http3_int_opt(K, V, Acc, Defaults, Raw) ->
    %% `listeners` caps at the reuseport-pool limit; `max_header_block`
    %% (a byte size), `max_streams_bidi` (a stream count),
    %% `max_field_section_size` and `qpack_max_table_capacity` (byte sizes)
    %% and `qpack_blocked_streams` (a stream count) go up to the 31-bit
    %% ceiling. Only the QPACK opts may be 0: no dynamic table, or no
    %% stream waiting on it.
    {Min, Max} =
        case K of
            listeners -> {1, ?MAX_H3_LISTENERS};
            max_header_block -> {1, ?MAX_LIMIT};
            max_streams_bidi -> {1, ?MAX_LIMIT};
            max_field_section_size -> {1, ?MAX_LIMIT};
            qpack_max_table_capacity -> {0, ?MAX_LIMIT};
            qpack_blocked_streams -> {0, ?MAX_LIMIT};
            _ -> {1, 0}
        end,
    case is_map_key(K, Defaults) of
        false -> error({invalid_listener_opt, protocols, Raw});
        true when is_integer(V), V >= Min, V =< Max -> Acc#{K => V};
        true -> error({invalid_listener_opt, protocols, Raw})
    end.

%% MAX_FIELD_SECTION_SIZE defaults to 2x the resolved encoded-block cap so
%% raising `max_header_block` lifts both gates together; an explicit value
%% (already range-checked above) is kept as-is.
-spec resolve_max_field_section_size(http3_opts(), map()) -> http3_opts().
resolve_max_field_section_size(Merged, Opts) when is_map_key(max_field_section_size, Opts) ->
    Merged;
resolve_max_field_section_size(#{max_header_block := MaxHeaderBlock} = Merged, _Opts) ->
    Merged#{max_field_section_size => 2 * MaxHeaderBlock}.

%% The `ws_buffer` proto opt: an explicit `ws.recv_buffer` as is; unset,
%% adaptive from the listener's `idle_recv_buffer` up to its `recv_buffer`
%% (`roadrunner_ws_session:apply_ws_buffer/2`).
-spec ws_buffer(pos_integer() | undefined, pos_integer(), pos_integer()) ->
    pos_integer() | {adaptive, pos_integer(), pos_integer()}.
ws_buffer(undefined, Idle, Max) -> {adaptive, Idle, Max};
ws_buffer(WsBuffer, _Base, _Max) -> WsBuffer.

%% A WebSocket session's heap floor as `{Min, Cap}`: `ws.heap_floor`'s
%% `min` (default 2586) and `max`, which defaults to the listener's
%% `handler_spawn.heap_floor`; the cap is `0` when either is `false`.
-spec ws_heap_floor(heap_floor() | undefined, opts()) ->
    {non_neg_integer(), non_neg_integer()}.
ws_heap_floor(false, _Opts) ->
    {?DEFAULT_WS_HEAP_FLOOR_MIN, 0};
ws_heap_floor(undefined, Opts) ->
    ws_heap_floor(#{}, Opts);
ws_heap_floor(#{} = Floor, Opts) ->
    Cap =
        case Floor of
            #{max := Words} -> Words;
            #{} -> heap_floor_cap(heap_floor(Opts))
        end,
    {maps:get(min, Floor, ?DEFAULT_WS_HEAP_FLOOR_MIN), Cap}.

%% The connection heap floor's cap as a WebSocket session's default `max`:
%% `0` (off) when the connection's is off.
-spec heap_floor_cap(pos_integer() | undefined) -> non_neg_integer().
heap_floor_cap(undefined) -> 0;
heap_floor_cap(Words) -> Words.

-spec ws_defaults() ->
    #{
        max_frame_size := non_neg_integer(),
        max_message_size := non_neg_integer(),
        max_unfinished_bytes := limit_or_infinity(),
        recv_buffer := undefined,
        hibernate_after := infinity,
        compress := false,
        idle_timeout := infinity,
        active := undefined,
        heap_floor := undefined
    }.
ws_defaults() ->
    #{
        max_frame_size => ?DEFAULT_WS_MAX_FRAME_SIZE,
        max_message_size => ?DEFAULT_WS_MAX_MESSAGE_SIZE,
        max_unfinished_bytes => ?DEFAULT_WS_MAX_UNFINISHED_BYTES,
        %% `undefined` = adaptive (`ws_buffer/3`).
        recv_buffer => undefined,
        %% `infinity` = the session's receive never times out into a
        %% hibernate — the `after infinity` clause is dead by the
        %% receive's own semantics, so the default costs nothing.
        hibernate_after => infinity,
        %% Off: a compressed connection holds zlib state for its
        %% lifetime, and whether that pays depends on the traffic.
        compress => false,
        %% `infinity` = no idle timer is armed.
        idle_timeout => infinity,
        %% `undefined` = per transport: `once` on plain TCP, `16` on TLS
        %% (`roadrunner_ws_session:read_mode/2`).
        active => undefined,
        %% `undefined` = the listener's `handler_spawn.heap_floor`, with
        %% the default `min` (`ws_heap_floor/2`).
        heap_floor => undefined
    }.

%% Resolve the `ws` opts map against defaults, rejecting unknown keys
%% and out-of-range values (mirroring `validate_http2_opts/2`). A
%% reassembled message is built from frames, so a single unfragmented
%% frame is also a whole message: `max_message_size` below
%% `max_frame_size` is contradictory and rejected at startup. Left out,
%% `max_message_size` follows a larger `max_frame_size`, so raising the
%% frame cap alone still starts.
-spec validate_ws_opts(term()) ->
    #{
        max_frame_size := non_neg_integer(),
        max_message_size := non_neg_integer(),
        max_unfinished_bytes := limit_or_infinity(),
        recv_buffer := pos_integer() | undefined,
        hibernate_after := wait_ms(),
        compress := roadrunner_ws:compress(),
        idle_timeout := wait_ms(),
        active := active() | undefined,
        heap_floor := heap_floor() | undefined
    }.
validate_ws_opts(Opts) when is_map(Opts) ->
    Defaults = ws_defaults(),
    Resolved = maps:fold(
        fun(K, V, Acc) ->
            case is_map_key(K, Defaults) andalso valid_ws_opt(K, V) of
                true -> Acc#{K => V};
                false -> error({invalid_listener_opt, ws, Opts})
            end
        end,
        Defaults,
        Opts
    ),
    #{max_frame_size := Frame, max_message_size := Msg} = Resolved,
    case Opts of
        #{max_message_size := _} ->
            Msg >= Frame orelse
                error({listener_opt_conflict, ws, Opts, max_message_size_below_max_frame_size}),
            Resolved;
        #{} ->
            Resolved#{max_message_size := max(Frame, Msg)}
    end;
validate_ws_opts(Other) ->
    error({invalid_listener_opt, ws, Other}).

%% Per-key range check for the `ws` sub-opts. The size caps allow 0
%% (reject every frame / message), and `max_unfinished_bytes` also
%% `infinity` (no budget); `recv_buffer` is a buffer size, and
%% `hibernate_after` and `idle_timeout` idle intervals (`infinity` for
%% never), so zero is meaningless and rejected for each. `active` takes what HTTP/2's does: `true` is
%% rejected (an always-active socket has no bound on unread data), and
%% `32767` is the largest count `inet:setopts/2` and `ssl:setopts/2`
%% accept. `heap_floor` is `false` or a map of a positive `max` and a
%% non-negative `min`, each optional.
-spec valid_ws_opt(
    max_frame_size
    | max_message_size
    | max_unfinished_bytes
    | recv_buffer
    | hibernate_after
    | compress
    | idle_timeout
    | active
    | heap_floor,
    term()
) ->
    boolean().
valid_ws_opt(active, V) ->
    V =:= once orelse (is_integer(V) andalso V >= 1 andalso V =< 32767);
valid_ws_opt(compress, V) when is_map(V) ->
    maps:fold(fun(K, N, Ok) -> Ok andalso valid_compress_opt(K, N) end, true, V);
valid_ws_opt(compress, V) ->
    is_boolean(V);
valid_ws_opt(idle_timeout, V) ->
    valid_wait_ms(V);
valid_ws_opt(recv_buffer, V) ->
    is_integer(V) andalso V >= 1 andalso V =< ?MAX_LIMIT;
valid_ws_opt(heap_floor, false) ->
    true;
valid_ws_opt(heap_floor, V) when is_map(V) ->
    maps:fold(fun(K, N, Ok) -> Ok andalso valid_heap_floor_opt(K, N) end, true, V);
valid_ws_opt(heap_floor, _V) ->
    false;
valid_ws_opt(hibernate_after, V) ->
    valid_wait_ms(V);
valid_ws_opt(max_unfinished_bytes, infinity) ->
    true;
valid_ws_opt(_SizeCap, V) ->
    is_integer(V) andalso V >= 0 andalso V =< ?MAX_LIMIT.

%% A `t:wait_ms/0`: `infinity`, the default, is never. The cap is the
%% longest a `receive` waits, as for the top-level `hibernate_after`, since
%% the session's `hibernate_after` is a `receive` timeout.
-spec valid_wait_ms(term()) -> boolean().
valid_wait_ms(infinity) -> true;
valid_wait_ms(V) -> is_integer(V) andalso V >= 1 andalso V =< ?MAX_TIMEOUT_MS.

-spec valid_heap_floor_opt(term(), term()) -> boolean().
valid_heap_floor_opt(max, V) -> is_integer(V) andalso V > 0;
valid_heap_floor_opt(min, V) -> is_integer(V) andalso V >= 0;
valid_heap_floor_opt(_Key, _V) -> false.

%% A `ws.compress` map entry: zlib's raw deflate takes windows 9..15 and
%% raw inflate 8..15 (`t:roadrunner_ws:compress_opts/0`).
-spec valid_compress_opt(term(), term()) -> boolean().
valid_compress_opt(server_window_bits, N) -> is_integer(N) andalso N >= 9 andalso N =< 15;
valid_compress_opt(client_window_bits, N) -> is_integer(N) andalso N >= 8 andalso N =< 15;
valid_compress_opt(mem_level, N) -> is_integer(N) andalso N >= 1 andalso N =< 9;
valid_compress_opt(_Key, _N) -> false.

%% Validate the `recv_buffer` opt (an inet buffer size — zero is
%% meaningless) rather than passing a bad value into `gen_tcp:listen/2`,
%% where it would surface as an opaque `{listen_failed, _}`. Mirrors the
%% strict `ws.recv_buffer` validation.
-spec validate_recv_buffer(unchecked_opts()) -> pos_integer().
validate_recv_buffer(Opts) ->
    case maps:get(recv_buffer, Opts, ?DEFAULT_RECV_BUFFER) of
        N when is_integer(N), N >= 1, N =< ?MAX_LIMIT -> N;
        Bad -> error({invalid_listener_opt, recv_buffer, Bad})
    end.

%% The validated `idle_recv_buffer`, lowered to `recv_buffer` when above
%% it: a listener that lowers `recv_buffer` for memory gets a socket
%% buffer no larger than that.
-spec idle_recv_buffer(unchecked_opts()) -> pos_integer().
idle_recv_buffer(Opts) ->
    case maps:get(idle_recv_buffer, Opts, ?DEFAULT_IDLE_RECV_BUFFER) of
        N when is_integer(N), N >= 1, N =< ?MAX_LIMIT -> min(N, validate_recv_buffer(Opts));
        Bad -> error({invalid_listener_opt, idle_recv_buffer, Bad})
    end.

%% Validate the `rate_limit` opt and, when set, create its per-listener ETS
%% bucket store. `undefined` (the default) skips the guard entirely.
-spec build_rate_limit(term()) -> undefined | roadrunner_conn:rate_limit().
build_rate_limit(RawOpt) ->
    case validate_rate_limit(RawOpt) of
        undefined ->
            undefined;
        Config ->
            %% Anonymous public table, one per listener, owned by this
            %% gen_server so it dies with the listener. `write_concurrency, auto`
            %% adapts the lock count to load (matching the QUIC CID registry);
            %% no `read_concurrency` — each request reads then writes the same
            %% key (interleaved RMW), the one pattern it would slow down.
            Config#{
                table => ets:new(roadrunner_rate_limit, [
                    set, public, {write_concurrency, auto}
                ])
            }
    end.

-spec validate_rate_limit(term()) ->
    undefined
    | #{
        rate := pos_integer(),
        burst => pos_integer(),
        period => pos_integer(),
        sweep_interval := pos_integer()
    }.
validate_rate_limit(undefined) ->
    undefined;
validate_rate_limit(Opts) ->
    case roadrunner_rate_limit:valid(Opts, [rate, burst, period, sweep_interval]) of
        true -> maps:merge(#{sweep_interval => 10000}, Opts);
        false -> error({invalid_listener_opt, rate_limit, Opts})
    end.

build_dispatch(#{routes := Module} = Opts, _ListenerName) when is_atom(Module) ->
    bake_dispatch(Module, Opts, #{}, no_state);
build_dispatch(#{routes := {Module, State}} = Opts, _ListenerName) when is_atom(Module) ->
    bake_dispatch(Module, Opts, #{}, {state, State});
build_dispatch(#{routes := #{handler := Module} = Route} = Opts, _ListenerName) when
    is_atom(Module)
->
    StateArg =
        case Route of
            #{state := S} -> {state, S};
            _ -> no_state
        end,
    bake_dispatch(Module, Opts, Route, StateArg);
build_dispatch(#{routes := Routes}, ListenerName) when is_list(Routes) ->
    {router, ListenerName};
build_dispatch(Opts, _ListenerName) ->
    bake_dispatch(roadrunner_default_handler, Opts, #{}, no_state).

%% Single-handler dispatch counterpart of the router's compile path.
%% Defers to `roadrunner_middleware:compile_pipeline/3` after combining
%% the listener-wide and per-handler mws lists. State is exposed
%% alongside the pipeline so `roadrunner_router:match/3`-shaped
%% callers (and other introspection paths) can read it without
%% running the pipeline. `Route` is the map form's, empty for the others.
-spec bake_dispatch(
    module(),
    opts(),
    map(),
    no_state | {state, term()}
) -> roadrunner_conn:dispatch().
bake_dispatch(Handler, Opts, Route, StateArg0) ->
    Limits =
        case roadrunner_router:handler_limits(Handler, Route) of
            {ok, Known} -> Known;
            {error, Reason} -> error(Reason)
        end,
    %% The handler's `init_route/1` runs here, as it does for a routed one.
    StateArg = roadrunner_router:init_handler_state(undefined, Handler, StateArg0),
    HandlerMws = maps:get(middlewares, Route, []),
    ListenerMws = maps:get(middlewares, Opts, []),
    Pipeline = roadrunner_middleware:compile_pipeline(
        ListenerMws ++ HandlerMws, Handler, StateArg
    ),
    State =
        case StateArg of
            no_state -> undefined;
            {state, S} -> S
        end,
    case Limits of
        undefined -> {handler, Handler, Pipeline, State};
        _ -> {handler, Handler, Pipeline, State, Limits}
    end.

-doc false.
-spec handle_call(
    port
    | quic_port
    | info
    | status
    | {drain, non_neg_integer()}
    | {reload_routes, term()},
    gen_server:from(),
    #state{}
) -> {reply, term(), #state{}} | {noreply, #state{}}.
handle_call(port, _From, #state{port = Port} = State) ->
    {reply, Port, State};
handle_call(quic_port, _From, #state{quic_listener = undefined} = State) ->
    {reply, undefined, State};
handle_call(quic_port, _From, #state{quic_listener = QuicPool} = State) ->
    {reply, quic_pool_port(QuicPool), State};
handle_call(status, _From, #state{phase = Phase} = State) ->
    {reply, Phase, State};
handle_call({drain, Timeout}, From, #state{phase = accepting} = State) ->
    {noreply, start_drain(State, Timeout, From)};
handle_call({drain, _Timeout}, From, #state{drain = #{waiters := Waiters} = Drain} = State) ->
    %% A drain is already running: this caller gets its result too.
    {noreply, State#state{drain = Drain#{waiters := [From | Waiters]}}};
handle_call({reload_routes, Routes}, _From, State) ->
    {Reply, State1} = do_reload_routes(State, Routes),
    {reply, Reply, State1};
handle_call(
    {notify_drain, Deadline}, _From, #state{proto_opts = #proto_opts{drain_table = Table}} = State
) ->
    {reply, notify_conns(Table, Deadline), State};
handle_call(
    {register_for_drain, Pid}, _From, #state{proto_opts = #proto_opts{drain_table = Table}} = State
) ->
    %% Its row says it holds no `max_clients` slot, unless `Pid` is a conn,
    %% which is registered already and keeps the row that says it does.
    _ = ets:insert_new(Table, {Pid, no_slot}),
    {reply, ok, State};
handle_call(info, _From, #state{proto_opts = ProtoOpts, listen_sockets = LSockets} = State) ->
    #state{dropped_datagrams = DroppedDatagrams} = State,
    #proto_opts{
        client_counter = ClientCounter,
        requests_counter = RequestsCounter,
        rejected_counter = RejectedCounter,
        accept_steps = AcceptSteps,
        throttled_counter = ThrottledCounter,
        rate_limited_counter = RateLimitedCounter,
        linger_budget = {_, _, MaxLingering} = LingerBudget,
        max_clients = MaxClients,
        max_concurrent_requests = MaxConcurrentRequests,
        ws_unfinished = Unfinished
    } = ProtoOpts,
    {Lingering, LingersSkipped} = roadrunner_conn:linger_counts(LingerBudget),
    {MaxUnfinished, UnfinishedBytes, UnfinishedRejected} =
        roadrunner_ws_session:unfinished_counts(Unfinished),
    Reply = #{
        active_clients => counters:get(ClientCounter, 1),
        max_clients => MaxClients,
        requests_served => atomics:get(RequestsCounter, 1),
        rejected => atomics:get(RejectedCounter, 1),
        accept_turns => roadrunner_acceptor:turns(AcceptSteps),
        max_concurrent_requests => MaxConcurrentRequests,
        throttled => atomics:get(ThrottledCounter, 1),
        rate_limited => atomics:get(RateLimitedCounter, 1),
        max_lingering => MaxLingering,
        lingering => Lingering,
        lingers_skipped => LingersSkipped,
        dropped_datagrams => atomics:get(DroppedDatagrams, 1),
        routes => route_info(State),
        ws => #{
            max_unfinished_bytes => MaxUnfinished,
            unfinished_bytes => UnfinishedBytes,
            unfinished_rejected => UnfinishedRejected
        }
    },
    {reply, {Reply, LSockets}, State}.

%% What `info/1` reports of each route ceiling in the table, in table order.
-spec route_info(#state{}) ->
    [
        #{
            path := binary(),
            methods := [binary()] | undefined,
            max_concurrent_requests := pos_integer(),
            in_flight := non_neg_integer(),
            queued := non_neg_integer(),
            throttled := non_neg_integer()
        }
    ].
route_info(#state{route_ceilings = Keys, route_keepers = Keepers}) ->
    [
        (roadrunner_route_keeper:stats({Table, Counts}))#{path => Path, methods => Methods}
     || {Path, Methods} = Key <- Keys,
        #route_keeper{table = Table, counts = Counts} <- [maps:get(Key, Keepers)]
    ].

-spec do_reload_routes(#state{}, term()) ->
    {
        ok
        | {error, no_routes}
        | {error, routes_are_no_list}
        | {error, roadrunner_router:validation_error()}
        | {error, {route_queues_reach_max_concurrent_requests, pos_integer(), pos_integer()}}
        | {error, {unknown_listener_opts, pos_integer(), [roadrunner_unknown_opts:found()]}}
        | {error, {init_failed, term()}},
        #state{}
    }.
do_reload_routes(
    #state{
        proto_opts =
            #proto_opts{dispatch = {router, Name}, middlewares = ListenerMws} = ProtoOpts,
        route_buckets = RouteBuckets
    } = State,
    Routes
) when length(Routes) >= 0 ->
    %% Check the replacement before touching anything. `compile/2` raises on a
    %% table that cannot work, and raising from here would take down a listener
    %% (and the caller) that has a perfectly good table already published, so
    %% the verdict comes back as a value and a bad table is simply refused.
    maybe
        ok ?= roadrunner_router:validate(Routes),
        ok ?= check_route_queues(Routes, ProtoOpts),
        ok ?= known_in_routes(Routes),
        reload_compiled(State, Routes, Name, ProtoOpts, RouteBuckets, ListenerMws)
    else
        {error, _Reason} = Error -> {Error, State}
    end;
do_reload_routes(#state{proto_opts = #proto_opts{dispatch = {router, _Name}}} = State, _Routes) ->
    {{error, routes_are_no_list}, State};
do_reload_routes(State, _Routes) ->
    {{error, no_routes}, State}.

%% Compile a validated replacement table and publish it. Once `validate/1`
%% has passed, compiling can only fail in a hook that runs for the new table,
%% a handler's `init_route/1` or a middleware's `init/1` (a bad static option,
%% say). That failure is refused like a bad table, as `{error, {init_failed,
%% Reason}}`, so the listener keeps serving the table it has.
-spec reload_compiled(
    #state{},
    roadrunner_router:routes(),
    atom(),
    roadrunner_conn:proto_opts(),
    ets:table() | undefined,
    roadrunner_middleware:middlewares()
) -> {ok | {error, {init_failed, term()}}, #state{}}.
reload_compiled(State, Routes, Name, ProtoOpts, RouteBuckets, ListenerMws) ->
    #proto_opts{body_buffering = BodyBuffering} = ProtoOpts,
    Specs = route_ceilings(Routes, ProtoOpts),
    %% A route new to the table gets its keeper before the table compiles; a
    %% table that fails to compile stops it again.
    {Keepers, Started} = start_route_keepers(Specs, State#state.route_keepers),
    try
        roadrunner_router:compile(
            Routes, ListenerMws, BodyBuffering, route_ceiling_counts(Specs, Keepers, Name)
        )
    of
        Compiled ->
            %% The first table with a route `rate_limit` gets the bucket
            %% store, published before the routes that use it.
            RouteBuckets1 =
                case RouteBuckets =:= undefined andalso route_rate_limited(Routes) of
                    true -> new_route_buckets(Name, ProtoOpts);
                    false -> RouteBuckets
                end,
            Settled = settle_route_keepers(Specs, Keepers, Started),
            persistent_term:put({roadrunner_routes, Name}, Compiled),
            {ok, State#state{
                route_buckets = RouteBuckets1,
                route_keepers = Settled,
                route_ceilings = [Key || {Key, _Max, _Mode} <- Specs]
            }}
    catch
        _Class:Reason ->
            {
                {error, {init_failed, Reason}},
                stop_route_keepers(Started, State#state{route_keepers = Keepers})
            }
    end.

%% Stop taking new connections, and tell the open ones to wind down once the
%% acceptors have ended (`tell_draining/1`): until then one can still have a
%% new connection in hand. The listener keeps answering calls meanwhile.
-spec start_drain(#state{}, non_neg_integer(), gen_server:from()) -> #state{}.
start_drain(
    #state{
        listen_sockets = LSockets,
        acceptors = Acceptors,
        unix_socket_file = UnixFile,
        quic_accept_gate = QuicAcceptGate
    } = State,
    Timeout,
    From
) ->
    %% Stop taking new connections on both transports first. Close the TCP
    %% listen sockets so accept fails and acceptors exit, and close the QUIC
    %% accept gate so a new client's Initial is dropped. Existing TCP conns
    %% keep their own sockets, and existing h3 conns keep routing, so both
    %% drain below.
    ok = close_tcp(LSockets, UnixFile),
    ok = close_quic_accept_gate(QuicAcceptGate),
    Draining = State#state{
        listen_sockets = roadrunner_secret:new(closed),
        phase = draining,
        drain = #{
            deadline => erlang:monotonic_time(millisecond) + Timeout,
            waiters => [From],
            told => false
        }
    },
    case map_size(Acceptors) of
        0 ->
            tell_draining(Draining);
        _ ->
            %% Also with a shorter `Timeout`: a connection still in hand then
            %% would be left behind, untold, when the listener ends.
            _ = erlang:send_after(?ACCEPTORS_END_MS, self(), acceptors_late),
            Draining
    end.

%% Tell the open connections to wind down; the `drain_check` timer then
%% waits for them. A connection started after this would never hear it and
%% would hold the drain to its deadline, so it runs once every acceptor has
%% ended, each having registered the connections it took, or when they take
%% too long (`acceptors_late`).
-spec tell_draining(#state{}) -> #state{}.
tell_draining(
    #state{
        proto_opts = #proto_opts{drain_table = Table},
        drain = #{deadline := Deadline, told := false} = Drain
    } = State
) ->
    ok = notify_conns(Table, Deadline),
    self() ! drain_reconcile,
    self() ! drain_check,
    State#state{drain = Drain#{told := true}};
tell_draining(State) ->
    State.

%% Whether a drain has told the connections (`tell_draining/1`).
-spec told(undefined | #{told := boolean(), _ => _}) -> boolean().
told(#{told := Told}) -> Told;
told(undefined) -> false.

%% A linked process other than a route keeper ended: an acceptor, the
%% overload queue or the QUIC pool.
-spec linked_exit(pid(), term(), #state{}) -> {noreply, #state{}} | {stop, term(), #state{}}.
linked_exit(
    Pid,
    Reason,
    #state{phase = Phase, acceptors = Acceptors, quic_listener = QuicPool} = State
) ->
    case maps:take(Pid, Acceptors) of
        {_Number, Left} when Phase =:= draining ->
            %% Its listen socket is closed, so it was to end, however it did.
            case map_size(Left) of
                0 -> {noreply, tell_draining(State#state{acceptors = Left})};
                _ -> {noreply, State#state{acceptors = Left}}
            end;
        {_Number, _Left} when Reason =:= normal ->
            %% It found its listen socket closed, though nothing here closed
            %% it: no client would be taken any more, with no sign of it.
            {stop, closed_from_outside(init:get_status()), State};
        {Number, Left} ->
            replace_acceptor(Number, Reason, State#state{acceptors = Left});
        error when Reason =:= normal ->
            {noreply, State};
        error when Reason =:= shutdown, Pid =:= QuicPool, Phase =:= accepting ->
            %% The pool is a supervisor, and one that has restarted its children too
            %% often gives up with `shutdown`. As the reason of the listener that
            %% would say that it was told to stop, and it would stay down.
            {stop, {quic_pool_ended, shutdown}, State};
        error ->
            %% The listener goes down with it, as it would without trapping
            %% exits, but through `terminate/2`, and its supervisor restarts
            %% it.
            {stop, Reason, State}
    end.

-doc false.
%% Why the listener ends when its listen socket was closed from outside, by the
%% status of the node. As the node stops, nothing is wrong: `ssl` stops before
%% Roadrunner if a listener has started it, and takes no client from then on.
%% The listener ends as if it was told to. A crash would be logged, and
%% `roadrunner_sup` would start it again in vain until it gives up, which
%% ends every other listener too.
-spec closed_from_outside({Status :: atom(), Progress :: term()}) ->
    shutdown | listen_socket_closed.
closed_from_outside({stopping, _Progress}) -> shutdown;
closed_from_outside({_Running, _Progress}) -> listen_socket_closed.

%% Start a new acceptor for one that ended while the listener serves, after a
%% moment: right away it would meet what ended the old one. An acceptor that found
%% no process to spare (`roadrunner_acceptor:give_up/2`) is replaced for as long as
%% it takes. Any other end is a fault, and after `?MAX_ACCEPTOR_FAULTS` within
%% `?ACCEPTOR_FAULTS_MS` the listener goes down with the next, as something is
%% wrong that a new acceptor does not mend: its supervisor restarts it.
-spec replace_acceptor(pos_integer(), term(), #state{}) ->
    {noreply, #state{}} | {stop, term(), #state{}}.
replace_acceptor(Number, {shutdown, {no_process, Reason}}, State) ->
    ok = roadrunner_conn:warn_no_process(Reason),
    ok = start_acceptor_later(Number, ?ACCEPTOR_WAITS, ?ACCEPTOR_PAUSE_MS),
    {noreply, State};
replace_acceptor(Number, Reason, #state{acceptor_faults = Faults} = State) ->
    Now = erlang:monotonic_time(millisecond),
    case [At || At <- Faults, Now - At < ?ACCEPTOR_FAULTS_MS] of
        Recent when length(Recent) >= ?MAX_ACCEPTOR_FAULTS ->
            {stop, Reason, State};
        Recent ->
            ok = start_acceptor_later(Number, ?ACCEPTOR_WAITS, ?ACCEPTOR_AGAIN_MS),
            {noreply, State#state{acceptor_faults = [Now | Recent]}}
    end.

-spec start_acceptor_later(pos_integer(), non_neg_integer(), pos_integer()) -> ok.
start_acceptor_later(Number, Waits, Ms) ->
    _ = erlang:send_after(Ms, self(), {start_acceptor, Number, Waits}),
    ok.

%% Start the acceptor when the node has processes to spare, else look again in a
%% moment: one that starts without them ends with its first connection. After
%% `Waits` looks a few are enough, for a node that always runs near its limit.
%% Returns it, or nothing yet. Exported for a direct test.
-doc false.
-spec try_acceptor(fun(() -> {ok, pid()}), pos_integer(), integer(), non_neg_integer()) ->
    #{pid() => pos_integer()}.
try_acceptor(_Start, Number, Spare, Waits) when
    Spare < ?FEW_PROCESSES; Spare < ?SPARE_PROCESSES, Waits > 0
->
    %% Said here too: once every acceptor waits, none is left to end and say it.
    ok = roadrunner_conn:warn_no_process(system_limit),
    ok = start_acceptor_later(Number, max(0, Waits - 1), ?ACCEPTOR_AGAIN_MS),
    #{};
try_acceptor(Start, Number, _Spare, _Waits) ->
    try
        {ok, Pid} = Start(),
        #{Pid => Number}
    catch
        error:system_limit ->
            ok = roadrunner_conn:warn_no_process(system_limit),
            ok = start_acceptor_later(Number, ?ACCEPTOR_WAITS, ?ACCEPTOR_AGAIN_MS),
            #{}
    end.

%% How many more processes the node can have.
-spec spare_processes() -> integer().
spare_processes() ->
    erlang:system_info(process_limit) - erlang:system_info(process_count).

%% Check the draining connections: all gone, or past the deadline (the
%% rest are killed), ends the drain; otherwise check again shortly.
-spec check_drain(#state{}) -> {noreply, #state{}} | {stop, normal, #state{}}.
check_drain(
    #state{
        proto_opts = #proto_opts{client_counter = Counter, drain_table = Table},
        drain = #{deadline := Deadline}
    } = State
) ->
    case counters:get(Counter, 1) of
        0 ->
            finish_drain({ok, drained}, State);
        N ->
            Remaining = Deadline - erlang:monotonic_time(millisecond),
            case Remaining =< 0 of
                true ->
                    ok = kill_conns(Table, #{}),
                    finish_drain({timeout, N}, State);
                false ->
                    _ = erlang:send_after(min(50, Remaining), self(), drain_check),
                    {noreply, State}
            end
    end.

%% Answer every caller waiting on the drain, and stop.
-spec finish_drain({ok, drained} | {timeout, non_neg_integer()}, #state{}) ->
    {stop, normal, #state{}}.
finish_drain(Reply, #state{quic_listener = QuicListener, drain = #{waiters := Waiters}} = State) ->
    %% Stop the QUIC pool LAST: its listeners link the connections they
    %% spawned, so stopping it before the connections finished would kill
    %% in-flight h3 conns instead of letting them drain (each sends GOAWAY
    %% and closes once its requests finish).
    ok = stop_quic(QuicListener),
    _ = [gen_server:reply(From, Reply) || From <- Waiters],
    {stop, normal, State#state{quic_listener = undefined, phase = stopped, drain = undefined}}.

%% Best-effort broadcast to in-flight conns. Loop / SSE handlers can
%% pattern-match on `{roadrunner_drain, Deadline}` in `handle_info/3` (an
%% HTTP/2 or HTTP/3 conn passes it on to its stream workers), and a
%% WebSocket session hands it to its handler's `handle_drain/2`. An
%% HTTP/1.1 conn that is idle or still reading a request closes at once;
%% one running a non-loop handler sees it at the next keep-alive boundary,
%% or at once, as `{error, drained}`, from a `manual` body read.
%%
%% An HTTP/1.1 conn can be going on in a new process just then, whose row
%% this may miss: it looks itself whether it was told meanwhile
%% (`roadrunner_fresh_process`).
-spec notify_conns(ets:table(), integer()) -> ok.
notify_conns(Table, Deadline) ->
    ok = roadrunner_fresh_process:telling(Table, Deadline),
    Registered = ets:tab2list(Table),
    ok = ?PAUSE(telling),
    _ = [Pid ! {roadrunner_drain, Deadline} || {Pid, _Cell} <- Registered],
    roadrunner_fresh_process:told(Table).

%% End what is still registered at a drain's deadline. An HTTP/1.1 conn can
%% give its row to a new process until it is dead, so the table is looked at
%% again once they are, until there is nobody new.
-spec kill_conns(ets:table(), #{pid() => []}) -> ok.
kill_conns(Table, Killed) ->
    case [Pid || {Pid, _Cell} <- ets:tab2list(Table), not is_map_key(Pid, Killed)] of
        [] ->
            ok;
        Pids ->
            ok = ?PAUSE(killing),
            _ = [exit(Pid, kill) || Pid <- Pids],
            ok = await_ends(Pids, ?KILLED_END_MS),
            kill_conns(Table, maps:merge(Killed, maps:from_keys(Pids, [])))
    end.

-doc false.
-spec handle_cast(term(), #state{}) -> {noreply, #state{}}.
handle_cast(_Msg, State) ->
    {noreply, State}.

-doc false.
-spec handle_info(term(), #state{}) -> {noreply, #state{}} | {stop, term(), #state{}}.
handle_info(acceptors_late, #state{phase = draining} = State) ->
    {noreply, tell_draining(State)};
handle_info(drain_check, #state{phase = draining} = State) ->
    check_drain(State);
handle_info(drain_reconcile, #state{phase = draining} = State) ->
    %% A connection that died without its exit path still has its slot, and the drain would
    %% wait for it to its deadline: the next `reconcile_slots` can be a minute away, or none
    %% comes.
    ok = reconcile_slots(State),
    _ = erlang:send_after(?DRAIN_RECONCILE_MS, self(), drain_reconcile),
    {noreply, State};
handle_info(reconcile_slots, #state{reconciliation = disabled} = State) ->
    %% Race: a `slot_reconciliation` opt change between scheduling and
    %% receipt would surface as the timer firing in disabled state.
    %% Just drop it; the new config is the source of truth.
    {noreply, State};
handle_info(reconcile_slots, #state{reconciliation = #{interval := Interval}} = State) ->
    ok = reconcile_slots(State),
    _ = erlang:send_after(Interval, self(), reconcile_slots),
    {noreply, State};
handle_info(
    rate_limit_sweep,
    #state{
        proto_opts = #proto_opts{
            rate_limit = #{table := Table, sweep_interval := Interval} = RateLimit
        }
    } = State
) ->
    %% Evict the per-peer buckets full again, then reschedule. Keeps the store
    %% bounded by the peers inside their refill window.
    NowMs = erlang:monotonic_time(millisecond),
    {Rate, Cap, _Cost} = roadrunner_rate_limit:bucket(RateLimit),
    _ = roadrunner_conn:rate_limit_evict_full(Table, NowMs, Rate, Cap),
    _ = erlang:send_after(Interval, self(), rate_limit_sweep),
    {noreply, State};
handle_info(look_at_certificate, #state{quic_cert_files = {Store, TlsOpts, Before}} = State) ->
    Seen = roadrunner_redact:with_secret(TlsOpts, fun(Opts) ->
        roadrunner_quic_cert:renew(Store, Opts, Before)
    end),
    Files = {Store, TlsOpts, Seen},
    ok = look_at_certificate_later(Files),
    {noreply, State#state{quic_cert_files = Files}};
handle_info(route_rate_limit_sweep, #state{route_buckets = Table} = State) ->
    %% Drop the route buckets that are full again, then reschedule. Keeps the
    %% store bounded by the clients still inside their routes' windows.
    _ = roadrunner_route_rate_limit:evict_full(Table, erlang:monotonic_time(millisecond)),
    _ = erlang:send_after(?ROUTE_RATE_LIMIT_SWEEP_INTERVAL, self(), route_rate_limit_sweep),
    {noreply, State};
handle_info({'EXIT', Pid, _Reason}, #state{route_stopping = Stopping} = State) when
    is_map_key(Pid, Stopping)
->
    %% A route keeper this process stopped is gone, and its count with it.
    true = roadrunner_route_keeper:delete_table(maps:get(Pid, Stopping)),
    {noreply, State#state{route_stopping = maps:remove(Pid, Stopping)}};
handle_info({'EXIT', Pid, Reason}, #state{route_keepers = Keepers} = State) ->
    case route_keeper_key(Pid, Keepers) of
        {ok, Key} ->
            #{Key := #route_keeper{table = Table, counts = Counts, draining = Draining} = Keeper} =
                Keepers,
            case {Reason, Draining} of
                {{shutdown, drained}, true} ->
                    %% A route the table dropped drained: its keeper stopped in
                    %% the step it found nothing running or waiting, so nothing
                    %% was let in since, and the count goes.
                    true = roadrunner_route_keeper:delete_table(Table),
                    {noreply, State#state{route_keepers = maps:remove(Key, Keepers)}};
                _ ->
                    %% A route keeper died, or drained after a reload brought
                    %% its route back. The count is in the table and counts
                    %% this process owns, so a new keeper takes over the same
                    %% route: it watches the holders the table has, and
                    %% nothing waiting for the old one is let in.
                    {ok, NewPid} = roadrunner_route_keeper:start_link(Table, Counts, Draining),
                    {noreply, State#state{
                        route_keepers = Keepers#{Key := Keeper#route_keeper{pid = NewPid}}
                    }}
            end;
        error ->
            linked_exit(Pid, Reason, State)
    end;
handle_info(
    {start_acceptor, Number, Waits},
    #state{
        phase = accepting,
        listen_sockets = LSockets,
        proto_opts = ProtoOpts,
        acceptors = Acceptors
    } = State
) ->
    Start = fun() ->
        roadrunner_redact:with_secret(LSockets, fun(Opened) ->
            start_acceptor(Opened, ProtoOpts, Number)
        end)
    end,
    Started = try_acceptor(Start, Number, spare_processes(), Waits),
    {noreply, State#state{acceptors = maps:merge(Acceptors, Started)}};
handle_info(_Msg, State) ->
    %% A `start_acceptor` once the listener drains among them: its sockets are
    %% closed.
    {noreply, State}.

%% Give back what the connections held that died without their exit path.
-spec reconcile_slots(#state{}) -> ok.
reconcile_slots(#state{
    proto_opts =
        #proto_opts{
            client_counter = Counter,
            listener_name = Name,
            drain_table = Table,
            linger_budget = LingerBudget,
            ws_unfinished = Unfinished
        } = ProtoOpts
}) ->
    %% A conn killed while it lingers left its row in the linger budget,
    %% and a WebSocket session killed while it held part of a message left
    %% its bytes counted in the budget for unfinished messages.
    ok = roadrunner_conn:prune_lingering(LingerBudget),
    ok = roadrunner_ws_session:prune_unfinished(Unfinished),
    CounterWas = counters:get(Counter, 1),
    case reap_dead(Table, ProtoOpts) of
        {_Live, 0} ->
            ok;
        {Live, Dead} ->
            ok = counters:sub(Counter, 1, Dead),
            LiveBounded = min(Live, CounterWas),
            logger:notice(#{
                msg => "roadrunner_listener reconciled orphan slots",
                listener_name => Name,
                released => Dead,
                counter_was => CounterWas,
                live_conns_bounded => LiveBounded
            }),
            ok = roadrunner_event:slots_reconciled(Name, Dead, CounterWas, LiveBounded)
    end.

%% Remove the rows of the processes that died registered, and count the
%% conns: those alive, and those whose row went, each of which left its
%% `max_clients` slot behind. A conn leaves the registry on its exit path
%% before it gives its slot back, so a dead one still there died without
%% it, and one that ended normally while this runs has no row to take. The
%% registry is never compared with the counter: conns come and go between
%% the two reads. The in-flight request slots in a dead conn's cell, which
%% only its row records, are released at once.
-spec reap_dead(ets:table(), roadrunner_conn:proto_opts()) ->
    {Live :: non_neg_integer(), Dead :: non_neg_integer()}.
reap_dead(Table, ProtoOpts) ->
    lists:foldl(
        fun({Pid, Holds}, {Live, Dead} = Counts) ->
            %% One that hands its place to a new process does so in one step with its
            %% own row, which holds none from then on (`roadrunner_fresh_process`).
            case is_process_alive(Pid) of
                true when Holds =:= no_slot ->
                    Counts;
                true ->
                    {Live + 1, Dead};
                false ->
                    case ets:take(Table, Pid) of
                        [{Pid, Cell}] when Cell =/= no_slot ->
                            ok = reclaim_request_slots(Cell, ProtoOpts),
                            {Live, Dead + 1};
                        _ ->
                            %% No conn (`register_for_drain/2`), or one that
                            %% left on its exit path meanwhile.
                            Counts
                    end
            end
        end,
        {0, 0},
        [Row || {_Pid, _Holds} = Row <- ets:tab2list(Table)]
    ).

%% The in-flight slots a conn that died without its exit path still held
%% (its running workers', and grants it never read). Its cell is emptied,
%% so the slot keeper cannot release them again; its workers still
%% running stop counting from here.
-spec reclaim_request_slots(roadrunner_conn:slot_cell(), roadrunner_conn:proto_opts()) -> ok.
reclaim_request_slots(Cell, #proto_opts{
    max_concurrent_requests = Max, inflight_counter = Counter, overload = Overload
}) ->
    roadrunner_conn:reclaim_request_slots(Cell, Max, Counter, Overload).

-doc false.
-spec terminate(term(), #state{}) -> ok.
terminate(_Reason, #state{
    phase = Phase,
    listen_sockets = LSockets,
    acceptors = Acceptors,
    drain = Drain,
    unix_socket_file = UnixFile,
    quic_listener = QuicListener,
    proto_opts = #proto_opts{drain_table = Table} = ProtoOpts,
    route_keepers = RouteKeepers,
    route_stopping = RouteStopping
}) ->
    %% No new connections, then the open ones are told to wind down, in the
    %% order a drain takes, but not waited on: each would otherwise go on
    %% serving without the routes, limits and registry that go with this
    %% process. `drain/2` already closed the TCP sockets on its way out
    %% (`closed`), and an HTTP/3-only listener never had one (`none`).
    %% The acceptors finish first, unless a drain has waited for them already.
    ok = close_tcp(LSockets, UnixFile),
    ok = await_ends([Pid || not told(Drain), Pid := _Number <- Acceptors], ?ACCEPTORS_END_MS),
    ok = tell_conns_of_stop(Phase, Table),
    ok = unpublish(ProtoOpts),
    Loops = watch_http3_loops(QuicListener, ProtoOpts),
    ok = stop_quic(QuicListener),
    ok = await_http3_loops(Loops),
    ok = reclaim_dead_conns(ProtoOpts),
    ok = stop_slot_keeper(ProtoOpts),
    %% A link takes the keepers down when this process crashes, but not on a
    %% normal stop. Their tables go with this process.
    _ = [exit(Pid, shutdown) || _Key := #route_keeper{pid = Pid} <- RouteKeepers],
    _ = [exit(Pid, shutdown) || Pid := _Table <- RouteStopping],
    ok.

%% A drain that ran to its end (`stopped`) told its connections as it
%% began, and those still open then were killed.
-spec tell_conns_of_stop(accepting | draining | stopped, ets:table()) -> ok.
tell_conns_of_stop(stopped, _Table) ->
    ok;
tell_conns_of_stop(_Phase, Table) ->
    notify_conns(Table, erlang:monotonic_time(millisecond)).

%% The HTTP/3 request loops registered for drain, watched as the QUIC pool
%% stops. An established connection that answers the pool's close in time
%% tells its loop as it sends its close, and the loop then ends through its
%% exit path, which empties its cell or hands it to the slot keeper, unless
%% the pool's teardown reaches it first. Any other loop (its connection
%% still handshaking, or too far behind to answer), or one the teardown
%% reached first, goes down with its connection, through their link,
%% without its exit path (or partway through it), and its slots are
%% reclaimed once it is gone (`reclaim_dead_conns/1`). Only a listener with
%% a request ceiling has slots to give back.
-spec watch_http3_loops(pid() | undefined, roadrunner_conn:proto_opts()) -> [reference()].
watch_http3_loops(undefined, _ProtoOpts) ->
    [];
watch_http3_loops(_QuicPool, #proto_opts{slot_keeper = undefined}) ->
    [];
watch_http3_loops(_QuicPool, #proto_opts{drain_table = Table}) ->
    [
        monitor(process, Pid)
     || {Pid, _Cell} <- ets:tab2list(Table),
        is_http3_loop(proc_lib:get_label(Pid))
    ].

-spec is_http3_loop(term()) -> boolean().
is_http3_loop({roadrunner_conn_loop_http3, _ListenerName, _Conn}) -> true;
is_http3_loop(_Label) -> false.

%% Wait for each watched loop to go down, told of its connection's close or
%% torn down with it by the pool's stop.
-spec await_http3_loops([reference()]) -> ok.
await_http3_loops(Monitors) ->
    lists:foreach(
        fun(Mon) ->
            receive
                {'DOWN', Mon, process, _Pid, _Reason} -> ok
            end
        end,
        Monitors
    ).

%% One last reaper pass as the listener stops: no tick comes after it, and
%% connections that outlive the listener can still admit requests against
%% its counter. The slots of every registered conn that died
%% without its exit path (killed since the last tick, or an HTTP/3 loop
%% gone with its QUIC connection) are given back. One that ran its exit
%% path emptied its cell or handed it to the keeper, and each cell is
%% emptied with an exchange, so nothing is given back twice. With
%% `graceful_drain => false` no conn registers, and none is known here.
-spec reclaim_dead_conns(roadrunner_conn:proto_opts()) -> ok.
reclaim_dead_conns(#proto_opts{slot_keeper = undefined}) ->
    ok;
reclaim_dead_conns(#proto_opts{drain_table = Table} = ProtoOpts) ->
    _ = reap_dead(Table, ProtoOpts),
    ok.

-spec stop_quic(pid() | undefined) -> ok.
stop_quic(undefined) ->
    ok;
stop_quic(QuicPool) ->
    %% Unlink first so stopping the pool (which `exit/2`s the supervisor)
    %% doesn't deliver a teardown EXIT back to this gen_server.
    true = unlink(QuicPool),
    roadrunner_quic_listener_sup:stop(QuicPool).

%% Stop the slot keeper, which gives back the slots it still counts as it
%% goes (`roadrunner_overload_queue`): connections that outlive the
%% listener can still admit requests against its counter. The stop waits for
%% the keeper to finish what is in its mailbox, so it is never cut off
%% between taking a slot and handing it on. A keeper already gone is what
%% stopped us.
-spec stop_slot_keeper(roadrunner_conn:proto_opts()) -> ok.
stop_slot_keeper(#proto_opts{slot_keeper = undefined}) ->
    ok;
stop_slot_keeper(#proto_opts{slot_keeper = Pid}) ->
    try
        gen_server:stop(Pid, shutdown, infinity)
    catch
        exit:noproc -> ok
    end.

%% Take back what `init/1` put where the connections read it.
-spec unpublish(roadrunner_conn:proto_opts()) -> ok.
unpublish(#proto_opts{listener_name = ListenerName} = ProtoOpts) ->
    ok = roadrunner_crash_log:forget(ListenerName),
    erase_routes(ProtoOpts).

-spec erase_routes(roadrunner_conn:proto_opts()) -> ok.
erase_routes(#proto_opts{dispatch = {router, Name}}) ->
    _ = persistent_term:erase({roadrunner_routes, Name}),
    _ = persistent_term:erase({roadrunner_route_rate_limit, Name}),
    ok;
erase_routes(_) ->
    ok.
