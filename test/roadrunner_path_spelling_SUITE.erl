-module(roadrunner_path_spelling_SUITE).
-moduledoc """
`roadrunner_req:path/1` gives every spelling of a path as one, so a middleware
for the whole listener that compares the start of it guards what the router
serves (issue #761), over each protocol; `roadrunner_req:raw_path/1` gives the
bytes as sent. Also the two examples in the docs of `raw_path/1`, which refuse
or redirect another spelling.
""".

-behaviour(ct_suite).
-behaviour(roadrunner_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2]).
-export([
    a_check_on_the_start_sees_every_spelling/1,
    other_paths_are_not_taken_for_it/1,
    handler_gets_both/1,
    a_start_is_written_as_path_gives_it/1,
    a_start_has_no_slash_at_its_end/1,
    other_spellings_are_refused/1,
    one_spelling_is_served/1
]).
%% Handler and middlewares.
-export([handle/1, guard/3, guard_start/3, guard_segment/3]).
-export([refuse_spellings/3, one_spelling/3]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [{group, Protocol} || Protocol <- [h1, h2c, h3]].

groups() ->
    Cases = [
        a_check_on_the_start_sees_every_spelling,
        other_paths_are_not_taken_for_it,
        handler_gets_both,
        a_start_is_written_as_path_gives_it,
        a_start_has_no_slash_at_its_end,
        other_spellings_are_refused,
        one_spelling_is_served
    ],
    [{Protocol, Cases} || {group, Protocol} <- all()].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(roadrunner),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(Protocol, Config) ->
    Opts = opts(Protocol),
    {ok, _} = roadrunner:start_listener(guarded, Opts#{
        port => 0,
        middlewares => [fun ?MODULE:guard/3],
        routes => [{~"/admin", ?MODULE}, {~"/admin/*rest", ?MODULE}, {~"/*all", ?MODULE}]
    }),
    {ok, _} = roadrunner:start_listener(refuse_spellings, Opts#{
        port => 0,
        middlewares => [fun ?MODULE:refuse_spellings/3],
        routes => [{~"/*all", ?MODULE}]
    }),
    {ok, _} = roadrunner:start_listener(one_spelling, Opts#{
        port => 0,
        middlewares => [fun ?MODULE:one_spelling/3],
        routes => [{~"/*all", ?MODULE}]
    }),
    [{protocol, Protocol} | Config].

end_per_group(_Protocol, _Config) ->
    ok = roadrunner:stop_listener(guarded),
    ok = roadrunner:stop_listener(refuse_spellings),
    ok = roadrunner:stop_listener(one_spelling).

opts(h1) -> #{};
opts(h2c) -> #{protocols => [http2]};
opts(h3) -> #{protocols => [http3], tls => roadrunner_test_certs:server_opts()}.

%% What a request was routed on, and the path in both forms.
handle(Req) ->
    Headers = [{~"x-path", roadrunner_req:path(Req)}, {~"x-raw", roadrunner_req:raw_path(Req)}],
    {{200, Headers, ~"served"}, Req}.

guard(Req, Next, _State) ->
    case roadrunner_req:path(Req) of
        <<"/admin", _/binary>> -> {roadrunner_resp:unauthorized(), Req};
        _ -> Next(Req)
    end.

%% The same for a start of the case's own.
guard_start(Req, Next, Start) ->
    Size = byte_size(Start),
    case roadrunner_req:path(Req) of
        <<Start:Size/binary, _/binary>> -> {roadrunner_resp:unauthorized(), Req};
        _ -> Next(Req)
    end.

guard_segment(Req, Next, Segment) ->
    case roadrunner_req:path_segments(Req) of
        [Segment | _] -> {roadrunner_resp:unauthorized(), Req};
        _ -> Next(Req)
    end.

%% These two as in the docs of `roadrunner_req:raw_path/1`.
refuse_spellings(Req, Next, _State) ->
    Path = roadrunner_req:path(Req),
    case roadrunner_req:raw_path(Req) of
        Path -> Next(Req);
        _ -> {roadrunner_resp:not_found(), Req}
    end.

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

%% --- cases ---

a_check_on_the_start_sees_every_spelling(Config) ->
    [
        ?assertMatch({Path, {401, _}}, {Path, get(Config, guarded, Path)})
     || Path <- [
            ~"/admin",
            ~"/admin/",
            ~"/admin/users",
            ~"/admin?a=b",
            ~"//admin",
            ~"/./admin",
            ~"/%2e/admin",
            ~"/%61dmin",
            ~"/%61%64%6D%69%6e/users",
            ~"///.//%61dmin//users"
        ]
    ].

other_paths_are_not_taken_for_it(Config) ->
    [
        ?assertMatch({Path, {200, _}}, {Path, get(Config, guarded, Path)})
     || Path <- [~"/", ~"/Admin", ~"/%2561dmin", ~"/x/admin", ~"/x/../admin", ~"/%2Fadmin"]
    ].

handler_gets_both(Config) ->
    [
        begin
            {200, Headers} = get(Config, guarded, <<Raw/binary, "?q=%61">>),
            ?assertEqual(
                {Raw, Clean},
                {proplists:get_value(~"x-raw", Headers), proplists:get_value(~"x-path", Headers)}
            )
        end
     || {Raw, Clean} <- [
            {~"/a/b/", ~"/a/b/"},
            {~"//%61/./b", ~"/a/b"},
            {~"/caf%c3%a9", ~"/caf%C3%A9"},
            {~"/img/https://cdn.example/a.png", ~"/img/https:/cdn.example/a.png"}
        ]
    ].

%% Both cases by Zabrane, in pull request #762.
a_start_is_written_as_path_gives_it(Config) ->
    [
        begin
            ?assertEqual(Start, roadrunner_req:path(#{path => Written})),
            ?assertEqual({Written, [200, 200]}, {
                Written, guarded_by(Config, fun ?MODULE:guard_start/3, Written, [Written, Start])
            }),
            ?assertEqual({Start, [401, 401]}, {
                Start, guarded_by(Config, fun ?MODULE:guard_start/3, Start, [Written, Start])
            })
        end
     || {Written, Start} <- [
            {~"/a%2Bb", ~"/a+b"},
            {~"/%7Eroot", ~"/~root"},
            {~"/user%40x", ~"/user@x"},
            {~"/caf%c3%a9", ~"/caf%C3%A9"}
        ]
    ],
    %% These are written as `path/1` gives them already.
    [
        ?assertEqual([401], guarded_by(Config, fun ?MODULE:guard_start/3, Start, [Start]))
     || Start <- [~"/caf%C3%A9", ~"/my%20docs"]
    ].

a_start_has_no_slash_at_its_end(Config) ->
    Paths = [~"/admin", ~"/admin/", ~"/admin/users", ~"/administrator", ~"/other"],
    Guarded = fun(Guard, By) -> guarded_by(Config, Guard, By, Paths) end,
    ?assertEqual([200, 401, 401, 200, 200], Guarded(fun ?MODULE:guard_start/3, ~"/admin/")),
    ?assertEqual([401, 401, 401, 401, 200], Guarded(fun ?MODULE:guard_start/3, ~"/admin")),
    ?assertEqual([401, 401, 401, 200, 200], Guarded(fun ?MODULE:guard_segment/3, ~"admin")).

other_spellings_are_refused(Config) ->
    [
        ?assertMatch({Path, {Status, _}}, {Path, get(Config, refuse_spellings, Path)})
     || {Status, Paths} <- [
            {200, [~"/", ~"/admin", ~"/admin/", ~"/admin?a=//b", ~"/caf%C3%A9", ~"/a%2Fb", ~"/~a"]},
            {404, [~"//", ~"/%61dmin", ~"/./admin", ~"//admin", ~"/a%2Bb", ~"/%7Ea", ~"/caf%c3%a9"]}
        ],
        Path <- Paths
    ].

one_spelling_is_served(Config) ->
    Served = [~"/", ~"/a", ~"/a/", ~"/a/b?c=//d", ~"/caf%C3%A9", ~"/a%2Fb"],
    [?assertMatch({Path, {200, _}}, {Path, get(Config, one_spelling, Path)}) || Path <- Served],
    [
        begin
            {308, Headers} = get(Config, one_spelling, Path),
            ?assertEqual({Path, Location}, {Path, proplists:get_value(~"location", Headers)}),
            %% One redirect is enough.
            ?assertMatch({200, _}, get(Config, one_spelling, Location))
        end
     || {Path, Location} <- [
            {~"/%61", ~"/a"},
            {~"/a//b/?c=%61", ~"/a/b/?c=%61"},
            {~"/caf%c3%a9", ~"/caf%C3%A9"},
            %% Not to another host.
            {~"//evil.example/x", ~"/evil.example/x"},
            {~"/%5cevil.example", ~"/%5Cevil.example"}
        ]
    ],
    [
        ?assertMatch({Path, {404, _}}, {Path, get(Config, one_spelling, Path)})
     || Path <- [~"/a/../b", ~"/a/%2e%2E/b", ~"//a/.%2e"]
    ].

%% --- helpers ---

%% The statuses of `Paths` with `Guard` as the listener's middleware.
guarded_by(Config, Guard, By, Paths) ->
    {ok, _} = roadrunner:start_listener(guarded_by, (opts(?config(protocol, Config)))#{
        port => 0,
        middlewares => [{Guard, By}],
        routes => [{~"/admin/*rest", ?MODULE}, {~"/*all", ?MODULE}]
    }),
    Statuses = [element(1, get(Config, guarded_by, Path)) || Path <- Paths],
    ok = roadrunner:stop_listener(guarded_by),
    Statuses.

get(Config, Listener, Path) ->
    {ok, Conn} = roadrunner_bench_client:open(
        "127.0.0.1", roadrunner_listener:port(Listener), ?config(protocol, Config)
    ),
    {ok, Status, Headers, _Body, Conn1} = roadrunner_bench_client:request(
        Conn, ~"GET", Path, [], ~""
    ),
    _ = roadrunner_bench_client:close(Conn1),
    {Status, Headers}.
