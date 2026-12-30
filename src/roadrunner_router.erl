-module(roadrunner_router).
-on_load(init_patterns/0).

-define(SLASH_CP_KEY, {?MODULE, slash_cp}).
-define(SPELLED_CP_KEY, {?MODULE, spelled_cp}).
%% What a path segment holds unescaped (RFC 3986 §3.3).
-define(IS_PCHAR(C),
    ((C >= $a andalso C =< $z) orelse (C >= $@ andalso C =< $Z) orelse
        (C >= $0 andalso C =< $;) orelse (C >= $& andalso C =< $.) orelse
        C =:= $_ orelse C =:= $~ orelse C =:= $! orelse C =:= $$ orelse C =:= $=)
).
-moduledoc """
Path → handler dispatch with parameterized segments.

A route is either a tuple shorthand or a map. Both forms share the
same `Path` and `Handler`:

- `{Path, Handler}` — only routes the path; no state, no per-route
  middlewares.
- `{Path, Handler, State}` — adds opaque per-handler state surfaced
  via `roadrunner_req:state/1`.
- `#{path => Path, handler => Handler, state => State, middlewares
  => [Mw, ...], methods => [~"GET", ...]}` — full map form. Use this
  when you want to attach per-route middlewares, an HTTP-method
  allowlist, or any future per-route framework knob. Only `path` and
  `handler` are required; an absent `methods` answers every method.

The tuple shorthand intentionally cannot carry middlewares — that
keeps the simple case syntactically light and pushes "more than just
state" to the more verbose map form.

A route may restrict the HTTP methods it answers via the map form's
`methods` key (a list of **uppercase** method binaries, e.g.
`[~"GET", ~"POST"]`). A request whose path matches a route but whose
method is not in that route's list does not match — `match/3` keeps
scanning, and if no route on that path accepts the method it returns
`{method_not_allowed, Allowed}` carrying the union of the methods
declared by the path-matching routes (for a `405` `Allow` header). A
route with no `methods` answers every method.

A listener answers such a request with `405` when it knows the method: a
standard one (`GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS`,
`TRACE`, `CONNECT`), or one that any of its routes answers. Any other method
gets `501`, as no resource of the server supports it (RFC 9110 §9.1, §15.6.2).
A path that no route matches is a `404` with every method.

`Path` is a binary like `/users/:id/posts/:post_id`. Segments
starting with `:` capture a single segment into bindings keyed by
the **binary** name that follows the colon — we deliberately avoid
`binary_to_atom/1` on the parsed name to keep the "everything is
binary on the wire" rule we already use for header names.

Segments starting with `*` (e.g. `/static/*path`) are wildcard
captures: they consume all remaining path segments and bind them as
a list under the given name. A wildcard must be the last segment in
a pattern; a segment after it could never match, so `compile/2`
raises `{invalid_route_path, Path, wildcard_not_last}` rather than
registering a route that can never answer.

Literal segments match on their percent-decoded bytes, the route's
and the request's: `/my%20docs` and `/%6Dy%20docs` are the same path
(RFC 3986 §6.2.2), and `/my docs` in a route names it too. The
comparison is case-sensitive. Empty and `.` segments are skipped, so
`//admin` and `/./admin` match `/admin`. A `%2F` is not a separator: it
is part of its segment.

To decide access, attach the middleware to the routes it protects. One for
the whole listener can match on `roadrunner_req:path_segments/1`, which gives
the segments compared here, or on the start of `roadrunner_req:path/1`, which
gives every spelling of a path as one. `roadrunner_req:raw_path/1` is the path
as the client spelled it, so it protects nothing.

Routes are tried in declaration order, earlier entries win, and
nothing is reordered by specificity. To keep that rule from failing
silently, `compile/2` rejects a route the entries above it already
answer in full: write `/static/*path` above `/static/assets/*path`
and the second one can never be reached, so compiling raises
`{unreachable_route, Position, Path, ShadowedBy}` naming both.
Ordering stays the caller's to choose; getting it wrong stops the
listener from booting instead of turning into a 404 in production.

A route's map form can also bound how many of its requests run at once
(`max_concurrent_requests`), for a route whose handler takes much more
memory than the rest, without holding back the other routes. A listener
counts each such route and turns away, or queues, a request over it
before its body is read (see `t:route/0`).

The opaque `compiled()` shape is a tree keyed on literal segments, so
matching only walks the branches a request's segments can follow instead
of trying every route in turn.
""".

-export([compile/2, compile/3, validate/1, match/3, resolve/3, init_handler_state/3]).
-export([compile/4, ceilings/1, ceiling_key/1, compiled_ceilings/1]).
-export([path_segments/1, one_spelling/1, implements/2, handler_limits/2]).

%% An internal type that `-doc false` exported functions take: hidden from
%% the docs like those functions.
%% The compiler warns of a hidden type even when only hidden functions use it, on
%% OTP 27 to 29, though its own comment in `beam_doc` says otherwise.
-compile({nowarn_hidden_doc, [{ceiling_key, 0}]}).

-export_type([
    route/0,
    routes/0,
    compiled/0,
    bindings/0,
    methods/0,
    rate_limit/0,
    validation_error/0,
    limits/0,
    body_limit/0,
    overload_mode/0
]).

%% The largest `max_concurrent_requests`, `max_queued` and `retry_after` a
%% route takes, as for the listener's options (`t:roadrunner_listener:positive_limit/0`).
-define(MAX_LIMIT, 16#7FFFFFFF).
%% The longest queue `timeout`, as for the listener's timeouts
%% (`t:roadrunner_listener:positive_timeout_ms/0`).
-define(MAX_TIMEOUT_MS, 16#FFFFFFFF).

-doc """
A single route entry. Three shapes are accepted:

- `{Path, Handler}` — shorthand: no state, no middlewares.
- `{Path, Handler, State}` — shorthand with state only.
- `#{path := Path, handler := Handler, state => State,
   middlewares => Mws, methods => [~"GET", ...],
   max_content_length => Bytes, rate_limit => RateLimit,
   max_concurrent_requests => N, overload_mode => Mode,
   fresh_process => Boolean}` — map form; use
  this to attach per-route middlewares, an HTTP-method allowlist, a
  request-body cap, a request-rate limit or a concurrency ceiling.


`Path` is a binary pattern (literal segments, `:param` captures, or
`*wildcard` catch-all). `Handler` is the module implementing
`roadrunner_handler`. `State` is opaque per-route data threaded back
to the handler via `roadrunner_req:state/1`; unset → `undefined`. When
the handler exports `init_route/1`, the handler sees what that returned
for `State` instead (see `compile/2`).
`methods` is a list of uppercase method binaries the route answers;
unset → every method. `max_content_length` is the route's own request-body
cap in bytes, in place of the listener's (larger or smaller) for the
requests the route answers; unset → the listener's. `infinity` sets no cap
on a body the handler reads as it arrives (`body_buffering => manual`);
a body the listener reads whole first (`auto`) keeps the listener's, so
the memory a request may take stays bounded. `rate_limit` is the
route's own per-client request rate (`t:rate_limit/0`), on top of the
listener's `rate_limit`; unset → only the listener's.
`max_concurrent_requests` is how many of the route's requests may run at
once (a `t:roadrunner_listener:positive_limit/0`), on top of the
listener's own ceiling; unset → no ceiling of its own. `overload_mode` is
what happens to a request over it (`t:overload_mode/0`), by default
`{shed, #{}}`; it needs `max_concurrent_requests`. Both take effect in a
listener, which counts the route's requests (see
`roadrunner_listener`'s `routes`).

`fresh_process` is for a handler that waits for messages. HTTP/2 and HTTP/3 run
each request in a process of its own. Over HTTP/1.1 the requests of a connection
run in its process, one after the other. With `true` the connection goes on in a
new process there before each of the route's requests, so the handler waits in one
that no request had before it. Unset, it is `true` for a handler that
exports `handle_info/3` when the routes compile, so for every `{loop, ...}`, and
`false` for any other. A request that asks for a WebSocket gets a new process
whatever the route says. So set `true` for a `{stream, ...}` or `{send, ...}` fun,
or a handler, that has a `receive` of its own. The new
process costs a request some 10 microseconds. So where one module answers a route
with a loop and others with a plain response, give the loop a module of its own, or
the other routes a `false`. On the route of a loop, `false` is only for one that
takes no message but those with a reference of its own.
""".
-type route() ::
    {Path :: binary(), Handler :: module()}
    | {Path :: binary(), Handler :: module(), State :: term()}
    | #{
        path := binary(),
        handler := module(),
        state => term(),
        middlewares => roadrunner_middleware:middlewares(),
        methods => methods(),
        max_content_length => body_limit(),
        rate_limit => rate_limit(),
        max_concurrent_requests => roadrunner_listener:positive_limit(),
        overload_mode => overload_mode(),
        fresh_process => boolean()
    }.

-doc """
What happens to a request that arrives while its route already runs
`max_concurrent_requests` of them. The ceiling is checked once the request
is routed, before its middlewares and handler run. On HTTP/1.1 that is also
before any of its body is read or a `100 Continue` is sent, so a request it
turns away costs no more than its headers. On HTTP/2 and HTTP/3 with
`body_buffering => manual` a waiting request holds at most one stream
window of body (64 KB on HTTP/2, 256 KB by default on HTTP/3), and none
when it sent `Expect: 100-continue`. On HTTP/2 and HTTP/3 with `auto`
buffering the connection reads the whole body first (up to the route's
`max_content_length`), so give an expensive route a low
`max_content_length` there, or use `manual`.

- `{shed, #{retry_after => Secs}}`, the default: answer `503 Service
  Unavailable` with `Retry-After: Secs` (default `1`) on every protocol.
- `{queue, #{max_queued => N, timeout => Ms}}`: wait for a slot, first in
  first out. A request still waiting after `Ms` (default the listener's
  `request_timeout`), or one arriving while `N` (default the route's
  `max_concurrent_requests`) already wait, gets the same `503` with
  `Retry-After: 1`.

There is no `refuse` mode for a route: refusing an HTTP/2 or HTTP/3 stream
invites the client to send it again at once, which suits a listener that
is full, not one route of it.
""".
-type overload_mode() ::
    {shed, #{retry_after => roadrunner_listener:positive_limit()}}
    | {queue, #{
        max_queued => roadrunner_listener:positive_limit(),
        timeout => roadrunner_listener:positive_timeout_ms()
    }}.

%% What identifies a route's concurrency ceiling across `reload_routes/2`:
%% its path as written and its sorted method list (`undefined` for every
%% method). A replacement table keeps the count of a route with the same key.
-doc false.
-type ceiling_key() :: {binary(), [binary()] | undefined}.

%% A route's ceiling as `ceilings/1` reads it: the key, the ceiling and the
%% overload mode with its defaults filled in, except a queue's `timeout`,
%% which defaults to the listener's `request_timeout`.
-type ceiling_spec() :: {
    ceiling_key(),
    roadrunner_listener:positive_limit(),
    {shed, #{retry_after := roadrunner_listener:positive_limit()}}
    | {queue, #{
        max_queued := roadrunner_listener:positive_limit(),
        timeout => roadrunner_listener:positive_timeout_ms()
    }}
}.

-doc """
A route's own per-client request rate: `rate` requests per `period` seconds
(default 1), with a `burst` bucket capacity in requests (default `rate`). It is
a bucket of its own, kept on top of the listener's `rate_limit`, so a request
to the route spends from both and either one can refuse it: a client over the
route's rate gets `429 Too Many Requests` with `Retry-After`, ahead of the
route's own middlewares and its handler. The client is the peer, or the
address `real_ip` resolves behind a trusted proxy, as for the listener's
limit.
""".
-type rate_limit() :: #{
    rate := pos_integer(),
    period => pos_integer(),
    burst => pos_integer()
}.

-doc """
An HTTP-method allowlist for a route: a list of **uppercase** method
binaries (`[~"GET", ~"POST"]`), or `undefined` to answer every method.
`compile/2` turns the list into a `#{Method => true}` set-map so match
time is an O(1) `is_map_key/2` rather than a list scan; methods are
matched byte-exact against `roadrunner_req:method/1` (already uppercase
on the wire), so callers must pass uppercase.

Matching is **literal**: a `[~"GET"]` route does *not* implicitly answer
`HEAD` (or any other verb) -- list every method the route accepts.
A present `methods` must be a non-empty list of binaries; `compile/2`
raises `{invalid_route_methods, _}` on an empty list or non-binary
entries (both would otherwise silently reject every request).
""".
-type methods() :: [binary()] | undefined.

-doc """
Why a route table was rejected, as returned by `validate/1` and raised by
`compile/2`.

- `{invalid_route, Route}` — the entry is not one of the accepted shapes, or
  its path is not a binary / its handler is not a module atom.
- `{invalid_route_methods, Methods}` — a `methods` key that is not a non-empty
  list of binaries.
- `{invalid_route_max_content_length, Value}` — a `max_content_length` key that
  is not a non-negative integer or `infinity`.
- `{invalid_route_rate_limit, Value}` — a `rate_limit` key that is not a
  `t:rate_limit/0` map of positive integers with `rate` set.
- `{invalid_route_max_concurrent_requests, Value}`: a
  `max_concurrent_requests` key that is not a
  `t:roadrunner_listener:positive_limit/0`.
- `{invalid_route_overload_mode, Value}`: an `overload_mode` key that is
  not a `t:overload_mode/0`, or `{Mode, requires_max_concurrent_requests}`
  for one on a route without `max_concurrent_requests`.
- `{invalid_route_fresh_process, Value}`: a `fresh_process` key that is no
  boolean.
- `{invalid_route_path, Path, wildcard_not_last}` — a segment after the
  pattern's `*wildcard`, which no request could ever reach.
- `{unreachable_route, Position, Path, ShadowedBy}` — the entries above this
  one already answer its path for every method it declares. `Position` is the
  1-based index in the table and `ShadowedBy` lists the `{Position, Path}` of
  every earlier route taking work away from it.
""".
-type validation_error() ::
    {invalid_route, route()}
    | {invalid_route_methods, term()}
    | {invalid_route_max_content_length, term()}
    | {invalid_route_rate_limit, term()}
    | {invalid_route_max_concurrent_requests, term()}
    | {invalid_route_overload_mode, term()}
    | {invalid_route_fresh_process, term()}
    | {invalid_route_path, binary(), wildcard_not_last}
    | {unreachable_route, pos_integer(), binary(), [{pos_integer(), binary()}]}.

%% The compiled form of `methods()`: a set-as-map for O(1) membership,
%% or `undefined` for a route that answers every method.
-type method_lookup() :: #{binary() => true} | undefined.

-doc """
A cap on a request body in bytes, or `infinity` for none.
""".
-type body_limit() :: non_neg_integer() | infinity.

-doc """
A route's request limits the connection reads before dispatch, carried in its
compiled entry so the one dispatch match yields them: `undefined` for a route
that sets none, else the body cap its `max_content_length` declares, paired
with the count of its `max_concurrent_requests` when a listener keeps one
(the body cap is then `undefined` when the route sets none). A third element is
there for a route whose handler gets a new process over HTTP/1.1
(`fresh_process`); the count is then `undefined` when the route has none. A route's
`rate_limit` is not here: it is a stage of the route's pipeline
(`roadrunner_route_rate_limit`).
""".
%% The count is a `roadrunner_route_keeper:ceiling()`, internal to the
%% listener, so it is not named here.
-type limits() ::
    undefined
    | body_limit()
    | {body_limit() | undefined, Ceiling :: term()}
    | {body_limit() | undefined, Ceiling :: term() | undefined, fresh_process}.

-doc "An ordered list of routes; matched first-to-last.".
-type routes() :: [route()].

-doc """
Captured route parameters, populated by `match/3`.

`:param` segments produce a single binary value
(`#{~"id" => ~"42"}`). `*wildcard` segments produce the list of
remaining path segments
(`#{~"rest" => [~"a", ~"b"]}`). Empty for routes with no captures.

Captured values are percent-decoded (`/users/caf%C3%A9` binds
`<<"café"/utf8>>`), consistent with query params; a segment whose
percent-escapes are malformed (a `%` not followed by two hex digits)
is kept raw. Decoding does not validate UTF-8, so `%FF` binds the raw
`0xFF` byte. There is no `+` -> space translation -- that is a
query-string convention, so a literal `+` in a path stays a `+`.

Because decoding happens after the path is split on raw `/`, a decoded
value can contain a `/` (`%2F`), a `..`, or a leading `/` — it is not a
single clean path component. A handler that builds a filesystem path or
an outbound URL from a captured value must reject `..` and absolute
segments itself; see `roadrunner_static` for the reference check.
""".
-type bindings() :: #{binary() => binary() | [binary()]}.

-type segment() :: {literal, binary()} | {param, binary()} | {wildcard, binary()}.

-doc """
The compiled-routes representation `match/3` consumes. Treat as
opaque: the shape is an implementation detail and may change.
""".
-opaque compiled() :: {route_node(), tuple()}.

%% The compiled table: a lookup tree over every route's segment pattern,
%% plus a tuple of `{Handler, Pipeline, State, Methods, Limits}` indexed by the
%% route's 1-based position. Each tree node holds the routes whose
%% pattern ends exactly there (`ends`), a child per literal segment
%% (`literals`), a child per `:param` name at this depth (`params`; two
%% routes may name the same position differently), and the routes whose
%% `*wildcard` sits at this depth (`wildcards`). A walk follows the
%% request's segments through the literal child and every param child,
%% so it only ever reaches routes that can match the path, and cost
%% tracks path depth rather than table size.
%%
%% The routes ending at a node share a path, so their method check is
%% folded into one `end_group()` at compile time: the lowest index that
%% answers every method, a map from each declared method to the lowest
%% index declaring it, and the union of declared methods for a `405`.
%% Same-path method dispatch then costs one map lookup, and a node where
%% a single any-method route ends, the usual case, stores just its index.
-record(route_node, {
    ends = none :: end_group(),
    literals = #{} :: #{binary() => route_node()},
    params = [] :: [{binary(), route_node()}],
    wildcards = [] :: [{pos_integer(), binary(), method_lookup()}]
}).
-type route_node() :: #route_node{}.
-type end_group() ::
    none
    | pos_integer()
    | {
        Any :: pos_integer() | none,
        ByMethod :: #{binary() => pos_integer()},
        Allow :: #{binary() => true}
    }.
%% A path match found by the walk: the route index with its bindings when
%% the route answers the method, or the methods it declares when not.
-type path_match() :: {pos_integer(), bindings()} | {reject, #{binary() => true}}.

-doc """
Compile a list of routes into the lookup form `match/3` expects.

Each path is split on `/` (empty leading/trailing segments dropped),
and segments starting with `:` are recorded as named captures.

Raises any `t:validation_error/0` before running a middleware
`init/1` or a handler `init_route/1`, so a table that cannot work never
has side effects. Call `validate/1` first to get the same verdict as a
value instead.

A handler that exports the optional `roadrunner_handler` callback
`init_route/1` has it run here once per route, with the route's state
(`undefined` when it sets none); the return becomes the state the
handler sees and the one `match/3` reports. A raise in it is re-raised
as `{init_route_failed, Path, Handler, Reason}`, naming the route.

Only a route left with nothing to answer is unreachable. Two routes
on the same path declaring disjoint `methods` both stay reachable,
which is how same-path method dispatch works.

Compiled this way, a route's `max_content_length => infinity` keeps the
listener's cap, as with `auto` body buffering (`compile/3`).

`ListenerMws` is the listener-wide middleware list; it is resolved
**once** (running each module's `init/1` a single time) and reused
across every route, composed outermost around each route's own
`middlewares` (with any per-route `state` injected before middlewares
run). The conn loop calls the composed fun straight with the request —
zero closure allocations per request. Pass `[]` for `ListenerMws`
when compiling routes outside a listener (typically only in tests).
""".
-spec compile(routes(), roadrunner_middleware:middlewares()) -> compiled().
compile(Routes, ListenerMws) ->
    compile(Routes, ListenerMws, auto).

-doc """
`compile/2` for a listener whose `body_buffering` is `BodyBuffering`: with
`manual`, a route's `max_content_length => infinity` sets no cap on its
bodies, which handlers read as they arrive; with `auto`, where the
listener reads a body whole before dispatch, the route keeps the
listener's cap.
""".
-spec compile(
    routes(), roadrunner_middleware:middlewares(), roadrunner_listener:body_buffering()
) -> compiled().
compile(Routes, ListenerMws, BodyBuffering) ->
    compile(Routes, ListenerMws, BodyBuffering, #{}).

%% `compile/3` with the counts a listener keeps for the routes'
%% `max_concurrent_requests`, by `ceiling_key/1`. A route with a ceiling and
%% no count compiles without one, as outside a listener.
-doc false.
-spec compile(
    routes(),
    roadrunner_middleware:middlewares(),
    roadrunner_listener:body_buffering(),
    #{ceiling_key() => roadrunner_route_keeper:ceiling()}
) -> compiled().
compile(Routes, ListenerMws, BodyBuffering, Ceilings) when
    is_list(Routes),
    is_list(ListenerMws),
    (BodyBuffering =:= auto orelse BodyBuffering =:= manual),
    is_map(Ceilings)
->
    case validate(Routes) of
        ok ->
            ResolvedListener = roadrunner_middleware:resolve(ListenerMws),
            build_table([
                compile_route(R, ResolvedListener, BodyBuffering, Ceilings)
             || R <- Routes
            ]);
        {error, Reason} ->
            error(Reason)
    end.

-doc """
Check a route table without building it, returning the verdict as a value.

`compile/2` runs exactly this and raises on `{error, Reason}`, so a
table `validate/1` accepts is one `compile/2` will not reject. Use it
where raising is the wrong answer: `roadrunner_listener:reload_routes/2`
validates a replacement table this way so a bad one is refused without
disturbing the table already serving.

Covers everything decidable from the table itself: entry shapes, method
allowlists, wildcard placement, and whether every route can be reached.
It does not run middleware `init/1` or handler `init_route/1`, so a
per-route middleware or a handler that rejects its config there still
surfaces at `compile/2` time.
""".
-spec validate(routes()) -> ok | {error, validation_error()}.
validate(Routes) when is_list(Routes) ->
    maybe
        {ok, Specs} ?= route_specs(Routes, 1),
        check_shadowing(Specs)
    end.

-spec compile_route(
    route(),
    [roadrunner_middleware:resolved()],
    roadrunner_listener:body_buffering(),
    #{ceiling_key() => roadrunner_route_keeper:ceiling()}
) ->
    {[segment()], module(), roadrunner_middleware:next(), term(), method_lookup(), limits()}.
compile_route({Path, Handler}, ResolvedListener, _BodyBuffering, _Ceilings) when
    is_binary(Path), is_atom(Handler)
->
    Limits = with_fresh(fresh(Handler, #{}), undefined),
    build_route(Path, Handler, no_state, [], undefined, Limits, ResolvedListener);
compile_route({Path, Handler, State}, ResolvedListener, _BodyBuffering, _Ceilings) when
    is_binary(Path), is_atom(Handler)
->
    Limits = with_fresh(fresh(Handler, #{}), undefined),
    build_route(Path, Handler, {state, State}, [], undefined, Limits, ResolvedListener);
compile_route(
    #{path := Path, handler := Handler} = Route, ResolvedListener, BodyBuffering, Ceilings
) when
    is_binary(Path), is_atom(Handler)
->
    StateArg =
        case Route of
            #{state := S} -> {state, S};
            _ -> no_state
        end,
    build_route(
        Path,
        Handler,
        StateArg,
        route_middlewares(Route),
        compile_methods(maps:get(methods, Route, undefined)),
        with_fresh(fresh(Handler, Route), route_limits(Route, BodyBuffering, Ceilings)),
        ResolvedListener
    ).

%% One route's compiled entry, whatever shape it was written in. The handler's
%% `init_route/1` runs first, so the state its pipeline injects and the state
%% `match/3` reports are both the one it returned.
-spec build_route(
    binary(),
    module(),
    no_state | {state, term()},
    roadrunner_middleware:middlewares(),
    method_lookup(),
    limits(),
    [roadrunner_middleware:resolved()]
) -> {[segment()], module(), roadrunner_middleware:next(), term(), method_lookup(), limits()}.
build_route(Path, Handler, StateArg0, RouteMws, Methods, Limits, ResolvedListener) ->
    StateArg = init_handler_state(Path, Handler, StateArg0),
    StateValue =
        case StateArg of
            {state, S} -> S;
            no_state -> undefined
        end,
    {
        compile_path(Path),
        Handler,
        roadrunner_middleware:compile_pipeline(ResolvedListener, RouteMws, Handler, StateArg),
        StateValue,
        Methods,
        Limits
    }.

%% Run `Handler`'s optional `init_route/1` on a route's state, returning the
%% state the route then carries. A handler without the callback keeps its state
%% as written, so a stateless route stays stateless and costs nothing more per
%% request. One with it is handed the route's state (`undefined` when the route
%% sets none) and its return always becomes the route's state. A raise is
%% re-raised in its own class with the route named: `Path` is the route's path,
%% or `undefined` for the listener's single-handler `routes` forms, which have
%% none. Shared with `roadrunner_listener` for those forms.
-doc false.
-spec init_handler_state(binary() | undefined, module(), no_state | {state, term()}) ->
    no_state | {state, term()}.
init_handler_state(Path, Handler, StateArg) ->
    case has_init_route(Handler) of
        false ->
            StateArg;
        true ->
            State =
                case StateArg of
                    {state, S} -> S;
                    no_state -> undefined
                end,
            try
                {state, Handler:init_route(State)}
            catch
                Class:Reason:Stack ->
                    erlang:raise(Class, {init_route_failed, Path, Handler, Reason}, Stack)
            end
    end.

%% Whether `Handler` exports the optional `init_route/1`. The module is loaded
%% first so `function_exported/3` can see it (it reports `false` for an unloaded
%% module even when the export exists). A handler that cannot be loaded has no
%% hook to run: the route compiles as before and fails on its first request, so
%% a table may still name a module that is loaded later.
-spec has_init_route(module()) -> boolean().
has_init_route(Handler) ->
    case code:ensure_loaded(Handler) of
        {module, Handler} -> erlang:function_exported(Handler, init_route, 1);
        {error, _Reason} -> false
    end.

%% A route's body cap, with the count of its ceiling when it has one.
-spec route_limits(
    map(),
    roadrunner_listener:body_buffering(),
    #{ceiling_key() => roadrunner_route_keeper:ceiling()}
) -> limits().
route_limits(#{max_concurrent_requests := _} = Route, BodyBuffering, Ceilings) ->
    Body = body_limit(Route, BodyBuffering),
    case maps:find(ceiling_key(Route), Ceilings) of
        {ok, Ceiling} -> {Body, Ceiling};
        error -> Body
    end;
route_limits(Route, BodyBuffering, _Ceilings) ->
    body_limit(Route, BodyBuffering).

%% The limits of a listener's single handler, whose map form takes a `fresh_process` as
%% a route does.
-doc false.
-spec handler_limits(module(), map()) -> {ok, limits()} | {error, validation_error()}.
handler_limits(Handler, Route) ->
    case check_fresh_process(Route) of
        ok -> {ok, with_fresh(fresh(Handler, Route), undefined)};
        {error, _} = Error -> Error
    end.

-spec with_fresh(boolean(), limits()) -> limits().
with_fresh(false, Limits) -> Limits;
with_fresh(true, {Body, Ceiling}) -> {Body, Ceiling, fresh_process};
with_fresh(true, Body) -> {Body, undefined, fresh_process}.

%% Whether an HTTP/1.1 connection goes on in a new process before the route's handler
%% (`roadrunner_fresh_process`): what the route says, else `true` for a handler that can
%% answer with a `{loop, ...}`, as it exports `handle_info/3`. One that cannot be loaded
%% yet might export it (`has_init_route/1`).
-spec fresh(module(), map()) -> boolean().
fresh(_Handler, #{fresh_process := Fresh}) ->
    Fresh;
fresh(Handler, _Route) ->
    case code:ensure_loaded(Handler) of
        {module, Handler} -> erlang:function_exported(Handler, handle_info, 3);
        {error, _Reason} -> true
    end.

%% A route's `max_content_length => infinity` holds for bodies read as they
%% arrive; one the listener reads whole first keeps the listener's cap.
-spec body_limit(map(), roadrunner_listener:body_buffering()) -> body_limit() | undefined.
body_limit(#{max_content_length := infinity}, auto) -> undefined;
body_limit(#{max_content_length := Max}, _BodyBuffering) -> Max;
body_limit(_Route, _BodyBuffering) -> undefined.

%% A route's own middlewares, led by its `rate_limit` stage when it sets one:
%% after the listener's middlewares (which still decorate a refusal) and ahead
%% of the route's work. A route without a limit has no stage, so no check.
-spec route_middlewares(map()) -> roadrunner_middleware:middlewares().
route_middlewares(#{path := Path, rate_limit := RateLimit} = Route) ->
    Methods =
        case Route of
            #{methods := RouteMethods} -> lists:usort(RouteMethods);
            _ -> undefined
        end,
    Stage = #{rate_limit => RateLimit, path => Path, methods => Methods},
    [{roadrunner_route_rate_limit, Stage} | maps:get(middlewares, Route, [])];
route_middlewares(Route) ->
    maps:get(middlewares, Route, []).

-spec build_table(
    [{[segment()], module(), roadrunner_middleware:next(), term(), method_lookup(), limits()}]
) -> compiled().
build_table(Compiled) ->
    %% Ascending index order, so the first route to claim a method or
    %% the any-method slot at a node is also the lowest.
    Tree = lists:foldl(
        fun({Index, {Pattern, _Handler, _Pipeline, _State, Methods, _Limits}}, Node) ->
            insert(Pattern, Index, Methods, Node)
        end,
        #route_node{},
        lists:enumerate(Compiled)
    ),
    Entries = list_to_tuple([
        {Handler, Pipeline, State, Methods, Limits}
     || {_Pattern, Handler, Pipeline, State, Methods, Limits} <- Compiled
    ]),
    {Tree, Entries}.

%% Add the route at `Index` to the tree along its pattern. A wildcard is
%% always the last segment (`check_wildcard_last/2`), so it ends the walk.
-spec insert([segment()], pos_integer(), method_lookup(), route_node()) -> route_node().
insert([], Index, Methods, #route_node{ends = Group} = Node) ->
    Node#route_node{ends = add_end(Index, Methods, Group)};
insert([{literal, Lit} | Rest], Index, Methods, #route_node{literals = Lits} = Node) ->
    Child =
        case Lits of
            #{Lit := Existing} -> Existing;
            #{} -> #route_node{}
        end,
    Node#route_node{literals = Lits#{Lit => insert(Rest, Index, Methods, Child)}};
insert([{param, Name} | Rest], Index, Methods, #route_node{params = Params} = Node) ->
    Child =
        case lists:keyfind(Name, 1, Params) of
            {Name, Existing} -> Existing;
            false -> #route_node{}
        end,
    Node#route_node{
        params = lists:keystore(Name, 1, Params, {Name, insert(Rest, Index, Methods, Child)})
    };
insert([{wildcard, Name}], Index, Methods, #route_node{wildcards = Wildcards} = Node) ->
    Node#route_node{wildcards = [{Index, Name, Methods} | Wildcards]}.

%% Fold one more route into a node's end group. Earlier (lower) indexes
%% keep their slots: `maps:merge/2` lets its second argument win. Once an
%% any-method route ends at a node, any later route ending there answers
%% nothing and `validate/1` has rejected the table as unreachable, so an
%% any-method slot is only ever filled last and is always the highest
%% index in its group.
-spec add_end(pos_integer(), method_lookup(), end_group()) -> end_group().
add_end(Index, undefined, none) ->
    Index;
add_end(Index, Methods, none) ->
    {none, #{M => Index || M := true <- Methods}, Methods};
add_end(Index, undefined, {none, ByMethod, Allow}) ->
    {Index, ByMethod, Allow};
add_end(Index, Methods, {none, ByMethod, Allow}) ->
    {none, maps:merge(#{M => Index || M := true <- Methods}, ByMethod), maps:merge(Allow, Methods)}.

-spec compile_path(binary()) -> [segment()].
compile_path(Path) ->
    [
        Segment
     || Raw <- raw_segments(Path), Segment <- [compile_segment(Raw)], Segment =/= {literal, ~"."}
    ].

-spec compile_segment(binary()) -> segment().
compile_segment(<<":", Name/binary>>) -> {param, Name};
compile_segment(<<"*", Name/binary>>) -> {wildcard, Name};
compile_segment(Lit) -> {literal, decode_segment(Lit)}.

%% Compile a route's `methods` allowlist into a set-map for O(1) match-time
%% membership; `undefined` (no allowlist) passes through to answer every method.
%% `check_methods/1` has already rejected every shape this cannot handle, so
%% there is nothing left to guard.
-spec compile_methods(methods()) -> method_lookup().
compile_methods(undefined) ->
    undefined;
compile_methods(Methods) ->
    maps:from_keys(Methods, true).

%% A present `methods` must be a non-empty list of binaries -- an empty list
%% (a route that answers nothing) or non-binary entries (which could never match
%% the binary wire method) are config errors, reported rather than left to
%% silently 405 every request.
-spec check_methods(methods()) -> ok | {error, validation_error()}.
check_methods(undefined) ->
    ok;
check_methods(Methods) when is_list(Methods), Methods =/= [] ->
    case lists:all(fun is_binary/1, Methods) of
        true -> ok;
        false -> {error, {invalid_route_methods, Methods}}
    end;
check_methods(Methods) ->
    {error, {invalid_route_methods, Methods}}.

%% The per-route facts the reachability check works from: the route's 1-based
%% position in the table (so the error can point at a line), the path as the
%% caller wrote it, its compiled segment pattern, and its compiled method
%% allowlist.
-type route_spec() :: {pos_integer(), binary(), [segment()], method_lookup()}.

%% The methods a route can still answer that no earlier route has taken:
%% `any` for a route declaring no allowlist, otherwise the remaining set.
-type uncovered() :: any | #{binary() => true}.

%% The routes already checked, by pattern, for `check_shadowing/2` to find the
%% ones covering the next route without scanning them all.
-record(shadow_node, {
    ends = [] :: [route_spec()],
    literals = #{} :: #{binary() => shadow_node()},
    param :: shadow_node() | undefined,
    wildcards = [] :: [route_spec()]
}).
-type shadow_node() :: #shadow_node{}.

%% Build the reachability facts for every route, checking each entry on the way
%% past and stopping at the first bad one. The pattern and the method set are
%% derived here rather than read back off the compiled routes so the whole table
%% is checked before `compile/2` resolves any middleware -- a table that cannot
%% work never runs a middleware `init/1`.
-spec route_specs(routes(), pos_integer()) -> {ok, [route_spec()]} | {error, validation_error()}.
route_specs([], _Pos) ->
    {ok, []};
route_specs([Route | Rest], Pos) ->
    maybe
        {ok, Spec} ?= route_spec(Route, Pos),
        {ok, Specs} ?= route_specs(Rest, Pos + 1),
        {ok, [Spec | Specs]}
    end.

-spec route_spec(route(), pos_integer()) -> {ok, route_spec()} | {error, validation_error()}.
route_spec(Route, Pos) ->
    maybe
        {ok, Path} ?= route_path(Route),
        Pattern = compile_path(Path),
        ok ?= check_wildcard_last(Pattern, Path),
        {ok, Methods} ?= route_methods(Route),
        ok ?= check_max_content_length(Route),
        ok ?= check_rate_limit(Route),
        ok ?= check_ceiling(Route),
        ok ?= check_fresh_process(Route),
        {ok, {Pos, Path, Pattern, Methods}}
    end.

%% The accepted entry shapes, and the only place they are checked. These clauses
%% mirror `compile_route/2`'s heads exactly: a table this accepts is one the
%% build pass can destructure without a surprise.
-spec route_path(route()) -> {ok, binary()} | {error, validation_error()}.
route_path({Path, Handler}) when is_binary(Path), is_atom(Handler) ->
    {ok, Path};
route_path({Path, Handler, _State}) when is_binary(Path), is_atom(Handler) ->
    {ok, Path};
route_path(#{path := Path, handler := Handler}) when is_binary(Path), is_atom(Handler) ->
    {ok, Path};
route_path(Route) ->
    {error, {invalid_route, Route}}.

-spec route_methods(route()) -> {ok, method_lookup()} | {error, validation_error()}.
route_methods(#{methods := Methods}) ->
    maybe
        ok ?= check_methods(Methods),
        {ok, compile_methods(Methods)}
    end;
route_methods(_Route) ->
    {ok, undefined}.

-spec check_max_content_length(route()) -> ok | {error, validation_error()}.
check_max_content_length(#{max_content_length := Max}) when is_integer(Max), Max >= 0 ->
    ok;
check_max_content_length(#{max_content_length := infinity}) ->
    ok;
check_max_content_length(#{max_content_length := Max}) ->
    {error, {invalid_route_max_content_length, Max}};
check_max_content_length(_Route) ->
    ok.

-spec check_rate_limit(route()) -> ok | {error, validation_error()}.
check_rate_limit(#{rate_limit := RateLimit}) ->
    case roadrunner_rate_limit:valid(RateLimit, [rate, period, burst]) of
        true -> ok;
        false -> {error, {invalid_route_rate_limit, RateLimit}}
    end;
check_rate_limit(_Route) ->
    ok.

%% A route's `max_concurrent_requests`, and the `overload_mode` that needs it.
-spec check_ceiling(route()) -> ok | {error, validation_error()}.
check_ceiling(#{max_concurrent_requests := Max} = Route) when
    is_integer(Max), Max >= 1, Max =< ?MAX_LIMIT
->
    case Route of
        #{overload_mode := Mode} ->
            case overload_mode(Mode) of
                {ok, _Normalized} -> ok;
                error -> {error, {invalid_route_overload_mode, Mode}}
            end;
        #{} ->
            ok
    end;
check_ceiling(#{max_concurrent_requests := Max}) ->
    {error, {invalid_route_max_concurrent_requests, Max}};
check_ceiling(#{overload_mode := Mode}) ->
    {error, {invalid_route_overload_mode, {Mode, requires_max_concurrent_requests}}};
check_ceiling(_Route) ->
    ok.

%% An `overload_mode` with the defaults filled in, but a queue's `timeout`,
%% which the listener fills from its `request_timeout`. Only the keys a mode
%% documents are taken: a misspelled one would otherwise leave its default in
%% place without a word.
-spec overload_mode(term()) ->
    {ok,
        {shed, #{retry_after := roadrunner_listener:positive_limit()}}
        | {queue, #{
            max_queued => roadrunner_listener:positive_limit(),
            timeout => roadrunner_listener:positive_timeout_ms()
        }}}
    | error.
overload_mode({shed, Opts}) when is_map(Opts) ->
    case maps:without([retry_after], Opts) of
        Rest when map_size(Rest) =:= 0 ->
            case maps:get(retry_after, Opts, 1) of
                Secs when is_integer(Secs), Secs >= 1, Secs =< ?MAX_LIMIT ->
                    {ok, {shed, #{retry_after => Secs}}};
                _ ->
                    error
            end;
        _ ->
            error
    end;
overload_mode({queue, Opts}) when is_map(Opts) ->
    case maps:without([max_queued, timeout], Opts) of
        Rest when map_size(Rest) =:= 0 ->
            case lists:all(fun valid_queue_opt/1, maps:to_list(Opts)) of
                true -> {ok, {queue, Opts}};
                false -> error
            end;
        _ ->
            error
    end;
overload_mode(_Mode) ->
    error.

-spec valid_queue_opt({max_queued | timeout, term()}) -> boolean().
valid_queue_opt({max_queued, N}) ->
    is_integer(N) andalso N >= 1 andalso N =< ?MAX_LIMIT;
valid_queue_opt({timeout, Ms}) ->
    is_integer(Ms) andalso Ms >= 1 andalso Ms =< ?MAX_TIMEOUT_MS.

-doc false.
%% The concurrency ceilings a valid table declares, in table order, for the
%% listener to count them: each route's key, ceiling, and overload mode with
%% its defaults filled in (a queue's `max_queued` follows the ceiling), but a
%% queue's `timeout`, which follows the listener's `request_timeout`.
-spec ceilings(routes()) -> [ceiling_spec()].
ceilings(Routes) ->
    [
        {ceiling_key(Route), Max, ceiling_mode(Max, maps:get(overload_mode, Route, {shed, #{}}))}
     || #{max_concurrent_requests := Max} = Route <- Routes
    ].

-spec check_fresh_process(route() | map()) -> ok | {error, validation_error()}.
check_fresh_process(#{fresh_process := Fresh}) when not is_boolean(Fresh) ->
    {error, {invalid_route_fresh_process, Fresh}};
check_fresh_process(_Route) ->
    ok.

-doc false.
%% The counts of the ceilings a compiled table carries, one per route with
%% a ceiling a listener keeps.
-spec compiled_ceilings(compiled()) -> [roadrunner_route_keeper:ceiling()].
compiled_ceilings({_Tree, Entries}) ->
    lists:append([
        ceiling_in(Limits)
     || {_Handler, _Pipeline, _State, _Methods, Limits} <- tuple_to_list(Entries)
    ]).

-spec ceiling_in(limits()) -> [roadrunner_route_keeper:ceiling()].
ceiling_in({_Body, Ceiling}) -> [Ceiling];
ceiling_in({_Body, Ceiling, _Fresh}) when Ceiling =/= undefined -> [Ceiling];
ceiling_in(_Limits) -> [].

-spec ceiling_mode(roadrunner_listener:positive_limit(), overload_mode()) ->
    {shed, #{retry_after := roadrunner_listener:positive_limit()}}
    | {queue, #{
        max_queued := roadrunner_listener:positive_limit(),
        timeout => roadrunner_listener:positive_timeout_ms()
    }}.
ceiling_mode(Max, Mode) ->
    case overload_mode(Mode) of
        {ok, {shed, _} = Shed} -> Shed;
        {ok, {queue, Opts}} -> {queue, maps:merge(#{max_queued => Max}, Opts)}
    end.

-doc false.
%% What identifies a route's ceiling across reloads (`t:ceiling_key/0`).
-spec ceiling_key(map()) -> ceiling_key().
ceiling_key(#{path := Path, methods := Methods}) ->
    {Path, lists:usort(Methods)};
ceiling_key(#{path := Path}) ->
    {Path, undefined}.

%% `match_pattern/3` consumes a wildcard only as a pattern's final segment, so a
%% route carrying anything after its `*` can never answer a request. That is a
%% typo in the table rather than a route: reject it instead of registering an
%% entry guaranteed to be dead.
-spec check_wildcard_last([segment()], binary()) -> ok | {error, validation_error()}.
check_wildcard_last([], _Path) ->
    ok;
check_wildcard_last([{wildcard, _Name}], _Path) ->
    ok;
check_wildcard_last([{wildcard, _Name} | _Rest], Path) ->
    {error, {invalid_route_path, Path, wildcard_not_last}};
check_wildcard_last([_Segment | Rest], Path) ->
    check_wildcard_last(Rest, Path).

%% Reject any route the entries above it already answer in full. First-match
%% wins is the documented rule, so a route the scan can never reach is dead
%% weight that surfaces at runtime as a 404 (or the wrong handler) with nothing
%% at boot to explain it -- and the wildcard doing the swallowing is often one a
%% framework generated rather than one the author typed. Each route is checked
%% against a tree of the routes above it, which hands back only the earlier
%% routes whose path covers it, so a large table does not compare every pair.
-spec check_shadowing([route_spec()]) -> ok | {error, validation_error()}.
check_shadowing(Specs) ->
    check_shadowing(Specs, #shadow_node{}).

-spec check_shadowing([route_spec()], shadow_node()) -> ok | {error, validation_error()}.
check_shadowing([], _Earlier) ->
    ok;
check_shadowing([{Pos, Path, Pattern, Methods} = Spec | Rest], Earlier) ->
    Covering = lists:sort(covering(Pattern, Earlier, [])),
    case shadowed_by(Covering, uncovered(Methods)) of
        reachable -> check_shadowing(Rest, add_spec(Pattern, Spec, Earlier));
        {shadowed, By} -> {error, {unreachable_route, Pos, Path, By}}
    end.

-spec uncovered(method_lookup()) -> uncovered().
uncovered(undefined) ->
    any;
uncovered(Methods) ->
    Methods.

%% Walk the earlier routes covering this one in table order, narrowing the
%% methods it can still answer. Returns the routes that took methods away from
%% it once nothing is left, or `reachable`. A covering route contributing no
%% method the later one declares is stepped over, so the error names only the
%% entries actually in the way.
-spec shadowed_by([route_spec()], uncovered()) ->
    reachable | {shadowed, [{pos_integer(), binary()}]}.
shadowed_by([], _Uncovered) ->
    reachable;
shadowed_by([{EarlierPos, EarlierPath, _Pattern, EarlierMethods} | Rest], Uncovered) ->
    case take_methods(EarlierMethods, Uncovered) of
        empty ->
            {shadowed, [{EarlierPos, EarlierPath}]};
        Uncovered ->
            shadowed_by(Rest, Uncovered);
        Narrowed ->
            case shadowed_by(Rest, Narrowed) of
                reachable -> reachable;
                {shadowed, By} -> {shadowed, [{EarlierPos, EarlierPath} | By]}
            end
    end.

%% Narrow the methods a later route can still answer by the ones an earlier,
%% path-covering route takes. An earlier route with no allowlist answers every
%% method and leaves nothing. A later route with no allowlist (`any`) answers
%% every method, which no finite set of earlier allowlists can exhaust.
-spec take_methods(method_lookup(), uncovered()) -> uncovered() | empty.
take_methods(undefined, _Uncovered) ->
    empty;
take_methods(_Methods, any) ->
    any;
take_methods(Methods, Uncovered) ->
    case maps:without(maps:keys(Methods), Uncovered) of
        Emptied when map_size(Emptied) =:= 0 -> empty;
        Narrowed -> Narrowed
    end.

%% The earlier routes whose pattern matches every path `Later` matches, added
%% to `Acc` in no particular order. Patterns are well-formed by here (any
%% wildcard is the final segment), so a positional walk decides it: an earlier
%% wildcard absorbs whatever remains, a `:param` covers any single segment a
%% literal or another param could take, and a literal covers only the same
%% literal.
-spec covering([segment()], shadow_node(), [route_spec()]) -> [route_spec()].
covering(Later, #shadow_node{wildcards = Wildcards} = Node, Acc) ->
    covering_next(Later, Node, lists:reverse(Wildcards, Acc)).

-spec covering_next([segment()], shadow_node(), [route_spec()]) -> [route_spec()].
covering_next([], #shadow_node{ends = Ends}, Acc) ->
    lists:reverse(Ends, Acc);
covering_next([{literal, Lit} | Rest], #shadow_node{literals = Lits, param = Param}, Acc) ->
    WithParam = covering_param(Rest, Param, Acc),
    case Lits of
        #{Lit := Child} -> covering(Rest, Child, WithParam);
        #{} -> WithParam
    end;
covering_next([{param, _Name} | Rest], #shadow_node{param = Param}, Acc) ->
    covering_param(Rest, Param, Acc);
covering_next([{wildcard, _Name}], _Node, Acc) ->
    Acc.

-spec covering_param([segment()], shadow_node() | undefined, [route_spec()]) -> [route_spec()].
covering_param(_Later, undefined, Acc) ->
    Acc;
covering_param(Later, Child, Acc) ->
    covering(Later, Child, Acc).

%% Add a reachable route to the tree the routes below it are checked against.
%% Param names don't matter to coverage, so every `:param` shares one branch.
-spec add_spec([segment()], route_spec(), shadow_node()) -> shadow_node().
add_spec([], Spec, #shadow_node{ends = Ends} = Node) ->
    Node#shadow_node{ends = [Spec | Ends]};
add_spec([{literal, Lit} | Rest], Spec, #shadow_node{literals = Lits} = Node) ->
    Child =
        case Lits of
            #{Lit := Existing} -> Existing;
            #{} -> #shadow_node{}
        end,
    Node#shadow_node{literals = Lits#{Lit => add_spec(Rest, Spec, Child)}};
add_spec([{param, _Name} | Rest], Spec, #shadow_node{param = Param} = Node) ->
    Child =
        case Param of
            undefined -> #shadow_node{};
            Existing -> Existing
        end,
    Node#shadow_node{param = add_spec(Rest, Spec, Child)};
add_spec([{wildcard, _Name}], Spec, #shadow_node{wildcards = Wildcards} = Node) ->
    Node#shadow_node{wildcards = [Spec | Wildcards]}.

-doc """
Look up the handler for a given request method + path.

Returns `{ok, Handler, Bindings, Pipeline, State}` on a match —
`Bindings` is a map populated with captures from `:param` segments
(empty for purely literal routes); `Pipeline` is the pre-composed
`next()` fun built at compile time (listener mws ++ per-route mws,
optionally wrapped in a state-injecting outermost closure, ending in
`fun Handler:handle/1`); `State` is the per-route opaque state
attached by the user at compile time (or `undefined` when the route
shape didn't carry any). The conn loop just calls `Pipeline` —
`State` is for callers who need to introspect a route outside the
request flow.

`Method` is the uppercase request-method binary. A route with no
`methods` allowlist answers every method; otherwise the method must be
a member. When a route's path matches but its method does not, the
scan continues (so a later same-path route can answer the method —
that is how same-path method dispatch works). If at least one route's
path matched but none answered the method, returns
`{method_not_allowed, Allowed}` where `Allowed` is the sorted,
de-duplicated union of those routes' methods (for a `405` `Allow`
header). Returns `not_found` when no compiled route's path matches at
all.

`OPTIONS *` asks about the server as a whole, not about a resource
(RFC 9110 §9.3.7), so it never reaches a route, not even a `/:param`
or `/*wildcard` one: it resolves to the router's own answer, a `200`
with an empty body, and `Handler` is `roadrunner_router`. No middleware
runs for it, as for a `404` or a `405`.
""".
-spec match(Method :: binary(), Path :: binary(), compiled()) ->
    {ok, module(), bindings(), roadrunner_middleware:next(), term()}
    | {method_not_allowed, [binary()]}
    | not_found.
match(Method, Path, Compiled) ->
    case resolve(Method, Path, Compiled) of
        {ok, Handler, Bindings, Pipeline, State, _Limits} ->
            {ok, Handler, Bindings, Pipeline, State};
        Other ->
            Other
    end.

%% `match/3` plus the matched route's `limits()`, for the connection loops:
%% the one dispatch match also yields the route's request limits.
-doc false.
-spec resolve(Method :: binary(), Path :: binary(), compiled()) ->
    {ok, module(), bindings(), roadrunner_middleware:next(), term(), limits()}
    | {method_not_allowed, [binary()]}
    | not_found.
resolve(Method, <<$/, Rest/binary>>, {Tree, Entries}) when is_binary(Method) ->
    %% An origin-form path, what every request but `OPTIONS *` carries. The
    %% leading `/` is matched here instead of by the segment split.
    case collect(Tree, path_segments(Rest), Method, #{}, []) of
        [] ->
            not_found;
        [{Index, Bindings}] when is_integer(Index) ->
            %% A single path match that answers the method, the usual case.
            answer(Index, Bindings, Entries);
        Matches ->
            select(Matches, Entries)
    end;
resolve(~"OPTIONS", ~"*", _Compiled) ->
    %% The asterisk-form, about the server rather than a resource (RFC 9110
    %% §9.3.7). Only `OPTIONS` may carry it (RFC 9112 §3.2.4, RFC 9113
    %% §8.3.1, RFC 9114 §4.3.1), so the request parsers reject it with any
    %% other method.
    {ok, ?MODULE, #{}, fun server_options/1, undefined, undefined};
resolve(Method, Path, Compiled) when is_binary(Method), is_binary(Path) ->
    %% A path given to `match/3` without its leading `/`.
    resolve(Method, <<$/, Path/binary>>, Compiled).

%% Whether the server knows `Method`, for a request whose path matched and whose
%% method did not: a `405` if so, else a `501` (RFC 9110 §9.1). It knows the
%% methods of RFC 9110 and `PATCH` (RFC 5789), and those its routes answer. A
%% route without `methods` answers every one, so beside it none is unknown.
%% Only such a request comes here, and only an unusual method walks the routes.
-doc false.
-spec implements(Method :: binary(), compiled()) -> boolean().
implements(~"GET", _Compiled) -> true;
implements(~"HEAD", _Compiled) -> true;
implements(~"POST", _Compiled) -> true;
implements(~"PUT", _Compiled) -> true;
implements(~"PATCH", _Compiled) -> true;
implements(~"DELETE", _Compiled) -> true;
implements(~"OPTIONS", _Compiled) -> true;
implements(~"TRACE", _Compiled) -> true;
implements(~"CONNECT", _Compiled) -> true;
implements(Method, {_Tree, Entries}) -> answered(Method, Entries, tuple_size(Entries)).

-spec answered(binary(), tuple(), non_neg_integer()) -> boolean().
answered(_Method, _Entries, 0) ->
    false;
answered(Method, Entries, Index) ->
    {_Handler, _Pipeline, _State, Methods, _Limits} = element(Index, Entries),
    method_allowed(Method, Methods) orelse answered(Method, Entries, Index - 1).

%% The answer to `OPTIONS *`: the server is up and speaks HTTP. It names
%% no methods (no `Allow`), as which methods a server answers depends on
%% the resource.
-spec server_options(roadrunner_req:request()) -> roadrunner_handler:result().
server_options(Req) ->
    {{200, [], ~""}, Req}.

%% Every path match for the segments, in no particular order (see
%% `path_match()`). Bindings are built as the walk goes and only kept
%% for a route that matches in full.
-spec collect(route_node(), [binary()], binary(), bindings(), [path_match()]) ->
    [path_match()].
collect(
    #route_node{literals = Lits, params = [], wildcards = []},
    [Segment | Rest],
    Method,
    Bindings,
    Acc
) ->
    %% Literal-only node, the common shape: skip the param and wildcard passes.
    case Lits of
        #{Segment := Child} -> collect(Child, Rest, Method, Bindings, Acc);
        #{} -> Acc
    end;
collect(#route_node{ends = Group, wildcards = []}, [], Method, Bindings, Acc) ->
    end_match(Group, Method, Bindings, Acc);
collect(
    #route_node{literals = Lits, params = [{Name, Child}], wildcards = []},
    [Segment | Rest],
    Method,
    Bindings,
    Acc
) ->
    %% One param child and no wildcard, the usual shape below a literal.
    Acc1 = collect(Child, Rest, Method, Bindings#{Name => Segment}, Acc),
    case Lits of
        #{Segment := LitChild} -> collect(LitChild, Rest, Method, Bindings, Acc1);
        #{} -> Acc1
    end;
collect(
    #route_node{literals = Lits, params = Params, wildcards = []},
    [Segment | Rest],
    Method,
    Bindings,
    Acc
) ->
    Acc1 = add_params(Params, Segment, Rest, Method, Bindings, Acc),
    case Lits of
        #{Segment := Child} -> collect(Child, Rest, Method, Bindings, Acc1);
        #{} -> Acc1
    end;
collect(#route_node{ends = Group, wildcards = Wildcards}, [], Method, Bindings, Acc) ->
    end_match(Group, Method, Bindings, add_wildcards(Wildcards, [], Method, Bindings, Acc));
collect(
    #route_node{literals = Lits, params = Params, wildcards = Wildcards},
    [Segment | Rest] = Segments,
    Method,
    Bindings,
    Acc0
) ->
    Acc1 = add_wildcards(Wildcards, Segments, Method, Bindings, Acc0),
    Acc2 = add_params(Params, Segment, Rest, Method, Bindings, Acc1),
    case Lits of
        #{Segment := Child} -> collect(Child, Rest, Method, Bindings, Acc2);
        #{} -> Acc2
    end.

%% The lowest route ending here that answers `Method`: the method's own
%% slot, else the any-method slot (always the higher index, see
%% `add_end/3`).
-spec end_match(end_group(), binary(), bindings(), [path_match()]) -> [path_match()].
end_match(none, _Method, _Bindings, Acc) ->
    Acc;
end_match(Index, _Method, Bindings, Acc) when is_integer(Index) ->
    [{Index, Bindings} | Acc];
end_match({Any, ByMethod, Allow}, Method, Bindings, Acc) ->
    case ByMethod of
        #{Method := Index} -> [{Index, Bindings} | Acc];
        #{} when Any =/= none -> [{Any, Bindings} | Acc];
        #{} -> [{reject, Allow} | Acc]
    end.

-spec add_wildcards(
    [{pos_integer(), binary(), method_lookup()}], [binary()], binary(), bindings(), [path_match()]
) -> [path_match()].
add_wildcards([{Index, Name, Methods} | More], Segments, Method, Bindings, Acc) ->
    Match =
        case method_allowed(Method, Methods) of
            true -> {Index, Bindings#{Name => Segments}};
            false -> {reject, Methods}
        end,
    add_wildcards(More, Segments, Method, Bindings, [Match | Acc]);
add_wildcards([], _Segments, _Method, _Bindings, Acc) ->
    Acc.

-spec add_params(
    [{binary(), route_node()}], binary(), [binary()], binary(), bindings(), [path_match()]
) -> [path_match()].
add_params([{Name, Child} | More], Segment, Rest, Method, Bindings, Acc) ->
    add_params(
        More,
        Segment,
        Rest,
        Method,
        Bindings,
        collect(Child, Rest, Method, Bindings#{Name => Segment}, Acc)
    );
add_params([], _Segment, _Rest, _Method, _Bindings, Acc) ->
    Acc.

%% Routes are tried in declaration order, so the winner is the lowest
%% index among the matches that answer the method. When nothing answers,
%% the `405`
%% Allow header is the union of the declared methods, de-duplicated by
%% `maps:merge/2` and sorted so it is deterministic regardless of map
%% order.
-spec select([path_match(), ...], tuple()) ->
    {ok, module(), bindings(), roadrunner_middleware:next(), term(), limits()}
    | {method_not_allowed, [binary()]}.
select(Matches, Entries) ->
    case lowest(Matches, none) of
        {Index, Bindings} -> answer(Index, Bindings, Entries);
        none -> {method_not_allowed, lists:sort(maps:keys(rejected(Matches, #{})))}
    end.

-spec answer(pos_integer(), bindings(), tuple()) ->
    {ok, module(), bindings(), roadrunner_middleware:next(), term(), limits()}.
answer(Index, Bindings, Entries) ->
    {Handler, Pipeline, State, _Methods, Limits} = element(Index, Entries),
    {ok, Handler, Bindings, Pipeline, State, Limits}.

-spec lowest([path_match()], none | {pos_integer(), bindings()}) ->
    none | {pos_integer(), bindings()}.
lowest([{Index, _} = Match | More], none) when is_integer(Index) ->
    lowest(More, Match);
lowest([{Index, _} = Match | More], {Best, _}) when is_integer(Index), Index < Best ->
    lowest(More, Match);
lowest([_ | More], Best) ->
    lowest(More, Best);
lowest([], Best) ->
    Best.

%% Only called when nothing answered, so every match is a `reject`.
-spec rejected([path_match()], #{binary() => true}) -> #{binary() => true}.
rejected([{reject, Methods} | More], Allow) ->
    rejected(More, maps:merge(Allow, Methods));
rejected([], Allow) ->
    Allow.

%% A route with no `methods` allowlist answers every method; otherwise
%% the request method must be a key in the compiled set-map.
-spec method_allowed(binary(), method_lookup()) -> boolean().
method_allowed(_Method, undefined) ->
    true;
method_allowed(Method, MethodsMap) ->
    is_map_key(Method, MethodsMap).

%% The segments of a request path, with its leading `/` or without: split on
%% raw `/`, then percent-decoded, so every spelling of a path (`/%61dmin`, `/admin`)
%% meets the same routes, and what a route captures is what it was matched
%% on. Empty segments are dropped, `//a/` being `[a]`, and so are `.` ones,
%% which name the directory they are in (RFC 3986 §5.2.4). A `..` is kept as
%% it is, for the handler to refuse. `roadrunner_req:path_segments/1` hands
%% them to middlewares, so a check there sees what is matched here.
%%
%% A path of up to 32 bytes is split by a byte walk: request paths are
%% usually that short, and there the walk is 1.3-5x faster than
%% `binary:split/3` (no BIF call, no pattern lookup). Past that, the walk's
%% per-segment cost overtakes the BIF's fixed one, so a longer path takes
%% `binary:split/3`. Only a path with a `%` or a `.` segment in it, which few
%% have, takes the slower way of `decoded_segments/1`.
-doc false.
-spec path_segments(binary()) -> [binary()].
path_segments(Path) when byte_size(Path) =< 32 ->
    short_segments(Path, Path, 0);
path_segments(Path) ->
    case binary:match(Path, persistent_term:get(?SPELLED_CP_KEY)) of
        nomatch -> raw_segments(Path);
        _ -> decoded_segments(Path)
    end.

%% `Start` is where the current segment began, `Len` its length so far.
-spec short_segments(binary(), binary(), non_neg_integer()) -> [binary()].
short_segments(<<$/, Rest/binary>>, _Start, 0) ->
    short_segments(Rest, Rest, 0);
short_segments(<<$/, Rest/binary>>, Start, Len) ->
    <<Segment:Len/binary, _/binary>> = Start,
    [Segment | short_segments(Rest, Rest, 0)];
short_segments(<<$%, _/binary>>, Start, _Len) ->
    decoded_segments(Start);
short_segments(<<$., _/binary>>, Start, 0) ->
    decoded_segments(Start);
short_segments(<<_, Rest/binary>>, Start, Len) ->
    short_segments(Rest, Start, Len + 1);
short_segments(<<>>, _Start, 0) ->
    [];
short_segments(<<>>, Start, _Len) ->
    [Start].

-spec decoded_segments(binary()) -> [binary()].
decoded_segments(Path) ->
    [Segment || Raw <- raw_segments(Path), Segment <- [decode_segment(Raw)], Segment =/= ~"."].

-spec raw_segments(binary()) -> [binary()].
raw_segments(Path) ->
    binary:split(Path, persistent_term:get(?SLASH_CP_KEY), [global, trim_all]).

%% Percent-decode one segment, keeping it raw on a malformed escape (a
%% `%` not followed by two hex digits) rather than failing the match on
%% attacker-controllable input. Decoding does not validate UTF-8, so non-UTF-8
%% escapes pass through as their raw bytes. No `+` -> space: that is a
%% query/form-encoding convention, not a path one (a literal `+` is valid,
%% unencoded path data).
-spec decode_segment(binary()) -> binary().
decode_segment(Segment) ->
    case roadrunner_uri:percent_decode(Segment) of
        {ok, Decoded} -> Decoded;
        {error, badarg} -> Segment
    end.

%% A path in the one spelling `roadrunner_req:path/1` gives: its segments, each
%% byte escaped that a segment cannot hold as it is (RFC 3986 §3.3), and the
%% trailing `/` if it has one. Most paths are sent that way: a walk that finds
%% nothing to change gives back the binary itself. What does not begin with a
%% `/` (`*`) is no path and stays.
-doc false.
-spec one_spelling(binary()) -> binary().
one_spelling(<<$/, Rest/binary>> = Path) ->
    case is_spelled(Rest) of
        true -> Path;
        false -> spell(path_segments(Path), binary:last(Path))
    end;
one_spelling(NoPath) ->
    NoPath.

%% Whether what follows a `/` needs no change: no empty segment, none that is
%% `.`, and only bytes that stand for themselves. A path with an escape is
%% always spelled anew, as few have one.
-spec is_spelled(binary()) -> boolean().
is_spelled(<<$/, _/binary>>) -> false;
is_spelled(<<$., $/, _/binary>>) -> false;
is_spelled(<<$.>>) -> false;
is_spelled(Rest) -> is_spelled_segment(Rest).

-spec is_spelled_segment(binary()) -> boolean().
is_spelled_segment(<<$/, Rest/binary>>) -> is_spelled(Rest);
is_spelled_segment(<<C, Rest/binary>>) when ?IS_PCHAR(C) -> is_spelled_segment(Rest);
is_spelled_segment(Rest) -> Rest =:= <<>>.

-spec spell([binary()], byte()) -> binary().
spell([], _Last) ->
    ~"/";
spell(Segments, $/) ->
    <<<<$/, (spell_segment(S))/binary>> || S <- Segments ++ [<<>>]>>;
spell(Segments, _Last) ->
    <<<<$/, (spell_segment(S))/binary>> || S <- Segments>>.

-spec spell_segment(binary()) -> binary().
spell_segment(Segment) ->
    <<<<(spell_byte(C))/binary>> || <<C>> <= Segment>>.

-spec spell_byte(byte()) -> binary().
spell_byte(C) when ?IS_PCHAR(C) -> <<C>>;
spell_byte(C) -> <<$%, (binary:encode_hex(<<C>>))/binary>>.

%% `-on_load` callback. Compiles the path-segment separator, and what a
%% path that needs decoding holds (`path_segments/1`), once at
%% module load into `persistent_term` so the hot path reads a constant.
-spec init_patterns() -> ok.
init_patterns() ->
    persistent_term:put(?SLASH_CP_KEY, binary:compile_pattern(~"/")),
    persistent_term:put(?SPELLED_CP_KEY, binary:compile_pattern([~"%", ~"./", ~"/."])),
    ok.
