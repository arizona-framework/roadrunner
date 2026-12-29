-module(roadrunner_conn_after_stop_SUITE).
-moduledoc """
What an HTTP/1.1 or HTTP/2 connection does once its listener has stopped
(`roadrunner_listener:stop/1`), driven by hand-written clients over plain
TCP. A connection the listener can reach (its drain registry, on by
default) is told to wind down as on a drain: an idle HTTP/1.1 one closes,
a loop handler hears it, an HTTP/2 one sends GOAWAY. One it cannot reach
(`graceful_drain => false`) finds the listener's routes and `rate_limit`
gone at its next request, which is refused before any handler runs (`503`
and a close on HTTP/1.1, `REFUSED_STREAM` and a GOAWAY on HTTP/2) instead
of crashing the connection. After a restart under the same name, its own
run's `rate_limit` still refuses its request; without one, a request that
needs the routes goes through the new run's routes, if that run has any,
while one on a single handler keeps being served by it. A listener killed
outright tells none, and its routes stay published until a later start
under its name gets as far as its own routes; a start that fails on an
option, or on a certificate it cannot load, publishes nothing.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([
    suite/0, all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2
]).
-export([
    http1_idle_conn_closes_at_stop/1,
    http1_loop_handler_hears_the_stop/1,
    http1_request_on_gone_routes_gets_503/1,
    http1_upload_on_gone_routes_gets_503/1,
    http1_request_on_gone_rate_limit_gets_503/1,
    http1_restart_routes_old_conns_through_the_new_run/1,
    http1_restart_refuses_old_conns_their_own_rate_limit/1,
    http1_restart_leaves_old_single_handler_conns_on_it/1,
    http1_restart_after_a_kill_takes_its_routes_down/1,
    http1_failed_start_publishes_no_routes/1,
    http2_idle_conn_goes_away_at_stop/1,
    http2_restart_after_a_kill_takes_its_routes_down/1,
    http2_stream_sent_after_stop_is_refused/1,
    http2_stream_on_gone_routes_is_refused/1,
    http2_stream_on_gone_rate_limit_is_refused/1
]).

-define(PREFACE, ~"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        http1_idle_conn_closes_at_stop,
        http1_loop_handler_hears_the_stop,
        http1_request_on_gone_routes_gets_503,
        http1_upload_on_gone_routes_gets_503,
        http1_request_on_gone_rate_limit_gets_503,
        http1_restart_routes_old_conns_through_the_new_run,
        http1_restart_refuses_old_conns_their_own_rate_limit,
        http1_restart_leaves_old_single_handler_conns_on_it,
        http1_restart_after_a_kill_takes_its_routes_down,
        http1_failed_start_publishes_no_routes,
        http2_idle_conn_goes_away_at_stop,
        http2_restart_after_a_kill_takes_its_routes_down,
        http2_stream_sent_after_stop_is_refused,
        http2_stream_on_gone_routes_is_refused,
        http2_stream_on_gone_rate_limit_is_refused
    ].

init_per_suite(Config) ->
    %% Request events reach the case through `telemetry`.
    {ok, _} = roadrunner_test_event_handler:start(),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    %% A listener name of its own: an event of another case's listener, such
    %% as the close of a connection it left open, never stands in for one of
    %% this case's.
    [{listener, listener_name(Case)} | Config].

end_per_testcase(_Case, Config) ->
    Name = ?config(listener, Config),
    case whereis(Name) of
        undefined -> ok;
        _Pid -> roadrunner_listener:stop(Name)
    end.

%% =============================================================================
%% HTTP/1.1
%% =============================================================================

http1_idle_conn_closes_at_stop(Config) ->
    %% A single handler reads nothing of the listener per request, so only
    %% the stop telling the connection ends it: idle, it closes at once.
    Name = ?config(listener, Config),
    Sock = http1_connect(Name, #{routes => roadrunner_keepalive_handler}),
    ?assertMatch({200, _}, http1_get(Sock, ~"/")),
    ok = roadrunner_listener:stop(Name),
    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 5000)).

http1_loop_handler_hears_the_stop(Config) ->
    %% A `{loop, ...}` handler gets `{roadrunner_drain, _}` as the listener
    %% stops. This one ends its response then, which closes the connection
    %% it owns.
    Name = ?config(listener, Config),
    Sock = http1_connect(Name, #{routes => [{~"/loop", roadrunner_drain_handler, #{}}]}),
    ok = gen_tcp:send(Sock, ~"GET /loop HTTP/1.1\r\nhost: x\r\n\r\n"),
    ok = recv_until(Sock, ~"started", <<>>),
    ok = roadrunner_listener:stop(Name),
    ?assertEqual(closed, recv_to_close(Sock)).

http1_request_on_gone_routes_gets_503(Config) ->
    %% No registry, so the connection is not told: its next request finds
    %% the routes gone with the listener.
    Name = ?config(listener, Config),
    Sock = http1_connect(Name, #{
        graceful_drain => false, routes => [{~"/", roadrunner_keepalive_handler}]
    }),
    ?assertMatch({200, _}, http1_get(Sock, ~"/")),
    ok = roadrunner_listener:stop(Name),
    {503, Headers} = http1_get(Sock, ~"/"),
    ?assertEqual({~"connection", ~"close"}, lists:keyfind(~"connection", 1, Headers)),
    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 5000)).

http1_upload_on_gone_routes_gets_503(Config) ->
    %% A request with a body is refused before its body is read, as any
    %% refusal ahead of the read is, and the close lingers over the body.
    Name = ?config(listener, Config),
    Sock = http1_connect(Name, #{
        graceful_drain => false, routes => [{~"/", roadrunner_keepalive_handler}]
    }),
    ?assertMatch({200, _}, http1_get(Sock, ~"/")),
    ok = roadrunner_listener:stop(Name),
    Closed = attach_conn_close(Name, Sock),
    ok = gen_tcp:send(Sock, ~"POST / HTTP/1.1\r\nhost: x\r\ncontent-length: 4\r\n\r\n"),
    ?assertMatch({503, _}, http1_response(Sock, <<>>)),
    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 5000)),
    %% The linger ran to its end with the listener gone: the close is
    %% reported, which a conn crashing in it would never do.
    ok = conn_closed(Closed).

http1_request_on_gone_rate_limit_gets_503(Config) ->
    %% The listener's `rate_limit` buckets live in a table it owns.
    Name = ?config(listener, Config),
    Sock = http1_connect(Name, #{
        graceful_drain => false,
        rate_limit => #{rate => 1000},
        routes => roadrunner_keepalive_handler
    }),
    ?assertMatch({200, _}, http1_get(Sock, ~"/")),
    ok = roadrunner_listener:stop(Name),
    ?assertMatch({503, _}, http1_get(Sock, ~"/")),
    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 5000)).

http1_restart_routes_old_conns_through_the_new_run(Config) ->
    %% Routes and their `rate_limit` store are found by the listener's name:
    %% a connection left from the stopped run goes through the new run's
    %% routes and spends from its buckets, shared with its connections. A
    %% guard for the documented behaviour, which main has too.
    Name = ?config(listener, Config),
    Old = http1_connect(Name, #{
        graceful_drain => false, routes => [{~"/old", roadrunner_keepalive_handler}]
    }),
    ?assertMatch({200, _}, http1_get(Old, ~"/old")),
    ok = roadrunner_listener:stop(Name),
    New = http1_connect(Name, #{
        graceful_drain => false,
        routes => [
            #{
                path => ~"/new",
                handler => roadrunner_keepalive_handler,
                rate_limit => #{rate => 1, burst => 1, period => 3600}
            }
        ]
    }),
    ?assertMatch({200, _}, http1_get(Old, ~"/new")),
    ?assertMatch({429, _}, http1_get(New, ~"/new")),
    ?assertMatch({404, _}, http1_get(Old, ~"/old")).

http1_restart_refuses_old_conns_their_own_rate_limit(Config) ->
    %% The listener's own `rate_limit` is not found by name: a connection
    %% left from the stopped run still checks that run's buckets, gone with
    %% it, and is refused, while the new run serves its own connections.
    Name = ?config(listener, Config),
    Opts = #{
        graceful_drain => false,
        rate_limit => #{rate => 1000},
        routes => roadrunner_keepalive_handler
    },
    Old = http1_connect(Name, Opts),
    ?assertMatch({200, _}, http1_get(Old, ~"/")),
    ok = roadrunner_listener:stop(Name),
    New = http1_connect(Name, Opts),
    ?assertMatch({503, _}, http1_get(Old, ~"/")),
    ?assertEqual({error, closed}, gen_tcp:recv(Old, 0, 5000)),
    ?assertMatch({200, _}, http1_get(New, ~"/")).

http1_restart_leaves_old_single_handler_conns_on_it(Config) ->
    %% A connection keeps the dispatch of its own run: on a single handler,
    %% it goes on being served by it after a restart under the same name,
    %% apart from the new run's routes and their `rate_limit`s. A guard for
    %% the documented behaviour, which main has too.
    Name = ?config(listener, Config),
    Old = http1_connect(Name, #{
        graceful_drain => false, routes => roadrunner_keepalive_handler
    }),
    ?assertMatch({200, _}, http1_get(Old, ~"/")),
    ok = roadrunner_listener:stop(Name),
    New = http1_connect(Name, #{
        graceful_drain => false,
        routes => [
            #{
                path => ~"/new",
                handler => roadrunner_keepalive_handler,
                rate_limit => #{rate => 1, burst => 1, period => 3600}
            }
        ]
    }),
    %% Its own handler answers, and the new run's bucket is still full.
    ?assertMatch({200, _}, http1_get(Old, ~"/new")),
    ?assertMatch({200, _}, http1_get(New, ~"/new")),
    ?assertMatch({429, _}, http1_get(New, ~"/new")).

http1_restart_after_a_kill_takes_its_routes_down(Config) ->
    %% A listener killed outright runs no cleanup and tells no connection,
    %% so its routes, and their bucket store, stay published. A run started
    %% under its name without routes takes them down: a request that needs
    %% them, on a connection of the killed run, is refused as after a stop.
    Name = ?config(listener, Config),
    Old = http1_connect(Name, #{
        routes => [
            #{path => ~"/", handler => roadrunner_keepalive_handler, rate_limit => #{rate => 1000}}
        ]
    }),
    ?assertMatch({200, _}, http1_get(Old, ~"/")),
    ok = kill_listener(Name),
    _Port = start(Name, #{routes => roadrunner_keepalive_handler}),
    ?assertEqual(undefined, persistent_term:get({roadrunner_route_rate_limit, Name}, undefined)),
    {503, Headers} = http1_get(Old, ~"/"),
    ?assertEqual({~"connection", ~"close"}, lists:keyfind(~"connection", 1, Headers)).

http1_failed_start_publishes_no_routes(Config) ->
    %% A start that fails on an option fails before it publishes its routes,
    %% so a connection left from the stopped run still finds them gone. One
    %% case per check that once ran only after the routes were published.
    Name = ?config(listener, Config),
    Routes = [{~"/", roadrunner_keepalive_handler}],
    %% The failed starts exit, linked to this process.
    _ = process_flag(trap_exit, true),
    lists:foreach(
        fun({Bad, Reason}) ->
            Old = http1_connect(Name, #{graceful_drain => false, routes => Routes}),
            ?assertMatch({200, _}, http1_get(Old, ~"/")),
            ok = roadrunner_listener:stop(Name),
            {error, Error} = roadrunner_listener:start_link(
                Name, maps:merge(#{port => 0, graceful_drain => false, routes => Routes}, Bad)
            ),
            ?assertEqual(Reason, reason_of(Error)),
            ?assertMatch({503, _}, http1_get(Old, ~"/")),
            ok = gen_tcp:close(Old)
        end,
        [
            {#{slot_reconciliation => #{interval => 1000}}, listener_opt_conflict},
            {#{kernel_recv_buffer => 0}, {invalid_listener_opt, kernel_recv_buffer, 0}},
            {#{send_timeout => 0}, {invalid_listener_opt, send_timeout, 0}},
            {#{max_unsent_bytes => 0}, {invalid_listener_opt, max_unsent_bytes, 0}},
            {
                #{
                    protocols => [http1, http3],
                    tls => [{certfile, "/nonexistent/cert.pem"}, {keyfile, "/nonexistent/key.pem"}]
                },
                {invalid_listener_opt, tls, {certfile, "/nonexistent/cert.pem", enoent}}
            },
            %% An HTTP/3-only pool on port 0 binds a probe first; an `ip`
            %% the host does not have fails that bind.
            {
                #{
                    protocols => [http3],
                    ip => {192, 0, 2, 1},
                    tls => roadrunner_test_certs:server_opts()
                },
                {listen_failed, eaddrnotavail}
            }
        ]
    ).

%% What a failed start raised, without the parts that vary between runs.
-spec reason_of(term()) -> term().
reason_of({listen_failed, _} = Reason) ->
    Reason;
reason_of({{listener_opt_conflict, slot_reconciliation, _, no_drain_registry}, _Stack}) ->
    listener_opt_conflict;
reason_of({Raised, _Stack}) ->
    Raised.

%% =============================================================================
%% HTTP/2
%% =============================================================================

http2_idle_conn_goes_away_at_stop(Config) ->
    Name = ?config(listener, Config),
    Sock = http2_connect(Name, #{routes => roadrunner_keepalive_handler}),
    {200, Buf} = http2_get(Sock, 1, <<>>),
    Closed = attach_conn_close(Name, Sock),
    ok = roadrunner_listener:stop(Name),
    %% The graceful close of a drain (RFC 9113 §6.8): the GOAWAY, then the
    %% close once the client has answered its PING.
    {{goaway, _Last, no_error, _Debug}, Rest} = http2_until(Sock, fun is_goaway/1, Buf),
    ?assertEqual({error, closed}, http2_until(Sock, fun(_Frame) -> false end, Rest)),
    %% Its linger ran to its end with the listener gone: the close is
    %% reported, which a conn crashing in it would never do.
    ok = conn_closed(Closed).

http2_restart_after_a_kill_takes_its_routes_down(Config) ->
    %% As on HTTP/1.1: once a run without routes starts under the killed
    %% one's name, a stream that needs the routes is refused, safe to retry,
    %% and the connection goes away.
    Name = ?config(listener, Config),
    Sock = http2_connect(Name, #{routes => [{~"/", roadrunner_keepalive_handler}]}),
    {200, Buf} = http2_get(Sock, 1, <<>>),
    ok = kill_listener(Name),
    _Port = start(Name, #{routes => roadrunner_keepalive_handler}),
    ok = http2_send_get(Sock, 3),
    {Reset, Buf1} = http2_until(Sock, fun is_reset/1, Buf),
    ?assertEqual({rst_stream, 3, refused_stream}, Reset),
    ?assertMatch({{goaway, _, no_error, _}, _}, http2_until(Sock, fun is_goaway/1, Buf1)).

http2_stream_sent_after_stop_is_refused(Config) ->
    %% Told of the stop, the connection sends its GOAWAY before it reads the
    %% stream, and still takes the streams the client sends before it reads
    %% that (RFC 9113 §6.8). The routes are gone by the time `stop/1`
    %% returns, so such a stream is refused, safe to retry on another
    %% connection.
    Name = ?config(listener, Config),
    Sock = http2_connect(Name, #{routes => [{~"/", roadrunner_keepalive_handler}]}),
    {200, Buf} = http2_get(Sock, 1, <<>>),
    ok = roadrunner_listener:stop(Name),
    ok = http2_send_get(Sock, 3),
    {First, Rest} = http2_until(
        Sock, fun(Frame) -> is_goaway(Frame) orelse is_reset(Frame) end, Buf
    ),
    ?assertMatch({goaway, _, no_error, _}, First),
    {Reset, _Rest} = http2_until(Sock, fun is_reset/1, Rest),
    ?assertEqual({rst_stream, 3, refused_stream}, Reset).

http2_stream_on_gone_routes_is_refused(Config) ->
    Name = ?config(listener, Config),
    Events = telemetry_test:attach_event_handlers(self(), [
        [roadrunner, request, start], [roadrunner, request, stop]
    ]),
    Sock = http2_connect(Name, #{
        graceful_drain => false, routes => [{~"/", roadrunner_keepalive_handler}]
    }),
    {200, Buf} = http2_get(Sock, 1, <<>>),
    %% The first request's events are in.
    ok = expect_event(Name, Events, start),
    ok = expect_event(Name, Events, stop),
    ok = roadrunner_listener:stop(Name),
    ok = http2_send_get(Sock, 3),
    %% Refused before any processing, so the client may retry it (RFC 9113
    %% §8.7), and the connection goes away.
    {Reset, Buf1} = http2_until(Sock, fun is_reset/1, Buf),
    ?assertEqual({rst_stream, 3, refused_stream}, Reset),
    ?assertMatch({{goaway, _, no_error, _}, _}, http2_until(Sock, fun is_goaway/1, Buf1)),
    %% The worker emits any event before the conn resets the stream on its
    %% exit: the refused request never started.
    receive
        {[roadrunner, request, _] = Event, Events, _, #{listener_name := Name}} ->
            ct:fail({event, Event})
    after 0 -> ok
    end,
    ok = telemetry:detach(Events).

http2_stream_on_gone_rate_limit_is_refused(Config) ->
    Name = ?config(listener, Config),
    Sock = http2_connect(Name, #{
        graceful_drain => false,
        rate_limit => #{rate => 1000},
        routes => roadrunner_keepalive_handler
    }),
    {200, Buf} = http2_get(Sock, 1, <<>>),
    ok = roadrunner_listener:stop(Name),
    ok = http2_send_get(Sock, 3),
    {Reset, Buf1} = http2_until(Sock, fun is_reset/1, Buf),
    ?assertEqual({rst_stream, 3, refused_stream}, Reset),
    ?assertMatch({{goaway, _, no_error, _}, _}, http2_until(Sock, fun is_goaway/1, Buf1)).

%% =============================================================================
%% Helpers
%% =============================================================================

-spec listener_name(atom()) -> atom().
listener_name(Case) ->
    list_to_atom("rr_after_stop_" ++ atom_to_list(Case)).

-spec start(atom(), roadrunner_listener:opts()) -> inet:port_number().
start(Name, Opts) ->
    {ok, _} = roadrunner_listener:start_link(Name, Opts#{port => 0}),
    roadrunner_listener:port(Name).

%% Kill the listener outright, as `exit(Pid, kill)` does: no cleanup runs.
%% Unlinked first, so the kill does not reach this process.
-spec kill_listener(atom()) -> ok.
kill_listener(Name) ->
    Listener = whereis(Name),
    true = unlink(Listener),
    Mon = monitor(process, Listener),
    true = exit(Listener, kill),
    receive
        {'DOWN', Mon, process, Listener, killed} -> ok
    end.

-spec http1_connect(atom(), roadrunner_listener:opts()) -> gen_tcp:socket().
http1_connect(Name, Opts) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, start(Name, Opts), [binary, {active, false}]),
    Sock.

%% Send a GET for `Path` and read its response.
-spec http1_get(gen_tcp:socket(), binary()) -> {pos_integer(), [{binary(), binary()}]} | closed.
http1_get(Sock, Path) ->
    ok = gen_tcp:send(Sock, [~"GET ", Path, ~" HTTP/1.1\r\nhost: x\r\n\r\n"]),
    http1_response(Sock, <<>>).

%% The status and headers (names lowercased) of the next response, its body
%% read and dropped, or `closed` when the connection closes before one.
-spec http1_response(gen_tcp:socket(), binary()) ->
    {pos_integer(), [{binary(), binary()}]} | closed.
http1_response(Sock, Buf) ->
    case binary:split(Buf, ~"\r\n\r\n") of
        [Head, Rest] ->
            [<<"HTTP/1.1 ", Code:3/binary, _/binary>> | Lines] = binary:split(Head, ~"\r\n", [
                global
            ]),
            Headers = [
                {roadrunner_bin:ascii_lowercase(Name), Value}
             || Line <- Lines, [Name, Value] <- [binary:split(Line, ~": ")]
            ],
            {_, Length} = lists:keyfind(~"content-length", 1, Headers),
            ok = http1_skip(Sock, binary_to_integer(Length) - byte_size(Rest)),
            {binary_to_integer(Code), Headers};
        [_Partial] ->
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, Data} -> http1_response(Sock, <<Buf/binary, Data/binary>>);
                {error, closed} -> closed
            end
    end.

%% Read until `Pattern` has arrived.
-spec recv_until(gen_tcp:socket(), binary(), binary()) -> ok.
recv_until(Sock, Pattern, Buf) ->
    case binary:match(Buf, Pattern) of
        nomatch ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            recv_until(Sock, Pattern, <<Buf/binary, Data/binary>>);
        _Found ->
            ok
    end.

%% Read until the connection closes (`closed`) or goes quiet (`timeout`).
-spec recv_to_close(gen_tcp:socket()) -> closed | timeout.
recv_to_close(Sock) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, _Data} -> recv_to_close(Sock);
        {error, Reason} -> Reason
    end.

-spec http1_skip(gen_tcp:socket(), integer()) -> ok.
http1_skip(_Sock, Left) when Left =< 0 ->
    ok;
http1_skip(Sock, Left) ->
    {ok, _} = gen_tcp:recv(Sock, Left, 5000),
    ok.

-spec http2_connect(atom(), roadrunner_listener:opts()) -> gen_tcp:socket().
http2_connect(Name, Opts) ->
    Port = start(Name, Opts#{protocols => [http2]}),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Sock, [?PREFACE, roadrunner_http2_frame:encode({settings, 0, []})]),
    Sock.

%% GET `/` on `StreamId` and wait for its response's status, returning it
%% with the bytes read past its HEADERS.
-spec http2_get(gen_tcp:socket(), pos_integer(), binary()) -> {pos_integer(), binary()}.
http2_get(Sock, StreamId, Buf) ->
    ok = http2_send_get(Sock, StreamId),
    {{headers, StreamId, _Flags, _Priority, Block}, Rest} = http2_until(
        Sock, fun(Frame) -> element(1, Frame) =:= headers end, Buf
    ),
    %% The first response: the server's HPACK table is still empty.
    {ok, Fields, _Decoder} = roadrunner_http2_hpack:decode(
        iolist_to_binary(Block), roadrunner_http2_hpack:new_decoder(4096)
    ),
    {_, Status} = lists:keyfind(~":status", 1, Fields),
    {binary_to_integer(Status), Rest}.

-spec http2_send_get(gen_tcp:socket(), pos_integer()) -> ok.
http2_send_get(Sock, StreamId) ->
    %% A fresh encoder each time: its blocks index no dynamic entry, so they
    %% decode whatever the server's table holds.
    {Block, _Encoder} = roadrunner_http2_hpack:encode(
        [{~":method", ~"GET"}, {~":scheme", ~"http"}, {~":authority", ~"x"}, {~":path", ~"/"}],
        roadrunner_http2_hpack:new_encoder(4096)
    ),
    gen_tcp:send(Sock, roadrunner_http2_frame:encode({headers, StreamId, 16#05, undefined, Block})).

%% Read frames until `Match` accepts one, acknowledging SETTINGS and
%% answering PINGs on the way: that frame and the bytes after it, or the
%% socket's error when it ends first.
-spec http2_until(gen_tcp:socket(), fun((tuple()) -> boolean()), binary()) ->
    {tuple(), binary()} | {error, term()}.
http2_until(Sock, Match, Buf) ->
    case roadrunner_http2_frame:parse(Buf, 16384) of
        {ok, Frame, Rest} ->
            case Match(Frame) of
                true ->
                    {Frame, Rest};
                false ->
                    ok = http2_answer(Sock, Frame),
                    http2_until(Sock, Match, Rest)
            end;
        {more, _} ->
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, Data} -> http2_until(Sock, Match, <<Buf/binary, Data/binary>>);
                {error, _} = Error -> Error
            end
    end.

-spec http2_answer(gen_tcp:socket(), tuple()) -> ok.
http2_answer(Sock, {settings, 0, _Params}) ->
    gen_tcp:send(Sock, roadrunner_http2_frame:encode({settings, 1, []}));
http2_answer(Sock, {ping, 0, Opaque}) ->
    gen_tcp:send(Sock, roadrunner_http2_frame:encode({ping, 1, Opaque}));
http2_answer(_Sock, _Frame) ->
    ok.

%% Hear the `listener_conn_close` event of the connection behind `Sock`,
%% known by its listener's name and its client port: the close of another
%% connection, of this case's listener or of another's, cannot stand in for
%% it.
-spec attach_conn_close(atom(), gen_tcp:socket()) -> reference().
attach_conn_close(Name, Sock) ->
    {ok, {_Address, Port}} = inet:sockname(Sock),
    Self = self(),
    Ref = make_ref(),
    ok = telemetry:attach(
        Ref,
        [roadrunner, listener, conn_close],
        fun
            (_Event, _Measurements, #{listener_name := Listener, peer := {_, Peer}}, _Config) when
                Listener =:= Name, Peer =:= Port
            ->
                Self ! {conn_closed, Ref};
            (_Event, _Measurements, _OtherConn, _Config) ->
                ok
        end,
        undefined
    ),
    Ref.

-spec conn_closed(reference()) -> ok.
conn_closed(Ref) ->
    receive
        {conn_closed, Ref} -> telemetry:detach(Ref)
    after 5000 -> ct:fail(conn_not_closed)
    end.

%% Wait for the request event `Kind` (`start` or `stop`).
-spec expect_event(atom(), reference(), start | stop) -> ok.
expect_event(Name, Events, Kind) ->
    receive
        {[roadrunner, request, Kind], Events, _, #{listener_name := Name}} -> ok
    after 5000 -> ct:fail({no_event, Kind})
    end.

-spec is_goaway(tuple()) -> boolean().
is_goaway(Frame) -> element(1, Frame) =:= goaway.

-spec is_reset(tuple()) -> boolean().
is_reset(Frame) -> element(1, Frame) =:= rst_stream.
