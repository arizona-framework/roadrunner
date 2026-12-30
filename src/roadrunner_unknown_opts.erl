-module(roadrunner_unknown_opts).
-moduledoc false.

%% Options that a listener does not know, which it would ignore without a word:
%% whoever sets a limit under a wrong name, or in the wrong place, believes to
%% be protected. Each is found with where it stands and a hint. Only names are
%% told, never a value, which can be a password or a key.
%%
%% Most maps inside the options are checked, and refused, where they are read:
%% `log`, `ws`, `rate_limit`, `real_ip` and those in `protocols`. This has the
%% others. It runs at the start and when routes are reloaded. At the start the
%% routes and middlewares have not been checked yet: what is wrong with them is
%% left to those that do.

-export([find/1, in_routes/1]).
-export([known/1]).

-export_type([found/0, told/0]).

%% Where it stands (`listener`, the option it is in, a route's path or a
%% middleware), its name and a hint.
-type found() :: {place(), Name :: atom(), Hint :: string()}.
-type place() :: listener | atom() | {route, binary()}.
%% How many there are, and the first of them, those with a hint before others.
-type told() :: {non_neg_integer(), [found()]}.

-type level() ::
    listener
    | http1
    | http2
    | http3
    | ws
    | log
    | rate_limit
    | real_ip
    | handler_spawn
    | slot_reconciliation
    | queue
    | shed
    | route
    | handler
    | cors
    | no_config
    | tls.

%% One that is not known, before it has its hint.
-type unknown() :: {place(), level(), Name :: term()}.

%% How alike two names have to be for a "did you mean", from 0.0 to 1.0.
-define(ALIKE, 0.88).
%% How many are told, and out of how many those are taken: thousands of routes can
%% each have one, and a hint takes some time to find.
-define(MAX_TOLD, 20).
-define(MAX_LOOKED_AT, 200).

-spec find(map()) -> told().
find(Opts) ->
    told([
        unknown(listener, listener, Opts),
        in_handler_spawn(Opts),
        in_reconciliation(Opts),
        in_overload_mode(overload_mode, Opts),
        in_middlewares(Opts),
        routes(maps:get(routes, Opts, []))
    ]).

-spec in_routes(term()) -> told().
in_routes(Routes) ->
    told([routes(Routes)]).

-spec told([[unknown()]]) -> told().
told(Unknown0) ->
    Unknown = lists:append(Unknown0),
    Found = [
        {Place, shown(Name), hint(Name, Level)}
     || {Place, Level, Name} <- lists:sublist(Unknown, ?MAX_LOOKED_AT)
    ],
    {Hinted, Others} = lists:partition(fun({_, _, Hint}) -> Hint =/= "unknown" end, Found),
    {length(Unknown), lists:sublist(Hinted ++ Others, ?MAX_TOLD)}.

-spec routes(term()) -> [unknown()].
routes(Routes) when length(Routes) >= 0 ->
    lists:append([in_route(Route) || #{} = Route <- Routes]);
routes(#{} = Handler) ->
    unknown(routes, handler, Handler) ++ in_middlewares(Handler);
routes(_Handler) ->
    [].

-spec in_route(map()) -> [unknown()].
in_route(#{path := Path} = Route) when is_binary(Path) ->
    Place = {route, Path},
    lists:append([
        unknown(Place, route, Route), in_overload_mode(Place, Route), in_middlewares(Route)
    ]);
in_route(#{}) ->
    [].

-spec in_handler_spawn(map()) -> [unknown()].
in_handler_spawn(#{handler_spawn := Spawn}) ->
    unknown(handler_spawn, handler_spawn, Spawn);
in_handler_spawn(#{}) ->
    [].

-spec in_reconciliation(map()) -> [unknown()].
in_reconciliation(#{slot_reconciliation := #{} = Reconciliation}) ->
    unknown(slot_reconciliation, slot_reconciliation, Reconciliation);
in_reconciliation(#{}) ->
    [].

-spec in_overload_mode(place(), map()) -> [unknown()].
in_overload_mode(Place, #{overload_mode := {Mode, #{} = Config}}) when
    Mode =:= queue; Mode =:= shed
->
    unknown(Place, Mode, Config);
in_overload_mode(_Place, #{}) ->
    [].

%% Only our own ones: what others take is theirs to check.
-spec in_middlewares(map()) -> [unknown()].
in_middlewares(#{middlewares := Middlewares}) when length(Middlewares) >= 0 ->
    lists:append([
        in_middleware(Middleware, Config)
     || {Middleware, #{} = Config} <- Middlewares
    ]);
in_middlewares(#{}) ->
    [].

-spec in_middleware(term(), map()) -> [unknown()].
in_middleware(roadrunner_cors, Config) ->
    unknown(roadrunner_cors, cors, Config);
in_middleware(Middleware, Config) when
    Middleware =:= roadrunner_compress; Middleware =:= roadrunner_etag
->
    unknown(Middleware, no_config, Config);
in_middleware(_Middleware, _Config) ->
    [].

-spec unknown(place(), level(), map()) -> [unknown()].
unknown(Place, Level, Config) ->
    [{Place, Level, Name} || Name <- maps:keys(maps:without(known(Level), Config))].

%% A name that is no atom can be anything.
-spec shown(term()) -> atom().
shown(Name) when is_atom(Name) -> Name;
shown(_Name) -> redacted.

-spec hint(term(), level()) -> string().
hint(_Name, no_config) ->
    "it takes no config";
%% Names of other servers, where another place or a likeness would lead astray.
hint(compress, listener) ->
    "for gzip put roadrunner_compress into middlewares; for WebSocket it belongs into ws => #{...}";
hint(idle_timeout, listener) ->
    "did you mean keep_alive_timeout? For WebSocket it belongs into ws => #{...}";
hint(max_connections, listener) ->
    "did you mean max_clients?";
hint(max_keepalive, listener) ->
    "did you mean max_keep_alive_requests?";
hint(Name, Level) when is_atom(Name) ->
    case [Text || {Other, Text} <- levels(), Other =/= Level, lists:member(Name, known(Other))] of
        [] -> alike(atom_to_list(Name), Level);
        Texts -> "belongs into " ++ lists:append(lists:join(" or ", Texts))
    end;
hint(_Name, _Level) ->
    "the name of an option is an atom".

-spec alike(string(), level()) -> string().
alike(Name, Level) ->
    case nearest(Name, known(Level)) of
        {Likeness, Option} when Likeness >= ?ALIKE ->
            "did you mean " ++ atom_to_list(Option) ++ "?";
        _ when Level =:= route ->
            alike_of_listener(Name);
        _ ->
            "unknown"
    end.

%% A limit of the listener's that was meant for one route.
-spec alike_of_listener(string()) -> string().
alike_of_listener(Name) ->
    case nearest(Name, known(listener)) of
        {Likeness, Option} when Likeness >= ?ALIKE ->
            "did you mean " ++ atom_to_list(Option) ++ "? It belongs into the listener's options";
        _ ->
            "unknown"
    end.

-spec nearest(string(), [atom()]) -> {float(), atom()}.
nearest(Name, Known) ->
    lists:max([{string:jaro_similarity(Name, atom_to_list(Option)), Option} || Option <- Known]).

%% How each place is written, for the hint.
-spec levels() -> [{level(), string()}].
levels() ->
    [
        {listener, "the listener's options"},
        {http1, "{http1, #{...}} in protocols"},
        {http2, "{http2, #{...}} in protocols"},
        {http3, "{http3, #{...}} in protocols"},
        {ws, "ws => #{...}"},
        {log, "log => #{...}"},
        {rate_limit, "rate_limit => #{...}"},
        {real_ip, "real_ip => #{...}"},
        {handler_spawn, "handler_spawn => #{...}"},
        {slot_reconciliation, "slot_reconciliation => #{...}"},
        {queue, "overload_mode => {queue, #{...}}"},
        {shed, "overload_mode => {shed, #{...}}"},
        {route, "the map of a route"},
        {cors, "{roadrunner_cors, #{...}} in middlewares"},
        {tls, "tls => [...]"}
    ].

%% The options of each place. The tests compare them with the types.
-spec known(level()) -> [atom()].
known(listener) ->
    [
        port,
        routes,
        middlewares,
        max_content_length,
        ws,
        request_timeout,
        tls_handshake_timeout,
        keep_alive_timeout,
        num_acceptors,
        num_listen_sockets,
        reuseport,
        accept_priority,
        max_keep_alive_requests,
        max_clients,
        max_concurrent_requests,
        max_lingering,
        overload_mode,
        socket_backlog,
        send_timeout,
        max_unsent_bytes,
        ip,
        ipv6_v6only,
        recv_buffer,
        idle_recv_buffer,
        kernel_recv_buffer,
        min_bytes_per_second,
        body_buffering,
        slot_reconciliation,
        graceful_drain,
        log,
        proxy_protocol,
        real_ip,
        rate_limit,
        hibernate_after,
        handler_spawn,
        protocols,
        tls
    ];
known(http1) ->
    [
        max_request_line,
        max_header_line,
        max_header_block,
        max_header_count,
        linger_timeout,
        active
    ];
known(http2) ->
    [
        conn_window,
        stream_window,
        window_refill_threshold,
        max_concurrent_streams,
        max_header_block,
        max_header_list_size,
        active,
        ping_policy,
        control_frame_policy,
        send_stall_timeout,
        linger_timeout,
        connection_age
    ];
known(http3) ->
    [
        listeners,
        max_header_block,
        max_streams_bidi,
        max_field_section_size,
        qpack_max_table_capacity,
        qpack_blocked_streams,
        send_stall_timeout,
        secret
    ];
known(ws) ->
    [
        max_frame_size,
        max_message_size,
        max_unfinished_bytes,
        recv_buffer,
        hibernate_after,
        compress,
        idle_timeout,
        active,
        heap_floor
    ];
known(log) ->
    [query, redact, max_crash_size];
known(rate_limit) ->
    [rate, period, burst, sweep_interval];
known(real_ip) ->
    [trusted_proxies, trusted_hops, header];
known(handler_spawn) ->
    [opts, heap_floor];
known(slot_reconciliation) ->
    [interval];
known(queue) ->
    [max_queued, timeout];
known(shed) ->
    [retry_after];
known(route) ->
    [
        path,
        handler,
        state,
        middlewares,
        methods,
        max_content_length,
        rate_limit,
        max_concurrent_requests,
        overload_mode,
        fresh_process
    ];
known(handler) ->
    [handler, state, middlewares, fresh_process];
known(no_config) ->
    [];
known(cors) ->
    [origins, methods, headers, expose, credentials, max_age];
known(tls) ->
    %% Those that are most often set, not all.
    [
        certs_keys,
        cert,
        certfile,
        key,
        keyfile,
        password,
        cacerts,
        cacertfile,
        verify,
        verify_fun,
        fail_if_no_peer_cert,
        depth,
        versions,
        ciphers,
        dh,
        dhfile,
        sni_fun,
        sni_hosts,
        alpn_preferred_protocols
    ].
