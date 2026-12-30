-module(roadrunner_req).
-moduledoc """
Pure accessors over the `request()` map.

Decouples handler code from the underlying map shape — handlers should
prefer these functions over direct `maps:get/2` so the request
representation can evolve without breaking them.

The `request/0` type is canonical here. The shared HTTP primitives
re-exported alongside it (`headers/0`, `version/0`, `status/0`,
`redirect_status/0`) are aliases of the definitions in
`roadrunner_http`.
""".

-on_load(init_patterns/0).

-define(SEMI_CP_KEY, {?MODULE, semi_cp}).
-define(COMMA_CP_KEY, {?MODULE, comma_cp}).
-define(EQ_CP_KEY, {?MODULE, eq_cp}).
-define(QUOTE_CP_KEY, {?MODULE, quote_cp}).

-include("roadrunner_swar.hrl").
-include("roadrunner_body_reader.hrl").

-export_type([
    request/0,
    body_reader/0,
    read_result/0,
    deadline/0,
    cached_decisions/0,
    private/0,
    conn_info/0,
    sock_address/0,
    client_ip/0
]).

-doc """
The parsed request map handlers receive.

Required fields are present on every request the framework
delivers; optional fields are populated by the framework when
applicable (e.g. `body` in `body_buffering => auto` mode,
`bindings` for routed dispatch, `request_id` for telemetry). The
`private` field is the exception roadrunner never populates itself:
it is a scratchpad for frameworks and middlewares to stash their
own data (see `private/1`).

The same shape flows through both the h1 and h2 paths — h2's
`roadrunner_http2_request` synthesizes a request matching this
type from frames + pseudo-headers, so handlers don't have to
care which protocol delivered the bytes.
""".
-type request() :: #{
    method := binary(),
    target := binary(),
    %% The request target with any `?query` removed, sliced for free by the
    %% h1 parser during target validation, and set once by the h2/h3
    %% request builders, so `path/1` is an O(1) field read. Absent on
    %% manually-built request maps, where `path/1` falls back to splitting
    %% `target` on `?`.
    path => binary(),
    version := version(),
    headers := headers(),
    %% H1-parser internal optimization, an opaque term handlers must
    %% ignore. Hot-path conn helpers (`body_framing/1`,
    %% `keep_alive_decision/2`, `expects_continue/1`) read it to skip
    %% per-request header re-lowercasing. Absent on h2 and h3 requests
    %% and on manually-built request maps.
    cached_decisions => cached_decisions(),
    %% Set, and `true`, only on an HTTP/1.1 request that asks for a WebSocket. Internal,
    %% for the connection.
    asks_for_websocket => true,
    %% Body is set by `roadrunner_conn` before the handler is
    %% invoked. Auto mode delivers the full body as `iodata()` (an
    %% iolist of recv chunks for multi-chunk bodies, a single binary
    %% otherwise) so the conn can skip a flatten that many handlers
    %% do not need. Handlers that require a flat binary call
    %% `iolist_to_binary/1` themselves. The parser never populates
    %% this field; it leaves the buffered body in the `Rest` element
    %% of `roadrunner_http1:parse_request/1` instead.
    body => iodata(),
    %% Bindings captured from `:param` segments by
    %% `roadrunner_router`, set by `roadrunner_conn` before dispatch.
    %% Empty map for single-handler dispatch or routes with no params.
    bindings => roadrunner_router:bindings(),
    %% How `sockname/1`, `peercert/1` and `tls_info/1` read the
    %% connection, built once per connection: it asks the socket (or the
    %% QUIC connection) only when one of them is called.
    conn_info => conn_info(),
    %% Client TCP peer captured once per connection from
    %% `inet:peername/1`. `undefined` when the OS call fails (rare;
    %% usually socket teardown) or on a Unix domain socket.
    peer => roadrunner_event_handler:peer(),
    %% The client address behind trusted reverse proxies, resolved per
    %% request from the forwarding header on a listener with `real_ip`
    %% whose peer is a trusted proxy. Absent otherwise; read it through
    %% `client_ip/1`, which falls back to the peer.
    client_ip => inet:ip_address(),
    %% Set, and `true`, only on a listener with `log => #{query => true}`: the query may
    %% go into logs and events that name the request.
    log_query => true,
    %% Connection scheme — `http` for plain TCP, `https` for TLS.
    %% Set once per connection by `roadrunner_conn` from the
    %% transport tag.
    scheme => http | https,
    %% Per-route handler state attached at compile time via the
    %% 3-tuple route shape `{Path, Handler, State}` or the map
    %% shape's `state` key (and the listener's `{Module, State}`
    %% single-handler form). `undefined` when no state was attached.
    state => term(),
    %% Body-read state attached by `roadrunner_conn` in
    %% `body_buffering => manual` mode, internal to roadrunner (see
    %% `body_reader()`). Threaded through `roadrunner_req:read_body/1,2`.
    %% Never present in `auto` mode or in manually-constructed request
    %% maps.
    body_reader => body_reader(),
    %% When the request's header block was decoded, in
    %% `erlang:monotonic_time(millisecond)`, set on every HTTP/2 and
    %% HTTP/3 request: a gRPC call's deadline counts from it. Internal:
    %% read only by `roadrunner_grpc`.
    headers_at => integer(),
    %% Per-request correlation token attached by `roadrunner_conn`
    %% once the headers parse. 16 lowercase hex chars (8 bytes of
    %% CSPRNG output). Mirrored into `logger:set_process_metadata/1`
    %% so any `?LOG_*` call from middleware or the handler picks it
    %% up automatically.
    request_id => binary(),
    %% Registered name of the owning `roadrunner_listener`. Set
    %% once per conn from the listener's connection options. Surfaced in
    %% the events handed to the `roadrunner_event_handler` so a
    %% handler can filter by listener in multi-listener deployments.
    listener_name => atom(),
    %% Framework/middleware scratchpad — a bag of custom data threaded
    %% through the pipeline to the handler. roadrunner core never reads
    %% or writes it; it exists purely for downstream consumers, who
    %% namespace their keys (a namespaced atom like `arizona_session`, or
    %% a tuple like `{arizona, session}`) to coexist without collisions.
    %% Read with `private/1,2`, write with `put_private/3`,
    %% `merge_private/2`, `delete_private/2`, `update_private/4`. Absent
    %% until first written; the accessors default it to `#{}`. Distinct
    %% from `state` (the user's per-route config) — see `private/1`.
    private => private(),
    %% How a `{send, Headers, Fun}` response's fun reaches its
    %% connection, set only on the request that fun gets. Internal:
    %% read only by `roadrunner_send` (its private writer state).
    send => term(),
    %% The streaming multipart reader's state, set by
    %% `roadrunner_multipart:read_part/1,2`. Internal: read only by
    %% `roadrunner_multipart`.
    multipart => term()
}.

-doc "Header fields as `{Name, Value}` pairs (`t:roadrunner_http:headers/0`).".
-type headers() :: roadrunner_http:headers().

-doc """
The connection queries a request carries on its `conn_info` field, read
through `sockname/1`, `peercert/1` and `tls_info/1`. Built once per
connection by the framework; it reads the connection only when called.
""".
-type conn_info() :: fun((sockname | peercert | tls_info) -> {ok, term()} | {error, term()}).

-doc "The request's HTTP version (`t:roadrunner_http:version/0`).".
-type version() :: roadrunner_http:version().

-doc """
The framework/middleware scratchpad map carried on the request's
`private` field. An arbitrary map — consumers choose their own
(namespaced) keys and values. See `private/1`.
""".
-type private() :: map().

-doc """
Framework-internal h1-parser hot-path optimization carried on the
request map's `cached_decisions` field. An opaque term: handlers must
ignore both the field and this type. It is absent on h2 and h3
requests and on manually-built request maps. The h1 parser fills it
at request-read time so framework code can skip re-reading and
re-lowercasing headers on the dispatch hot path.
""".
-type cached_decisions() :: term().

-doc """
The body reader attached to the request under `body_reader` in
`body_buffering => manual` mode. Internal to roadrunner: an opaque term
whose shape may change in any release, so neither match on it nor build
it. Read the body through `read_body/1,2` and `read_body_chunked/1`, ask
whether there is one with `has_body/1`, and move its deadline with
`set_body_timeout/2`.
""".
-type body_reader() :: term().

-doc """
What a body read returns: `{ok, Bytes, Req}` when the body is done,
`{more, Bytes, Req}` when there is more to read, or `{error, Reason}`.
Continue with the returned `Req`.
""".
-type read_result() :: {ok, iodata(), request()} | {more, iodata(), request()} | {error, term()}.

-doc """
When a body read times out: an `erlang:monotonic_time(millisecond)`
time, or `infinity` for never.
""".
-type deadline() :: integer() | infinity.

-doc """
A socket address, as `sockname/1` returns it: `{IpAddress, Port}`, or
`{local, Path}` on a Unix domain socket, `Path` a binary.
""".
-type sock_address() :: {inet:ip_address(), inet:port_number()} | {local, binary()}.

-doc """
A request's client address, as `client_ip/1` returns it, or `undefined`
when there is none: no peer, or a Unix domain socket's client that
`real_ip` resolved no address for.
""".
-type client_ip() :: inet:ip_address() | undefined.

-export([
    method/1,
    method_is/2,
    path/1,
    raw_path/1,
    path_segments/1,
    qs/1,
    target_path/1,
    version/1,
    headers/1,
    header/2,
    header_normalized/2,
    has_header/2,
    parse_qs/1,
    parse_cookies/1,
    body/1,
    has_body/1,
    read_body/1,
    read_body/2,
    read_body_chunked/1,
    demand_body/1,
    body_message/2,
    await_body/1,
    withdraw_body/1,
    set_body_timeout/2,
    read_form/1,
    bindings/1,
    peer/1,
    sockname/1,
    peercert/1,
    tls_info/1,
    client_ip/1,
    forwarded_for/1,
    scheme/1,
    host/1,
    port/1,
    state/1,
    request_id/1,
    listener_name/1,
    private/1,
    private/2,
    put_private/3,
    merge_private/2,
    delete_private/2,
    update_private/4
]).

-doc "Return the request method (uppercase ASCII binary).".
-spec method(request()) -> binary().
method(#{method := M}) -> M.

-doc """
Return whether the request method matches the given binary.

Comparison is byte-exact and case-sensitive — the parser already
enforces uppercase methods on the wire, so callers should pass
uppercase too (`~"GET"`, `~"POST"`, etc.).
""".
-spec method_is(binary(), request()) -> boolean().
method_is(Method, #{method := M}) when is_binary(Method) ->
    Method =:= M.

-doc """
Return the request's path, without the query string, in one spelling: every
spelling the router takes for the same path gives the same here, apart from a
`/` at the end.

| Sent | `path/1` |
|---|---|
| `/admin`, `/%61dmin`, `/./admin`, `//admin` | `/admin` |
| `/caf%c3%a9` | `/caf%C3%A9` |
| `/a+b`, `/a%2Bb` | `/a+b` |
| `/a%2fb` | `/a%2Fb` |

A byte is escaped only where a path needs it, `.` and empty segments are gone,
and a `%` that begins no escape is `%25`. So a middleware for the whole
listener can guard a part of an application by **the start of the path**:

```erlang
guard(Req, Next, _State) ->
    case roadrunner_req:path(Req) of
        <<"/admin", _/binary>> -> require_login(Req, Next);
        _ -> Next(Req)
    end.
```

Two things make such a check right, both pointed out by Zabrane:

- **Write the start as `path/1` gives it.** Another spelling never matches, and
  the route stays open without a warning: `/a%2Bb` is `/a+b` here, `/%7Eroot` is
  `/~root`, `/user%40x` is `/user@x` and `/caf%c3%a9` is `/caf%C3%A9`. To see how
  a start is written, ask in the shell:

  ```erlang
  1> roadrunner_req:path(#{path => ~"/a%2Bb"}).
  <<"/a+b">>
  ```

- **Leave out a `/` at the end.** `<<"/admin/", _/binary>>` does not see `/admin`,
  which the route `/admin/*rest` takes too. Without it the check sees more than
  that route: `/administrator` starts with `/admin` as well. A check that asks
  for a login then asks there too, which is safe. One that lets requests pass
  without a login would let those pass too, which is not

For exactly one part of an application, no more and no less, match on
`path_segments/1`: `[~"admin" | _]` sees `/admin` and what is below it, and not
`/administrator`. Simpler still is to attach the middleware to the routes, which
cannot miss one (see `m:roadrunner_router`).

Never compare a whole path to protect it. For the router a `/` at the end makes
no difference, but it stays here: `/admin/` is not equal to `/admin`, and both
reach the route of `/admin`. A `..` stays too, as it does for the router.

For the bytes as the client sent them, which a signature, a proxy or an address
inside the path needs, use `raw_path/1`.
""".
-spec path(request()) -> binary().
path(Req) ->
    roadrunner_router:one_spelling(raw_path(Req)).

-doc """
Return the request's path as the client sent it, without the query string.

It is the path to check a signature with, to pass on to another server, or to
read an address from that is part of it: `/img/https://cdn.example/a.png` has
lost a `/` in `path/1`. It is not one to decide access by: `/%61dmin`,
`/./admin` and `//admin` reach the route of `/admin` too.

nginx has a similar pair with `$uri` and `$request_uri`, and ASGI with `path`
and `raw_path`.

## Refusing or redirecting other spellings

The two together tell whether a client used another spelling. This middleware
answers such a request with 404:

```erlang
refuse_spellings(Req, Next, _State) ->
    Path = roadrunner_req:path(Req),
    case roadrunner_req:raw_path(Req) of
        Path -> Next(Req);
        _ -> {roadrunner_resp:not_found(), Req}
    end.
```

Some clients send another spelling and mean no harm: a `//` from links put
together by hand, `%7E` for `~` from older libraries. This one sends them to
the one address of the page instead, and refuses a `..`, which a browser would
take for another page:

```erlang
one_spelling(Req, Next, _State) ->
    Path = roadrunner_req:path(Req),
    case lists:member(~"..", roadrunner_req:path_segments(Req)) of
        true ->
            {roadrunner_resp:not_found(), Req};
        false ->
            case roadrunner_req:raw_path(Req) of
                Path -> Next(Req);
                _ -> {roadrunner_resp:redirect(308, with_qs(Path, roadrunner_req:qs(Req))), Req}
            end
    end.

with_qs(Path, ~"") -> Path;
with_qs(Path, Qs) -> <<Path/binary, "?", Qs/binary>>.
```

The idea to refuse them is Zabrane's, who also reported why it is needed
([#761](https://github.com/arizona-framework/roadrunner/issues/761)).
""".
-spec raw_path(request()) -> binary().
raw_path(#{path := P}) ->
    %% Fast path: the h1 parser and the h2/h3 request builders set the
    %% `?`-free path once.
    P;
raw_path(#{target := T}) ->
    %% Fallback for manually-built maps that carry no `path`.
    target_path(T).

-doc """
Return the segments of the request's path as the router matches them:
percent-decoded, without empty and `.` ones.

`/admin/x`, `/%61dmin/x`, `/./admin/x` and `//admin//x/` all give
`[~"admin", ~"x"]`, and `/` gives `[]`. So a middleware for the whole
listener can decide by path and see every spelling that reaches a route:

```erlang
guard(Req, Next, _State) ->
    case roadrunner_req:path_segments(Req) of
        [~"admin" | _] -> require_login(Req, Next);
        _ -> Next(Req)
    end.
```

Attaching the middleware to the routes it protects is simpler still, and
cannot miss one (see `m:roadrunner_router`).

As for the router, a trailing `/` makes no difference, so `/admin` and
`/admin/` cannot be told apart, and case does: `/Admin` is another path. A
`%2F` is part of its segment (`/admin%2Fx` gives `[~"admin/x"]`), a `..` and
a malformed escape stay as they were sent, and none of these reaches a
route for `/admin`. They do reach a route with a wildcard or a `:param`
there, so a handler that builds a file name or a URL from such a segment
has to refuse a `..` and a `/` in it, as `roadrunner_static` does.
""".
-spec path_segments(request()) -> [binary()].
path_segments(Req) ->
    roadrunner_router:path_segments(raw_path(Req)).

-doc """
Return the raw query string portion of the request-target, without the
leading `?`. Empty binary when no `?` is present (or nothing follows it).

For decoded `{Key, Value}` pairs, pipe through `roadrunner_qs:parse/1`.
""".
-spec qs(request()) -> binary().
qs(#{target := T}) ->
    PathLen = path_len(T, 0),
    case T of
        <<_:PathLen/binary, $?, Q/binary>> -> Q;
        _ -> <<>>
    end.

%% The path of a request-target: the bytes before its first `?`. Exported
%% for the HTTP/2 and HTTP/3 request builders, which set `path` once the
%% way the HTTP/1.1 parser does, so `path/1` takes its fast clause.
-doc false.
-spec target_path(binary()) -> binary().
target_path(T) ->
    PathLen = path_len(T, 0),
    <<P:PathLen/binary, _/binary>> = T,
    P.

%% Bytes before the first `?`, 7 per step while a word holds none (SWAR,
%% see `roadrunner_swar.hrl`): 15-47 ns on typical targets against 45-73 ns
%% for `binary:split/2`.
-spec path_len(binary(), non_neg_integer()) -> non_neg_integer().
path_len(<<X:56, Rest/binary>> = Cur, Len) ->
    case ?SWAR_HIGH(?SWAR_ZERO(X bxor ?SWAR_BYTES($?))) of
        0 -> path_len(Rest, Len + 7);
        _ -> path_len_bytes(Cur, Len)
    end;
path_len(Cur, Len) ->
    path_len_bytes(Cur, Len).

-spec path_len_bytes(binary(), non_neg_integer()) -> non_neg_integer().
path_len_bytes(<<$?, _/binary>>, Len) -> Len;
path_len_bytes(<<_, Rest/binary>>, Len) -> path_len_bytes(Rest, Len + 1);
path_len_bytes(<<>>, Len) -> Len.

-doc "Return the HTTP version tuple ({1,0} or {1,1}).".
-spec version(request()) -> version().
version(#{version := V}) -> V.

-doc "Return the full ordered list of `{Name, Value}` header pairs.".
-spec headers(request()) -> headers().
headers(#{headers := H}) -> H.

-doc """
Look up a single header value by name. Returns `undefined` if absent.

The lookup is case-insensitive on `Name` — the parser already
lowercases header names on the wire, so any-case input is normalized
before searching.
""".
-spec header(binary(), request()) -> binary() | undefined.
header(Name, #{headers := H}) when is_binary(Name) ->
    Lower = roadrunner_bin:ascii_lowercase(Name),
    case lists:keyfind(Lower, 1, H) of
        {_, Value} -> Value;
        false -> undefined
    end.

%% Look up a header by a name that is already lowercase — the form
%% `roadrunner_http1:parse_headers/1` stores and the form every
%% framework-internal call site passes as a literal. Skips the
%% case-normalizing scan `header/2` runs per call, which is dead work
%% on a name that is its own lowercase. Handler code wants `header/2`,
%% which accepts any casing.
%%
%% The lookup is spelled out rather than shared with `header/2`: a
%% common helper adds a call to both, and `header/2` is hot enough for
%% handlers that the indirection measured as a ~2 % regression there.
-doc false.
-spec header_normalized(binary(), request()) -> binary() | undefined.
header_normalized(Name, #{headers := H}) when is_binary(Name) ->
    case lists:keyfind(Name, 1, H) of
        {_, Value} -> Value;
        false -> undefined
    end.

-doc """
Return whether `Name` is present in the request headers.

Lookup is case-insensitive on `Name` — same convention as `header/2`.
""".
-spec has_header(binary(), request()) -> boolean().
has_header(Name, #{headers := H}) when is_binary(Name) ->
    lists:keymember(roadrunner_bin:ascii_lowercase(Name), 1, H).

-doc """
Parse the query string portion of the request target into a list of
`{Key, Value}` pairs (or `{Key, true}` for bare flags) via
`roadrunner_qs:parse/1`.

Returns `[]` when the target has no query component.
""".
-spec parse_qs(request()) -> [{binary(), binary() | true}].
parse_qs(Req) ->
    roadrunner_qs:parse(qs(Req)).

-doc """
Parse the `Cookie` request header into a list of `{Name, Value}` pairs
via `roadrunner_cookie:parse/1`.

Returns `[]` when the request carries no `Cookie` header.
""".
-spec parse_cookies(request()) -> [{binary(), binary()}].
parse_cookies(Req) ->
    case header_normalized(~"cookie", Req) of
        undefined -> [];
        Value -> roadrunner_cookie:parse(Value)
    end.

-doc """
Return the buffered request body bytes as seen by the handler.

The connection process embeds whatever bytes followed the header block
under the `body` map key before invoking the handler. Auto-mode delivers
the full body as `iodata()` (an iolist of recv chunks for multi-chunk
bodies, a single binary otherwise) so handlers that only need
`iolist_size/1` or `gen_tcp:send/2` skip a flatten. Handlers requiring
a flat binary call `iolist_to_binary/1` themselves.

Returns `<<>>` when the request has no body field (e.g. when a request
map is constructed manually outside the connection pipeline).
""".
-spec body(request()) -> iodata().
body(#{body := B}) -> B;
body(_) -> <<>>.

-doc """
Return whether the request carries a non-empty body.

With the default `body_buffering => auto`, the body is already read, and
this is whether it has any bytes. With `body_buffering => manual` it is
known before reading: on HTTP/1.1 from the body's framing (a
`Content-Length` above `0`, or `Transfer-Encoding: chunked`), on HTTP/2
and HTTP/3 from whether the stream goes on after its headers. A stream
that turns out to carry no bytes reads `false` once it is read.

Returns `false` when the request has neither (a request map built by
hand). Handlers can use this as a short-circuit before doing any
body-aware work.
""".
-spec has_body(request()) -> boolean().
has_body(#{body_reader := #h1_body_reader{framing = none}}) -> false;
has_body(#{body_reader := #h1_body_reader{framing = {content_length, N}}}) -> N > 0;
has_body(#{body_reader := #h1_body_reader{framing = chunked}}) -> true;
has_body(#{body_reader := #stream_body_reader{done = true, bytes_read = 0}}) -> false;
has_body(#{body_reader := #stream_body_reader{}}) -> true;
has_body(#{body := B}) -> iolist_size(B) > 0;
has_body(_) -> false.

-doc """
Read the request body in one shot. Works in both `auto` and `manual`
body-buffering modes:

- **auto** (default): the conn already buffered the body before
  invoking the handler — this returns the buffered bytes unchanged.
  `Req` is returned as-is.
- **manual**: the conn parked the body on the socket (on HTTP/2 and
  HTTP/3, the stream holds what has arrived, its flow-control credit
  given back as the handler reads, and also as it waits on what it
  cannot read: padding on HTTP/2; on HTTP/3, a frame still arriving or
  frames with no body). This drains it and returns the bytes. The returned `Req2` carries the updated
  body-read state — to enable keep-alive on the same connection in
  manual mode, hand `Req2` back as the second element of the handler's
  `{Response, Req2}` return so the conn can drain whatever the handler
  skipped. A client that sent `Expect: 100-continue` is asked for its
  body here, on the first read: a middleware or handler that answers
  without reading (a `401` for a bad API key, say) never has it upload
  the body, and the connection closes after that response.
""".
-spec read_body(request()) ->
    {ok, iodata(), request()} | {error, term()}.
read_body(Req) ->
    read_body(Req, #{}).

-doc """
Read the request body, optionally bounded by `length`.

`Opts` may contain `length => non_neg_integer()`. If absent, behaves
like `read_body/1` (drain to end). When set, returns up to `Length`
bytes per call:

- `{ok, Bytes, Req2}` — body is fully drained (no more bytes left).
- `{more, Bytes, Req2}` — more bytes remain; call again with `Req2`.

Works for both content-length and chunked framing — chunked bodies
are streamed transparently across chunk boundaries up to `Length`
bytes per call.

In `auto` mode the body is already buffered, so `length` has no
effect — the buffered bytes are returned in one shot.

A read that fails ends the body: every later read of it, in the process
that read it, returns the same error.

In `manual` mode over HTTP/1.1 a body is read once: hand the request each
read returns to whatever reads next, and back from the handler. Reading from
an older one returns `{error, body_already_read}`.
""".
-spec read_body(request(), #{length => non_neg_integer()}) ->
    read_result().
read_body(#{body_reader := BS} = Req, Opts) ->
    Mode =
        case Opts of
            #{length := L} -> {length, L};
            _ -> all
        end,
    with_reader(roadrunner_conn:consume_body_reader(BS, Mode), Req);
read_body(Req, _Opts) ->
    %% Auto mode (or a manually-constructed req): the body is already
    %% sitting in the `body` field — return it.
    {ok, body(Req), Req}.

-doc """
Read the next decoded HTTP chunk from a chunked-encoded request body.

Mirrors cowboy's chunk-at-a-time read pattern: each call returns one
chunk's payload, or, for a chunk over 64 KB, the part of it that has
arrived, so a read never waits to hold a large chunk whole.
`{more, Bytes, Req2}` means more chunks remain;
`{ok, <<>>, Req2}` signals end-of-body (the size-0 last chunk has
been seen).

For non-chunked framing (auto mode, content-length, or no body),
`read_body_chunked/1` falls through to `read_body/1`'s behavior — the
buffered body comes back in one shot. The "chunk boundary" concept
only applies to wire-level chunked transfer encoding.

Threading is the same as `read_body/1,2`: hand `Req2` back to the
conn via the `{Response, Req2}` handler return shape so any unread
chunks get drained for keep-alive.
""".
-spec read_body_chunked(request()) ->
    read_result().
read_body_chunked(#{body_reader := BS} = Req) ->
    with_reader(roadrunner_conn:consume_body_reader(BS, next_chunk), Req);
read_body_chunked(Req) ->
    {ok, body(Req), Req}.

%% `read_body_chunked/1` in two steps, for a process that waits on
%% messages of its own as the body arrives (`roadrunner_grpc:recv_async/1`):
%% `demand_body/1` asks for the next DATA without waiting, `demanded`, or
%% says the next `read_body_chunked/1` returns at once, `ready`; the answer
%% to a demand lands in the mailbox, and `body_message/2` takes it in
%% (`ignore` for any other message). `await_body/1` waits for it instead,
%% and `withdraw_body/1` takes the demand back, which ends the body with
%% `request_timeout`. A request without a reader (`auto` mode) is `ready`.
-doc false.
-spec demand_body(request()) -> demanded | ready.
demand_body(#{body_reader := BS}) ->
    roadrunner_conn:demand_body(BS);
demand_body(_Req) ->
    ready.

-doc false.
-spec body_message(term(), request()) ->
    read_result() | ignore.
body_message(Message, #{body_reader := BS} = Req) ->
    case roadrunner_conn:body_message(Message, BS) of
        ignore -> ignore;
        Result -> with_reader(Result, Req)
    end.

-doc false.
-spec await_body(request()) ->
    read_result().
await_body(#{body_reader := BS} = Req) ->
    with_reader(roadrunner_conn:await_body(BS), Req).

-doc false.
-spec withdraw_body(request()) -> {error, request_timeout}.
withdraw_body(#{body_reader := BS}) ->
    roadrunner_conn:withdraw_body(BS).

%% A read's result, its reader put back in the request.
-spec with_reader(
    roadrunner_conn:read_result(),
    request()
) ->
    read_result().
with_reader({ok, Bytes, BS}, Req) ->
    {ok, Bytes, Req#{body_reader := BS, body => Bytes}};
with_reader({more, Bytes, BS}, Req) ->
    {more, Bytes, Req#{body_reader := BS}};
with_reader({error, _} = E, _Req) ->
    E.

-doc """
Set how long the rest of the body may take to read, from now: the
reads that follow fail with `{error, request_timeout}` once it has
passed, or never with `infinity`. A timeout is at most `16#FFFFFFFF` ms
(about 49 days), the longest a `receive` waits. It replaces the deadline the request
got from the listener (`request_timeout`, see `roadrunner_listener`) for
this request, which a request whose body streams for long, such as a
gRPC client stream, can outlive.

Set it before the read it is for: a read that fails, a timeout
included, ends the body, and every later read of it fails the same way.

With `infinity`, a client that stops sending keeps the request, and its
slot, until the client or its connection goes away, so set it only where
a long, quiet body is expected. The connection's own limits still apply:
on HTTP/1.1 the listener's `min_bytes_per_second`, which gives a client
10 s for the first byte of its body and then holds it to an average over
the time spent waiting for more, so one that stops sending is closed once
its average falls below it (a long, quiet body there needs
`min_bytes_per_second => 0`); on HTTP/2, a PING after each
`keep_alive_timeout` of silence, the connection closing if the next one
passes with no answer, so a client that answers the PING keeps the
request for as long as it stays connected; and on HTTP/3 the QUIC idle timeout,
which a client keeps from passing by sending PINGs. Once the response is out,
what is left of an unread body is drained by the request's own deadline
at the latest. On HTTP/1.1 a client that sends only as fast as the
handler reads, its data already waiting at each read, is never measured
as slow, as the rate counts only the time spent waiting: the handler's
own pace bounds it.

Only `body_buffering => manual` mode reads the body after dispatch. In
`auto` mode the body is already read, and the request comes back as it
is.

```erlang
handle(Req0) ->
    Req = roadrunner_req:set_body_timeout(infinity, Req0),
    stream_in(Req).
```
""".
-spec set_body_timeout(roadrunner_listener:timeout_ms() | infinity, request()) -> request().
set_body_timeout(Timeout, #{body_reader := #h1_body_reader{} = BS} = Req) ->
    Req#{body_reader := BS#h1_body_reader{deadline = deadline(Timeout)}};
set_body_timeout(Timeout, #{body_reader := #stream_body_reader{} = BS} = Req) ->
    Req#{body_reader := BS#stream_body_reader{deadline = deadline(Timeout)}};
set_body_timeout(Timeout, Req) when
    Timeout =:= infinity; is_integer(Timeout), Timeout >= 0, Timeout =< 16#FFFFFFFF
->
    Req.

-spec deadline(roadrunner_listener:timeout_ms() | infinity) -> deadline().
deadline(infinity) ->
    infinity;
deadline(Ms) when is_integer(Ms), Ms >= 0, Ms =< 16#FFFFFFFF ->
    erlang:monotonic_time(millisecond) + Ms.

-doc """
Read and parse a form-encoded request body. Inspects the request's
`Content-Type` and dispatches:

- `application/x-www-form-urlencoded[; …]` →
  `{ok, urlencoded, [{Name, Value | true}], Req2}`. Values are
  percent-decoded (and `+` → space) per `roadrunner_qs:parse/2`. Bare
  flags come back as `{Name, true}`. `{error, too_many_pairs}` past that
  parser's default limit of 1000 pairs.
- `multipart/form-data; boundary=…` →
  `{ok, multipart, [Part], Req2}` where each `Part` is the map
  returned by `roadrunner_multipart:parse/2` (`#{headers, body}`).
  `{error, no_boundary}` if the boundary parameter is missing, and
  `{error, too_many_parts}` or `{error, too_many_headers}` past that
  parser's default limits.

Other content types return `{error, unsupported_content_type}`;
absent `Content-Type` returns `{error, no_content_type}`. Reads the
body via `read_body/1` (so works in both `auto` and `manual`
buffering modes), and threads `Req2` back so trailing body bytes
get drained on keep-alive.
""".
-spec read_form(request()) ->
    {ok, urlencoded, [{binary(), binary() | true}], request()}
    | {ok, multipart, [roadrunner_multipart:part()], request()}
    | {error, no_content_type | unsupported_content_type | no_boundary | term()}.
read_form(Req) ->
    case header_normalized(~"content-type", Req) of
        undefined ->
            {error, no_content_type};
        ContentType ->
            dispatch_form(content_type_kind(ContentType), ContentType, Req)
    end.

%% Split the parameters off before lowercasing, never after. Only the
%% type token is case-insensitive (RFC 9110 §8.3.1); the parameters
%% carry the multipart boundary, which is case-sensitive and is read
%% from the untouched `ContentType` by `roadrunner_multipart:boundary/1`.
%% Lowercasing the whole value first would corrupt that boundary, and
%% would walk and copy it on the way: `----WebKitFormBoundary...` is
%% the one long mixed-case run a normal request carries.
-spec content_type_kind(binary()) -> urlencoded | multipart | unsupported.
content_type_kind(ContentType) ->
    [Type | _] = binary:split(ContentType, persistent_term:get(?SEMI_CP_KEY)),
    case roadrunner_bin:ascii_lowercase(roadrunner_bin:trim_ows(Type)) of
        ~"application/x-www-form-urlencoded" -> urlencoded;
        ~"multipart/form-data" -> multipart;
        _ -> unsupported
    end.

-spec dispatch_form(urlencoded | multipart | unsupported, binary(), request()) ->
    {ok, urlencoded, [{binary(), binary() | true}], request()}
    | {ok, multipart, [roadrunner_multipart:part()], request()}
    | {error, term()}.
dispatch_form(urlencoded, _ContentType, Req) ->
    maybe
        {ok, Body, Req2} ?= read_body(Req),
        %% Parser requires a flat binary; flatten only here, not at
        %% every body read.
        {ok, Pairs} ?= roadrunner_qs:parse(iolist_to_binary(Body), #{}),
        {ok, urlencoded, Pairs, Req2}
    end;
dispatch_form(multipart, ContentType, Req) ->
    maybe
        {ok, Boundary} ?= roadrunner_multipart:boundary(ContentType),
        {ok, Body, Req2} ?= read_body(Req),
        {ok, Parts} ?= roadrunner_multipart:parse(iolist_to_binary(Body), Boundary),
        {ok, multipart, Parts, Req2}
    end;
dispatch_form(unsupported, _ContentType, _Req) ->
    {error, unsupported_content_type}.

-doc """
Return the router-captured bindings for this request as a
`#{Name => Value}` map of binaries.

`roadrunner_conn` populates this from `roadrunner_router:match/3` before
invoking the handler. Empty map when the listener is in single-handler
mode (no router) or the matched route has no `:param` segments.
""".
-spec bindings(request()) -> roadrunner_router:bindings().
bindings(#{bindings := B}) -> B;
bindings(_) -> #{}.

-doc """
Return the TCP peer (`{IpAddress, Port}`) for the connection that
delivered this request.

`roadrunner_conn` populates this from `inet:peername/1` once per
connection. Returns `undefined` when the request map has no peer
field (e.g. constructed manually outside the connection pipeline), when
the OS call failed at accept time, or on a listener bound to a Unix
domain socket (`ip => {local, Path}`), whose peers have no address.

On a listener with `proxy_protocol => true` this is the client address
the upstream balancer reported in its PROXY-protocol header, not the
balancer's socket address. **Trust it only behind a balancer that always
prepends the header** — the inverse of the `forwarded_for/1` warning: the
opt is opt-in precisely because trusting a PROXY header from a peer that
can reach the listener directly would let that peer spoof its own address.
""".
-spec peer(request()) ->
    roadrunner_event_handler:peer().
peer(#{peer := P}) -> P;
peer(_) -> undefined.

-doc """
Return the server's local address the request came in on: the listening
address and port the client connected to. Unlike `peer/1`, which the
connection reads once, this reads the socket when called, so it can
fail: it returns `{ok, _}` or `{error, Reason}`. Read from the socket when called,
not per request. On a listener bound to a Unix domain socket it is
`{ok, {local, Path}}`, `Path` a binary. Returns `{error, unavailable}`
for a request map built outside the connection pipeline.
""".
-spec sockname(request()) -> {ok, sock_address()} | {error, term()}.
sockname(#{conn_info := ConnInfo}) -> ConnInfo(sockname);
sockname(_) -> {error, unavailable}.

-doc """
Return the client's TLS certificate (DER), as the TLS handshake received
it. `{error, no_peercert}` when the client sent none (the listener's
`tls` options decide whether one is asked for: `{verify, verify_peer}`),
`{error, not_tls}` on a plain connection. HTTP/3 does not ask clients for
a certificate, so it answers `{error, no_peercert}`. Returns
`{error, unavailable}` for a request map built outside the connection
pipeline.
""".
-spec peercert(request()) -> {ok, public_key:der_encoded()} | {error, term()}.
peercert(#{conn_info := ConnInfo}) -> ConnInfo(peercert);
peercert(_) -> {error, unavailable}.

-doc """
Return what the TLS handshake settled, as a list in the shape of
`ssl:connection_information/2`. It holds these items, each where `ssl` knows
it:

- `protocol`: the TLS version, always there
- `selected_cipher_suite`, always there
- `selected_group` or `ecc`: the group or the curve of the key exchange
- `sni_hostname`: the server name the client asked for
- `session_id`, and `session_resumption`: whether an earlier session goes on
- `srp_username`: who the client is, with an SRP cipher suite

The client's certificate comes from `peercert/1`, the HTTP version from
`version/1`.

HTTP/3 returns `protocol` and `selected_cipher_suite`. `{error, not_tls}` on
a plain connection, `{error, unavailable}` for a request map built outside
the connection pipeline.
""".
-spec tls_info(request()) -> {ok, ssl:connection_info()} | {error, term()}.
tls_info(#{conn_info := ConnInfo}) -> ConnInfo(tls_info);
tls_info(_) -> {error, unavailable}.

-doc """
Return the client's IP address.

On a listener with the `real_ip` option, when the request came through a
trusted reverse proxy, this is the address resolved from the forwarding
header: the chain is read right to left, skipping trusted proxies, and the
first untrusted hop is the client (see `t:roadrunner_listener:opts/0`). In
every other case it is the peer's address (`peer/1`), which on a
`proxy_protocol` listener is already the client the balancer reported.
Returns `undefined` when the request has no peer. On a listener bound to
a Unix domain socket the peer has no address, so this is the address
`real_ip` resolves (the socket's client counts as the nearest hop: see
`ip` in `t:roadrunner_listener:opts/0`), or `undefined` without one.

This is the address to use for per-client decisions: rate limiting, access
logs, geolocation. Unlike `forwarded_for/1`, it reads only the hops the
listener's trusted proxies added. With `trusted_hops`, that holds only
while the listener is reachable through the proxies alone.
""".
-spec client_ip(request()) -> client_ip().
client_ip(#{client_ip := IP}) -> IP;
client_ip(#{peer := {IP, _Port}}) -> IP;
client_ip(_) -> undefined.

-doc """
Return the leftmost client identifier from the `Forwarded` header
(RFC 7239) or, if absent, from `X-Forwarded-For`. Returns `undefined`
when neither header is set or the `Forwarded` header has no `for=`
parameter.

The returned binary is whatever the proxy chose to put there — for
RFC 7239 that's typically an IP literal (`192.0.2.60`) or a quoted
IPv6+port (`[2001:db8::1]:4711`); for `X-Forwarded-For` it's
conventionally just the IP. The caller decides how to parse it.

**No trust list is enforced.** Anyone who can speak to the listener
directly can spoof these headers — only call this when the deploy
sits behind a trusted reverse proxy that strips/overwrites them. For a
client address that is safe to act on, set the listener's `real_ip`
option and use `client_ip/1`.
""".
-spec forwarded_for(request()) -> binary() | undefined.
forwarded_for(Req) ->
    case header_normalized(~"forwarded", Req) of
        undefined ->
            x_forwarded_for(Req);
        Value ->
            %% First forwarded-element wins; multiple proxies append
            %% comma-separated entries with the original client leftmost.
            [First | _] = binary:split(Value, persistent_term:get(?COMMA_CP_KEY)),
            empty_to_undefined(
                find_for_param(
                    binary:split(
                        roadrunner_bin:trim_ows(First), persistent_term:get(?SEMI_CP_KEY), [global]
                    ),
                    persistent_term:get(?EQ_CP_KEY)
                )
            )
    end.

%% Normalize empty values to `undefined` so callers can pattern-match
%% one shape regardless of which header path produced the result.
-spec empty_to_undefined(binary() | undefined) -> binary() | undefined.
empty_to_undefined(<<>>) -> undefined;
empty_to_undefined(Other) -> Other.

-spec x_forwarded_for(request()) -> binary() | undefined.
x_forwarded_for(Req) ->
    case header_normalized(~"x-forwarded-for", Req) of
        undefined ->
            undefined;
        Value ->
            [First | _] = binary:split(Value, persistent_term:get(?COMMA_CP_KEY)),
            case roadrunner_bin:trim_ows(First) of
                <<>> -> undefined;
                Trimmed -> Trimmed
            end
    end.

-spec find_for_param([binary()], binary:cp()) -> binary() | undefined.
find_for_param([], _EqCp) ->
    undefined;
find_for_param([Pair | Rest], EqCp) ->
    case binary:split(Pair, EqCp) of
        [Key, Val] ->
            case roadrunner_bin:ascii_lowercase(roadrunner_bin:trim_ows(Key)) of
                ~"for" -> unquote_param(roadrunner_bin:trim_ows(Val));
                _ -> find_for_param(Rest, EqCp)
            end;
        _ ->
            find_for_param(Rest, EqCp)
    end.

-spec unquote_param(binary()) -> binary().
unquote_param(<<$", Rest/binary>>) ->
    case binary:match(Rest, persistent_term:get(?QUOTE_CP_KEY)) of
        {End, _} -> binary:part(Rest, 0, End);
        nomatch -> Rest
    end;
unquote_param(Bin) ->
    Bin.

-doc """
Return the connection scheme — `http` for plain TCP, `https` for TLS.

`roadrunner_conn` sets this once per connection from the transport tag.
Defaults to `http` for request maps constructed manually outside the
connection pipeline.
""".
-spec scheme(request()) -> http | https.
scheme(#{scheme := S}) -> S;
scheme(_) -> http.

-doc """
Return the host the request was sent to, without its port.

It comes from the `Host` header, or on HTTP/2 and HTTP/3 from the
`:authority` pseudo-header, which reaches the request as `host`. For an
absolute-form target (`GET http://example.com/ HTTP/1.1`) it is the
target's host, as RFC 9112 §3.2.2 asks. The host is lowercased, since a
host name matches in any case, and an IPv6 address keeps its brackets
(`[::1]`), so the result can go straight into a URL.

Returns `undefined` when the request names no host, which only an
HTTP/1.0 request may do. A request whose host is malformed is answered
`400` before any handler runs, so the value is always well formed.

```erlang
%% Host: Example.COM:8080
~"example.com" = roadrunner_req:host(Req).
```
""".
-spec host(request()) -> binary() | undefined.
host(Req) ->
    case header_normalized(~"host", Req) of
        undefined ->
            undefined;
        Authority ->
            {Host, _Port} = split_authority(Authority),
            roadrunner_bin:ascii_lowercase(Host)
    end.

-doc """
Return the port the request was sent to.

It is the port in the `Host` header (or `:authority`, see `host/1`), or
the scheme's default when the request names none: `80` for `http` and
`443` for `https`. A port above `65535` is no port, so it gets the
default too.

This is the port the client asked for. Behind a proxy it can differ from
the one the listener accepted the connection on, which `sockname/1`
returns.

```erlang
%% Host: example.com:8080
8080 = roadrunner_req:port(Req).
```
""".
-spec port(request()) -> inet:port_number().
port(Req) ->
    case header_normalized(~"host", Req) of
        undefined ->
            default_port(scheme(Req));
        Authority ->
            {_Host, Digits} = split_authority(Authority),
            explicit_port(Digits, Req)
    end.

%% A `uri-host [":" port]` split into its host and its port digits (empty
%% when there is no port). The port is the digits at the end after a `:`:
%% a reg-name holds no `:` and an IP literal ends at its `]`, so the walk
%% back from the end stops within the port, whatever the host's length.
-spec split_authority(binary()) -> {binary(), binary()}.
split_authority(<<$[, _/binary>> = Authority) -> split_ip_literal(Authority, 1);
split_authority(Authority) -> split_port(Authority, byte_size(Authority) - 1).

-spec split_ip_literal(binary(), non_neg_integer()) -> {binary(), binary()}.
split_ip_literal(Authority, Len) ->
    case Authority of
        <<_:Len/binary, $], $:, _/binary>> ->
            HostLen = Len + 1,
            <<Host:HostLen/binary, $:, Port/binary>> = Authority,
            {Host, Port};
        <<_:Len/binary, $], _/binary>> ->
            {Authority, <<>>};
        <<_:Len/binary, _, _/binary>> ->
            split_ip_literal(Authority, Len + 1)
    end.

-spec split_port(binary(), integer()) -> {binary(), binary()}.
split_port(Authority, Len) ->
    case Authority of
        <<_:Len/binary, $:, _/binary>> ->
            <<Host:Len/binary, _, Port/binary>> = Authority,
            {Host, Port};
        <<_:Len/binary, D, _/binary>> when D >= $0, D =< $9 ->
            split_port(Authority, Len - 1);
        _ ->
            {Authority, <<>>}
    end.

-spec explicit_port(binary(), request()) -> inet:port_number().
explicit_port(<<>>, Req) ->
    default_port(scheme(Req));
explicit_port(Digits, Req) ->
    case binary_to_integer(Digits) of
        Port when Port =< 65535 -> Port;
        _ -> default_port(scheme(Req))
    end.

-spec default_port(http | https) -> inet:port_number().
default_port(http) -> 80;
default_port(https) -> 443.

-doc """
Return the opaque per-route handler state attached at compile time.

Sources, listed by route shape:
- 3-tuple `{Path, Handler, State}` or map `#{path, handler, state}`
  list entry.
- Listener single-handler `{Module, State}` tuple or
  `#{handler, state, ...}` map.

Returns `undefined` for shapes that don't carry state (2-tuple route,
bare-atom single-handler, map without a `state` key).
""".
-spec state(request()) -> term().
state(#{state := S}) -> S;
state(_) -> undefined.

-doc """
Return the request's `private` map: the framework/middleware scratchpad.

roadrunner core never reads or writes this map; it is purely for
frameworks and middlewares built on roadrunner to thread their own data
through the pipeline to the handler. Keys should be namespaced (a
namespaced atom like `arizona_session`, or a tuple like `{arizona,
session}`) so independent consumers coexist without collisions.

This is **not** the request's `state` field: `state/1` returns the user's
opaque per-route handler config, set once in the route spec; `private` is
a mutable bag accumulated as the request flows. Returns `#{}` when nothing
has been stored.
""".
-spec private(request()) -> private().
private(#{private := P}) -> P;
private(_) -> #{}.

-doc """
Return the value stored under `Key` in the request's `private` map, or
`undefined` when absent. See `private/1` for the contract.
""".
-spec private(term(), request()) -> term() | undefined.
private(Key, Req) ->
    maps:get(Key, private(Req), undefined).

-doc """
Store `Value` under `Key` in the request's `private` map, returning the
updated request. Creates the map on first write. See `private/1` for the
contract and key-namespacing convention.
""".
-spec put_private(term(), term(), request()) -> request().
put_private(Key, Value, Req) ->
    Req#{private => (private(Req))#{Key => Value}}.

-doc """
Merge `Map` into the request's `private` map, returning the updated
request. On a key conflict the value from `Map` wins. See `private/1`.
""".
-spec merge_private(private(), request()) -> request().
merge_private(Map, Req) ->
    Req#{private => maps:merge(private(Req), Map)}.

-doc """
Remove `Key` from the request's `private` map, returning the updated
request. A no-op when `Key` is absent. See `private/1`.
""".
-spec delete_private(term(), request()) -> request().
delete_private(Key, Req) ->
    Req#{private => maps:remove(Key, private(Req))}.

-doc """
Update the value under `Key` in the request's `private` map by applying
`Fun` to it, returning the updated request. When `Key` is absent, it is
seeded with `Init` (and `Fun` is not called) — the `maps:update_with/4`
contract. See `private/1`.
""".
-spec update_private(term(), fun((term()) -> term()), term(), request()) -> request().
update_private(Key, Fun, Init, Req) ->
    Req#{private => maps:update_with(Key, Fun, Init, private(Req))}.

-doc """
Return the per-request correlation token attached by `roadrunner_conn`.

16 lowercase hex chars (8 bytes of CSPRNG output), unique per request
even on the same keep-alive connection. Mirrored into the conn
process's `logger` metadata, so any `?LOG_*` call in middleware or
the handler is automatically annotated with the same id.

`undefined` for manually-constructed request maps used in tests.
""".
-spec request_id(request()) -> binary() | undefined.
request_id(#{request_id := Id}) -> Id;
request_id(_) -> undefined.

-doc """
Return the atom name of the listener that accepted this request.

Set by roadrunner when the connection starts and stable
for the lifetime of the connection. Useful for adapter code that
needs to address the listener (e.g. `pg`-based broadcasts keyed by
listener name).

`undefined` for manually-constructed request maps used in tests.
""".
-spec listener_name(request()) -> atom() | undefined.
listener_name(#{listener_name := Name}) -> Name;
listener_name(_) -> undefined.

%% `-on_load` callback. Compiles the binary patterns once into
%% `persistent_term` so the hot path reads a constant, not a recompile.
-spec init_patterns() -> ok.
init_patterns() ->
    persistent_term:put(?SEMI_CP_KEY, binary:compile_pattern(~";")),
    persistent_term:put(?COMMA_CP_KEY, binary:compile_pattern(~",")),
    persistent_term:put(?EQ_CP_KEY, binary:compile_pattern(~"=")),
    persistent_term:put(?QUOTE_CP_KEY, binary:compile_pattern(~"\"")),
    ok.
