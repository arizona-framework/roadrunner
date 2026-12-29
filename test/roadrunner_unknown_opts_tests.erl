-module(roadrunner_unknown_opts_tests).
-moduledoc "Unit tests for the options a listener does not know, and the hints to them.".

-include_lib("eunit/include/eunit.hrl").

%% The lists in the module are those of the types: an option that is added to a
%% type and not there would be told to be unknown.
known_test_() ->
    Opts = type(roadrunner_listener, opts),
    Route = [Map || Map <- maps_in(type(roadrunner_router, route)), is_map_key(path, Map)],
    Expected = #{
        listener => Opts,
        http1 => type(roadrunner_listener, http1_opts),
        http2 => type(roadrunner_listener, http2_opts),
        http3 => type(roadrunner_listener, http3_opts),
        ws => type(roadrunner_listener, ws_opts),
        log => the_map(maps:get(log, Opts)),
        rate_limit => the_map(maps:get(rate_limit, Opts)),
        real_ip => the_map(maps:get(real_ip, Opts)),
        handler_spawn => the_map(maps:get(handler_spawn, Opts)),
        slot_reconciliation => the_map(maps:get(slot_reconciliation, Opts)),
        route => hd(Route),
        handler => the_map(maps:get(routes, Opts)),
        cors => type(roadrunner_cors, config)
    },
    [
        {
            atom_to_list(Level),
            ?_assertEqual(
                lists:sort(maps:keys(Map)), lists:sort(roadrunner_unknown_opts:known(Level))
            )
        }
     || Level := Map <- Expected
    ] ++
        [
            ?_assertEqual(
                [[max], [max_queued, timeout], [retry_after]],
                lists:sort([
                    lists:sort(maps:keys(Map))
                 || Key <- [handler_spawn, overload_mode],
                    Map <- maps_in(maps:get(Key, Opts)),
                    not is_map_key(opts, Map)
                ])
            ),
            ?_assertEqual(
                [[max_queued, timeout], [retry_after]],
                [lists:sort(roadrunner_unknown_opts:known(Level)) || Level <- [queue, shed]]
            )
        ].

%% A map type as its keys and their types.
type(Module, Name) ->
    File = filename:join([code:lib_dir(roadrunner), "ebin", atom_to_list(Module) ++ ".beam"]),
    {ok, {Module, [{abstract_code, {_, Forms}}]}} = beam_lib:chunks(File, [abstract_code]),
    [Type] = [Type || {attribute, _, type, {N, Type, []}} <- Forms, N =:= Name],
    case Type of
        {type, _, map, Fields} -> fields(Fields);
        _ -> Type
    end.

fields(Fields) ->
    #{Key => Type || {type, _, _, [{atom, _, Key}, Type]} <- Fields}.

the_map(Type) ->
    hd(maps_in(Type)).

maps_in({type, _, map, Fields}) when is_list(Fields) ->
    Map = fields(Fields),
    [Map | lists:append([maps_in(Type) || _ := Type <- Map])];
maps_in({type, _, _, Types}) when is_list(Types) ->
    lists:append([maps_in(Type) || Type <- Types]);
maps_in(_Type) ->
    [].

%% What is right is not told, in whatever form it is written.
nothing_unknown_test_() ->
    Route = #{path => ~"/", handler => h, overload_mode => {queue, #{max_queued => 1}}},
    [
        ?_assertEqual({0, []}, roadrunner_unknown_opts:find(Opts#{port => 0}))
     || Opts <- [
            #{routes => h},
            #{routes => {h, #{any => state}}},
            #{routes => #{handler => h, state => #{any => state}}},
            #{routes => [{~"/", h}, {~"/a", h, #{any => state}}, Route]},
            #{
                routes => h,
                handler_spawn => #{opts => [], heap_floor => #{max => 1}},
                slot_reconciliation => #{interval => 1},
                overload_mode => {shed, #{retry_after => 1}},
                middlewares => [
                    roadrunner_compress,
                    {roadrunner_etag, #{}},
                    {roadrunner_cors, #{origins => any}},
                    {somebodys, #{any => config}},
                    fun(Req, Next, _) -> Next(Req) end
                ]
            },
            #{
                routes => h,
                handler_spawn => #{heap_floor => false},
                slot_reconciliation => disabled,
                overload_mode => refuse
            }
        ]
    ].

unknown_test_() ->
    [
        {
            lists:flatten(io_lib:format("~0p", [Opts])),
            ?_assertEqual({length(Expected), Expected}, roadrunner_unknown_opts:find(Opts))
        }
     || {Opts, Expected} <- [
            {#{send_stall_timeout => 1}, [
                {listener, send_stall_timeout,
                    "belongs into {http2, #{...}} in protocols or {http3, #{...}} in protocols"}
            ]},
            {#{max_client => 1}, [{listener, max_client, "did you mean max_clients?"}]},
            {#{prot => 1}, [{listener, prot, "did you mean port?"}]},
            {#{certfile => "x"}, [{listener, certfile, "belongs into tls => [...]"}]},
            {#{no_such => 1}, [{listener, no_such, "unknown"}]},
            {#{~"a key" => 1}, [{listener, redacted, "the name of an option is an atom"}]},
            {#{handler_spawn => #{optz => 1}}, [{handler_spawn, optz, "unknown"}]},
            %% Names of other servers.
            {#{max_connections => 1}, [{listener, max_connections, "did you mean max_clients?"}]},
            {#{max_keepalive => 1}, [
                {listener, max_keepalive, "did you mean max_keep_alive_requests?"}
            ]},
            {#{idle_timeout => 1}, [
                {listener, idle_timeout,
                    "did you mean keep_alive_timeout? For WebSocket it belongs into ws => #{...}"}
            ]},
            {#{compress => true}, [
                {listener, compress,
                    "for gzip put roadrunner_compress into middlewares; "
                    "for WebSocket it belongs into ws => #{...}"}
            ]},
            {#{routes => [#{path => ~"/a", handler => h, no_such => 1}]}, [
                {{route, ~"/a"}, no_such, "unknown"}
            ]},
            {#{routes => [#{path => ~"/a", handler => h, max_client => 1}]}, [
                {
                    {route, ~"/a"},
                    max_client,
                    "did you mean max_clients? It belongs into the listener's options"
                }
            ]},
            {#{slot_reconciliation => #{interval => 1, intervall => 1}}, [
                {slot_reconciliation, intervall, "did you mean interval?"}
            ]},
            {#{overload_mode => {queue, #{retry_after => 1}}}, [
                {overload_mode, retry_after, "belongs into overload_mode => {shed, #{...}}"}
            ]},
            {
                #{
                    middlewares => [
                        {roadrunner_cors, #{origins => any, credential => true}},
                        {roadrunner_compress, #{level => 9}},
                        {roadrunner_etag, #{weak => true}}
                    ]
                },
                [
                    {roadrunner_cors, credential, "did you mean credentials?"},
                    {roadrunner_compress, level, "it takes no config"},
                    {roadrunner_etag, weak, "it takes no config"}
                ]
            },
            {
                #{
                    routes => #{
                        handler => h,
                        methods => [],
                        middlewares => [{roadrunner_etag, #{weak => true}}]
                    }
                },
                [
                    {routes, methods,
                        "belongs into the map of a route or {roadrunner_cors, #{...}} in middlewares"},
                    {roadrunner_etag, weak, "it takes no config"}
                ]
            },
            {
                #{
                    routes => [
                        {~"/", h},
                        #{
                            path => ~"/a",
                            handler => h,
                            max_clients => 1,
                            overload_mode => {shed, #{retry => 1}}
                        }
                    ]
                },
                [
                    {{route, ~"/a"}, max_clients, "belongs into the listener's options"},
                    {{route, ~"/a"}, retry, "unknown"}
                ]
            }
        ]
    ].

%% Of many, those with a hint come first.
order_test() ->
    Names = [list_to_atom("name" ++ integer_to_list(N)) || N <- lists:seq(1, 50)],
    {51, Told} = roadrunner_unknown_opts:find(
        maps:merge(#{zmax_clients => 1}, maps:from_keys(Names, 1))
    ),
    ?assertEqual(20, length(Told)),
    ?assertEqual({listener, zmax_clients, "did you mean max_clients?"}, hd(Told)).
