-module(roadrunner_renewed_certificate_SUITE).
-moduledoc """
A certificate that is renewed on disk while the listener runs, as an ACME client does
every two months: new connections get it over every protocol, without a restart.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, suite/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    new_connections_get_it/1,
    connections_that_are_open_go_on/1,
    files_that_do_not_fit_change_nothing/1,
    one_from_the_options_stays/1,
    it_looks_every_two_minutes/1
]).
%% roadrunner_handler, logger handler
-export([handle/1, log/2]).

suite() -> [{timetrap, {seconds, 60}}].

all() ->
    [
        new_connections_get_it,
        connections_that_are_open_go_on,
        files_that_do_not_fit_change_nothing,
        one_from_the_options_stays,
        it_looks_every_two_minutes
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    _ = code:ensure_loaded(roadrunner_quic_test_client),
    Config.

end_per_suite(_Config) -> ok.

init_per_testcase(Case, Config) ->
    Dir = filename:join(?config(priv_dir, Config), Case),
    ok = filelib:ensure_path(Dir),
    [Old, New] = [identity() || _ <- [old, new]],
    ok = replace(Dir, certificate, Old),
    ok = replace(Dir, key, Old),
    Tls =
        case Case of
            one_from_the_options_stays ->
                #{cert := Cert, key := Key} = Old,
                [{cert, Cert}, {key, {'PrivateKeyInfo', Key}}];
            _ ->
                [{certfile, file(Dir, certificate)}, {keyfile, file(Dir, key)}]
        end,
    {ok, _} = roadrunner_listener:start_link(?MODULE, #{
        port => 0, protocols => [http1, http2, http3], tls => Tls, routes => ?MODULE
    }),
    [{dir, Dir}, {old, Old}, {new, New} | Config].

end_per_testcase(_Case, _Config) ->
    _ = erlang:trace(all, false, [all]),
    roadrunner_listener:stop(?MODULE).

new_connections_get_it(Config) ->
    #{cert := Old} = ?config(old, Config),
    #{cert := Renewed} = New = ?config(new, Config),
    ?assertEqual({Old, Old, Old}, served()),
    ok = replace(?config(dir, Config), key, New),
    ok = replace(?config(dir, Config), certificate, New),
    ok = looks(),
    ?assertEqual({Renewed, Renewed, Renewed}, served()),
    %% And the next one after that.
    #{cert := Third} = Next = identity(),
    ok = replace(?config(dir, Config), certificate, Next),
    ok = replace(?config(dir, Config), key, Next),
    ok = looks(),
    ?assertEqual({Third, Third, Third}, served()).

connections_that_are_open_go_on(Config) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, quic_port()),
    ?assertMatch({200, _, ~"hello"}, roadrunner_quic_test_h3:get(Conn, ~"/")),
    #{cert := Renewed} = New = ?config(new, Config),
    ok = replace(?config(dir, Config), key, New),
    ok = replace(?config(dir, Config), certificate, New),
    ok = looks(),
    ?assertEqual(Renewed, served_over(h3)),
    ?assertMatch({200, _, ~"hello"}, roadrunner_quic_test_h3:get(Conn, ~"/")),
    ok = roadrunner_quic_test_h3:close(Conn).

files_that_do_not_fit_change_nothing(Config) ->
    %% The listener looks between the two steps of a renewal, and at a file that is broken or gone.
    %% Each time it says so once, without what the files hold.
    Dir = ?config(dir, Config),
    #{cert := Old} = ?config(old, Config),
    #{cert := Renewed} = New = ?config(new, Config),
    #{level := Level} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, warning),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self()}),
    try
        ok = replace(Dir, certificate, New),
        ok = looks(),
        ok = looks(),
        ?assertEqual(Old, served_over(h3)),
        ?assertEqual([key_of_another_certificate], warnings()),
        ok = file:write_file(file(Dir, certificate), ~"half of it"),
        ok = looks(),
        ?assertEqual(Old, served_over(h3)),
        ?assertMatch([{certfile, _, no_certificate}], warnings()),
        ok = file:delete(file(Dir, certificate)),
        ok = looks(),
        ok = looks(),
        ?assertEqual(Old, served_over(h3)),
        ?assertMatch([{certfile, _, enoent}], warnings()),
        ok = replace(Dir, certificate, New),
        ok = replace(Dir, key, New),
        ok = looks(),
        ?assertEqual(Renewed, served_over(h3)),
        ?assertEqual([], warnings())
    after
        ok = logger:remove_handler(?MODULE),
        ok = logger:set_primary_config(level, Level)
    end.

one_from_the_options_stays(Config) ->
    %% There is no file to look at, so the listener never does.
    #{cert := Old} = ?config(old, Config),
    ?assertEqual({Old, Old, Old}, served()),
    ok = looks(),
    ?assertEqual({Old, Old, Old}, served()).

it_looks_every_two_minutes(Config) ->
    %% From its start on, and again after each look.
    ok = roadrunner_listener:stop(?MODULE),
    1 = erlang:trace_pattern({erlang, send_after, 3}, true, []),
    _ = erlang:trace(new_processes, true, [call]),
    Dir = ?config(dir, Config),
    {ok, Listener} = roadrunner_listener:start_link(?MODULE, #{
        port => 0,
        protocols => [http3],
        tls => [{certfile, file(Dir, certificate)}, {keyfile, file(Dir, key)}],
        routes => ?MODULE
    }),
    ?assertEqual([120_000], timers(Listener)),
    ok = looks(),
    ?assertEqual([120_000], timers(Listener)).

%% In how many milliseconds the listener set out to look, each time so far.
timers(Listener) ->
    Ref = erlang:trace_delivered(Listener),
    receive
        {trace_delivered, Listener, Ref} -> traced(Listener)
    end.

traced(Listener) ->
    receive
        {trace, Listener, call, {erlang, send_after, [Ms, Listener, look_at_certificate]}} ->
            [Ms | traced(Listener)]
    after 0 -> []
    end.

%% =============================================================================
%% The certificate
%% =============================================================================

%% One that signs itself, with its key.
identity() ->
    Key = public_key:generate_key({namedCurve, secp256r1}),
    #{cert := Cert} = public_key:pkix_test_root_cert("renewed", [{key, Key}, {digest, sha256}]),
    #{cert => Cert, key => public_key:der_encode('PrivateKeyInfo', Key)}.

file(Dir, certificate) -> filename:join(Dir, "cert.pem");
file(Dir, key) -> filename:join(Dir, "key.pem").

%% By a new file in its place, as ACME clients do it.
replace(Dir, What, Identity) ->
    Entry =
        case {What, Identity} of
            {certificate, #{cert := Cert}} -> {'Certificate', Cert, not_encrypted};
            {key, #{key := Key}} -> {'PrivateKeyInfo', Key, not_encrypted}
        end,
    New = file(Dir, What) ++ ".new",
    ok = file:write_file(New, public_key:pem_encode([Entry])),
    file:rename(New, file(Dir, What)).

%% The two minutes are over, for `ssl` as well.
looks() ->
    ok = ssl:clear_pem_cache(),
    ?MODULE ! look_at_certificate,
    _ = roadrunner_listener:info(?MODULE),
    ok.

%% =============================================================================
%% The clients
%% =============================================================================

port() -> roadrunner_listener:port(?MODULE).

%% Another free one than that of TCP.
quic_port() -> roadrunner_listener:quic_port(?MODULE).

%% The certificate that a new connection of each protocol gets.
served() ->
    {served_over(~"http/1.1"), served_over(~"h2"), served_over(h3)}.

served_over(h3) ->
    1 = erlang:trace_pattern(
        {roadrunner_quic_test_client, parse_certificate, 1}, [{'_', [], [{return_trace}]}], []
    ),
    _ = erlang:trace(new_processes, true, [call]),
    {ok, Conn} = roadrunner_quic_test_h3:connect({127, 0, 0, 1}, quic_port()),
    _ = erlang:trace(new_processes, false, [call]),
    ok = roadrunner_quic_test_h3:close(Conn),
    receive
        {trace, _, return_from, {roadrunner_quic_test_client, parse_certificate, 1}, [Leaf | _]} ->
            Leaf
    after 5000 -> ct:fail(no_certificate)
    end;
served_over(Alpn) ->
    {ok, Socket} = ssl:connect({127, 0, 0, 1}, port(), [
        {verify, verify_none}, {alpn_advertised_protocols, [Alpn]}
    ]),
    {ok, Alpn} = ssl:negotiated_protocol(Socket),
    {ok, Leaf} = ssl:peercert(Socket),
    ok = ssl:close(Socket),
    Leaf.

handle(Req) -> {{200, [], ~"hello"}, Req}.

%% Why the listener could not use what it found.
log(#{level := warning, msg := {report, #{reason := Reason}}}, #{config := Pid}) ->
    Pid ! {warning, Reason};
log(_Other, _Config) ->
    ok.

warnings() ->
    receive
        {warning, Reason} -> [Reason | warnings()]
    after 0 -> []
    end.
