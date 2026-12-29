-module(roadrunner_unknown_method_SUITE).
-moduledoc """
What a request gets whose path has a route that does not take its method (RFC
9110 §9.1), over each protocol: `405` with `Allow` for a method the server
knows, `501` for one that none of its routes answers.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2]).
-export([
    known_method_is_405/1,
    unknown_method_is_501/1,
    unknown_path_is_404/1,
    grpc_route/1,
    route_for_every_method/1
]).
%% Handler callback.
-export([handle/1]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [{group, Protocol} || Protocol <- [h1, h2c, h3]].

groups() ->
    Cases = [
        known_method_is_405,
        unknown_method_is_501,
        unknown_path_is_404,
        grpc_route,
        route_for_every_method
    ],
    [{Protocol, Cases} || {group, Protocol} <- all()].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(Protocol, Config) ->
    Routes = [
        #{path => ~"/", handler => ?MODULE, methods => [~"GET", ~"POST"]},
        #{path => ~"/dav", handler => ?MODULE, methods => [~"PROPFIND"]}
        | roadrunner_grpc:routes(#{services => [roadrunner_grpc_test_service], health => true})
    ],
    {ok, _} = roadrunner:start_listener(limited, (opts(Protocol))#{port => 0, routes => Routes}),
    {ok, _} = roadrunner:start_listener(every, (opts(Protocol))#{
        port => 0, routes => [{~"/any", ?MODULE} | Routes]
    }),
    [{protocol, Protocol} | Config].

end_per_group(_Protocol, _Config) ->
    ok = roadrunner:stop_listener(limited),
    ok = roadrunner:stop_listener(every).

opts(h1) -> #{};
opts(h2c) -> #{protocols => [http2]};
opts(h3) -> #{protocols => [http3], tls => roadrunner_test_certs:server_opts()}.

handle(Req) ->
    {roadrunner_resp:text(200, roadrunner_req:method(Req)), Req}.

%% --- cases ---

known_method_is_405(Config) ->
    [
        ?assertEqual({Method, {405, ~"GET, POST"}}, {Method, ask(Config, limited, Method, ~"/")})
     || Method <- [~"PUT", ~"DELETE", ~"PATCH", ~"OPTIONS", ~"TRACE"]
    ],
    %% No standard one, but another route takes it.
    ?assertEqual({405, ~"GET, POST"}, ask(Config, limited, ~"PROPFIND", ~"/")),
    ?assertEqual({200, undefined}, ask(Config, limited, ~"PROPFIND", ~"/dav")),
    ?assertEqual({405, ~"PROPFIND"}, ask(Config, limited, ~"GET", ~"/dav")).

unknown_method_is_501(Config) ->
    [
        ?assertEqual({Method, {501, undefined}}, {Method, ask(Config, limited, Method, Path)})
     || Method <- [~"FOOBAR", ~"MKCOL"], Path <- [~"/", ~"/dav"]
    ].

%% Nothing is there for any method, which is what a client has to know first.
unknown_path_is_404(Config) ->
    [
        ?assertEqual({Method, {404, undefined}}, {Method, ask(Config, limited, Method, ~"/none")})
     || Method <- [~"GET", ~"PUT", ~"FOOBAR"]
    ].

grpc_route(Config) ->
    Path = ~"/grpc.health.v1.Health/Check",
    ?assertEqual({405, ~"POST"}, ask(Config, limited, ~"GET", Path)),
    ?assertEqual({501, undefined}, ask(Config, limited, ~"FOOBAR", Path)).

%% One route without `methods` answers every method, so the server knows them all.
route_for_every_method(Config) ->
    ?assertEqual({200, undefined}, ask(Config, every, ~"FOOBAR", ~"/any")),
    ?assertEqual({405, ~"GET, POST"}, ask(Config, every, ~"FOOBAR", ~"/")).

%% --- helpers ---

ask(Config, Listener, Method, Path) ->
    {ok, Conn} = roadrunner_bench_client:open(
        "127.0.0.1", roadrunner_listener:port(Listener), ?config(protocol, Config)
    ),
    {ok, Status, Headers, _Body, Conn1} = roadrunner_bench_client:request(
        Conn, Method, Path, [], ~""
    ),
    _ = roadrunner_bench_client:close(Conn1),
    {Status, proplists:get_value(~"allow", Headers)}.
