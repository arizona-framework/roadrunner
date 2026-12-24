-module(roadrunner_ws_unfinished_SUITE).
-moduledoc """
The listener's budget for the bytes its WebSocket sessions hold in
unfinished messages (`ws.max_unfinished_bytes`): every fragment that
leaves its message unfinished takes from it, a message gives it all back
when it ends or its session ends, however the session ends, and a
fragment the budget cannot hold closes its session: with 1013 when other
messages fill the budget, with 1009 when its message alone would hold
more than all of it. A message in a single frame never touches it, nor
does one whose final fragment is read with its first.

Each case reads the budget through `roadrunner_listener:info/1` at points
where the sessions are settled: a session has taken every fragment sent
before a ping once its pong is back, has given back what it held once
its handler's `terminate/2` reports (or its process is gone), and has
given back a message once its echo is back.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    whole_messages_never_count/1,
    whole_compressed_message_never_counts/1,
    fragments_read_together_never_count/1,
    fragments_count_until_the_message_ends/1,
    spent_budget_closes_with_1013/1,
    first_fragment_over_budget_closes/1,
    message_over_the_whole_budget_closes_with_1009/1,
    final_fragment_ends_a_message_at_a_full_budget/1,
    message_the_size_of_the_budget/1,
    upgrade_cannot_set_the_budget/1,
    close_frame_gives_back/1,
    socket_close_gives_back/1,
    protocol_error_gives_back/1,
    invalid_utf8_gives_back/1,
    message_cap_gives_back/1,
    handler_close_gives_back/1,
    crash_gives_back/1,
    idle_timeout_gives_back/1,
    ended_message_then_close_gives_back_once/1,
    hibernated_session_keeps_its_count/1,
    killed_session_given_back_by_reaper/1,
    sessions_share_the_budget/1,
    concurrent_first_fragments_fill_the_budget_exactly/1,
    infinity_counts_nothing/1,
    session_outlives_its_listener/1
]).

-define(H, roadrunner_ws_unfinished_handler).
%% The payload of every fragment here, small enough for a 16-bit length.
-define(PIECE, 1000).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        whole_messages_never_count,
        whole_compressed_message_never_counts,
        fragments_read_together_never_count,
        fragments_count_until_the_message_ends,
        spent_budget_closes_with_1013,
        first_fragment_over_budget_closes,
        message_over_the_whole_budget_closes_with_1009,
        final_fragment_ends_a_message_at_a_full_budget,
        message_the_size_of_the_budget,
        upgrade_cannot_set_the_budget,
        close_frame_gives_back,
        socket_close_gives_back,
        protocol_error_gives_back,
        invalid_utf8_gives_back,
        message_cap_gives_back,
        handler_close_gives_back,
        crash_gives_back,
        idle_timeout_gives_back,
        ended_message_then_close_gives_back_once,
        hibernated_session_keeps_its_count,
        killed_session_given_back_by_reaper,
        sessions_share_the_budget,
        concurrent_first_fragments_fill_the_budget_exactly,
        infinity_counts_nothing,
        session_outlives_its_listener
    ].

init_per_suite(Config) ->
    {ok, _} = roadrunner_test_event_handler:start(),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(Case, Config) ->
    {ok, _} = roadrunner_listener:start_link(?MODULE, #{
        port => 0,
        ws => ws(Case),
        routes => [
            {~"/ws", ?H, #{report => self()}},
            {~"/ws-opts", ?H, #{report => self(), opts => #{max_unfinished_bytes => 1}}}
        ]
    }),
    [{port, roadrunner_listener:port(?MODULE)} | Config].

end_per_testcase(session_outlives_its_listener, _Config) ->
    ok;
end_per_testcase(_Case, _Config) ->
    ok = roadrunner_listener:stop(?MODULE).

ws(Case) when
    Case =:= whole_messages_never_count;
    Case =:= fragments_read_together_never_count;
    Case =:= first_fragment_over_budget_closes
->
    #{max_unfinished_bytes => 0};
ws(whole_compressed_message_never_counts) ->
    #{max_unfinished_bytes => 0, compress => true};
ws(Case) when
    Case =:= spent_budget_closes_with_1013;
    Case =:= message_over_the_whole_budget_closes_with_1009
->
    #{max_unfinished_bytes => 2500};
ws(Case) when
    Case =:= final_fragment_ends_a_message_at_a_full_budget;
    Case =:= message_the_size_of_the_budget
->
    #{max_unfinished_bytes => 2 * ?PIECE};
ws(idle_timeout_gives_back) ->
    #{max_unfinished_bytes => 8000, idle_timeout => 200};
ws(message_cap_gives_back) ->
    #{max_unfinished_bytes => 8000, max_frame_size => 2000, max_message_size => 2500};
ws(sessions_share_the_budget) ->
    #{max_unfinished_bytes => 3 * ?PIECE + 500};
ws(concurrent_first_fragments_fill_the_budget_exactly) ->
    #{max_unfinished_bytes => 5 * ?PIECE + 500};
ws(infinity_counts_nothing) ->
    #{max_unfinished_bytes => infinity};
ws(_Case) ->
    #{max_unfinished_bytes => 8000}.

%% =============================================================================
%% Single frames
%% =============================================================================

whole_messages_never_count(Config) ->
    %% With no budget at all, messages in a single frame still pass: text,
    %% binary, and one over 64 KB, which arrives over several reads.
    {Sock, _Pid} = upgrade(Config),
    Big = payload(100000),
    ok = gen_tcp:send(Sock, [
        frame(text, true, ~"hi"), frame(binary, true, ~"bin"), frame(binary, true, Big)
    ]),
    ?assertEqual({text, ~"hi"}, recv_message(Sock)),
    ?assertEqual({binary, ~"bin"}, recv_message(Sock)),
    ?assertEqual({binary, Big}, recv_message(Sock)),
    ?assertEqual(
        #{max_unfinished_bytes => 0, unfinished_bytes => 0, unfinished_rejected => 0}, ws_info()
    ).

whole_compressed_message_never_counts(Config) ->
    {Sock, _Pid} = upgrade(Config, [~"Sec-WebSocket-Extensions: permessage-deflate\r\n"]),
    <<Op, Rest/binary>> = frame(text, true, deflate(~"compressed")),
    ok = gen_tcp:send(Sock, <<(Op bor 16#40), Rest/binary>>),
    ?assertEqual({text, ~"compressed"}, recv_message(Sock)),
    ?assertMatch(#{unfinished_bytes := 0, unfinished_rejected := 0}, ws_info()).

fragments_read_together_never_count(Config) ->
    %% A fragmented message whose final fragment is read with its first is
    %% handed on without waiting, as a single frame is, so even a budget of
    %% `0` lets it through. Its fragments go in the same write as the
    %% upgrade, which the connection's 4 KB read buffer takes in one read,
    %% with a ping and a pong between them.
    {Sock, _Pid} = upgrade_with(Config, [
        frame(binary, false, ~"ab"),
        frame(ping, true, ~"p"),
        frame(continuation, false, payload(200)),
        frame(pong, true, <<>>),
        frame(continuation, true, ~"cd")
    ]),
    ?assertEqual({pong, ~"p"}, recv_message(Sock)),
    ?assertEqual({binary, <<"ab", (payload(200))/binary, "cd">>}, recv_message(Sock)),
    ?assertEqual(
        #{max_unfinished_bytes => 0, unfinished_bytes => 0, unfinished_rejected => 0}, ws_info()
    ).

%% =============================================================================
%% Taking and giving back
%% =============================================================================

fragments_count_until_the_message_ends(Config) ->
    %% Each fragment that leaves the message unfinished, the first one
    %% included, takes its size; the final one takes nothing and the
    %% message gives everything back before it is handed on. A tiny
    %% fragment is charged 64 bytes, as `max_message_size` charges it.
    {Sock, _Pid} = upgrade(Config),
    ok = gen_tcp:send(Sock, frame(binary, false, payload(?PIECE))),
    ok = sync(Sock),
    ?assertEqual(?PIECE, held()),
    ok = gen_tcp:send(Sock, frame(continuation, false, payload(?PIECE))),
    ok = sync(Sock),
    ?assertEqual(2 * ?PIECE, held()),
    ok = gen_tcp:send(Sock, frame(continuation, false, ~"x")),
    ok = sync(Sock),
    ?assertEqual(2 * ?PIECE + 64, held()),
    ok = gen_tcp:send(Sock, frame(continuation, true, payload(?PIECE))),
    ?assertMatch({binary, <<_:(3 * ?PIECE + 1)/binary>>}, recv_message(Sock)),
    ?assertEqual(0, held()),
    %% The next message on the same session counts the same way.
    ok = gen_tcp:send(Sock, frame(text, false, ~"ab")),
    ok = sync(Sock),
    ?assertEqual(64, held()),
    ok = gen_tcp:send(Sock, frame(continuation, true, ~"cd")),
    ?assertEqual({text, ~"abcd"}, recv_message(Sock)),
    ?assertMatch(#{unfinished_bytes := 0, unfinished_rejected := 0}, ws_info()).

spent_budget_closes_with_1013(Config) ->
    %% A 2500-byte budget: two sessions hold 1000 each, and a second
    %% fragment on the second one would take it to 3000. That session
    %% closes with 1013, reports the size its message would have reached,
    %% and gives back what it held; the first one goes on.
    Rejected = attach_rejected(),
    {SockA, _PidA} = hold(Config, ?PIECE),
    {SockB, _PidB} = hold(Config, ?PIECE),
    ?assertEqual(2 * ?PIECE, held()),
    ok = gen_tcp:send(SockB, frame(continuation, false, payload(?PIECE))),
    ?assertEqual({close, <<1013:16>>}, recv_message(SockB)),
    ?assertEqual({terminated, {error, max_unfinished_bytes}}, terminated()),
    ?assertEqual({max_unfinished_bytes, 2 * ?PIECE}, rejected(Rejected)),
    ?assertEqual(
        #{max_unfinished_bytes => 2500, unfinished_bytes => ?PIECE, unfinished_rejected => 1},
        ws_info()
    ),
    ok = gen_tcp:send(SockA, frame(continuation, true, ~"!")),
    ?assertMatch({binary, <<_:(?PIECE + 1)/binary>>}, recv_message(SockA)),
    ?assertMatch(#{unfinished_bytes := 0, unfinished_rejected := 1}, ws_info()).

first_fragment_over_budget_closes(Config) ->
    %% `0` refuses every fragmented message that waits for more bytes, at its
    %% first fragment, and with 1009: no such message ever fits in it, so
    %% there is nothing to try again.
    Rejected = attach_rejected(),
    {Sock, _Pid} = upgrade(Config),
    ok = gen_tcp:send(Sock, frame(text, false, ~"a")),
    ?assertEqual({close, <<1009:16>>}, recv_message(Sock)),
    ?assertEqual({terminated, {error, max_unfinished_bytes}}, terminated()),
    ?assertEqual({max_unfinished_bytes, 64}, rejected(Rejected)),
    ?assertMatch(#{unfinished_bytes := 0, unfinished_rejected := 1}, ws_info()).

message_over_the_whole_budget_closes_with_1009(Config) ->
    %% A 2500-byte budget and the 1 MB message cap: a message whose third
    %% fragment takes it to 3000 bytes can never be held, whatever else ends,
    %% so it closes with 1009, not 1013, every time; what its first two
    %% fragments took goes back as the session ends.
    lists:foreach(
        fun(_) ->
            Rejected = attach_rejected(),
            {Sock, _Pid} = upgrade(Config),
            ok = gen_tcp:send(Sock, [
                frame(binary, false, payload(?PIECE)),
                frame(continuation, false, payload(?PIECE)),
                frame(continuation, false, payload(?PIECE))
            ]),
            ?assertEqual({close, <<1009:16>>}, recv_message(Sock)),
            ?assertEqual({terminated, {error, max_unfinished_bytes}}, terminated()),
            ?assertEqual({max_unfinished_bytes, 3 * ?PIECE}, rejected(Rejected)),
            ?assertEqual(0, held())
        end,
        [first, second]
    ),
    ?assertMatch(#{unfinished_bytes := 0, unfinished_rejected := 2}, ws_info()).

final_fragment_ends_a_message_at_a_full_budget(Config) ->
    %% Two sessions fill a 2000-byte budget exactly (a fit is held), and a
    %% final fragment, which takes nothing, still ends its message.
    {SockA, _PidA} = hold(Config, ?PIECE),
    {_SockB, _PidB} = hold(Config, ?PIECE),
    ?assertMatch(#{unfinished_bytes := 2000, unfinished_rejected := 0}, ws_info()),
    ok = gen_tcp:send(SockA, frame(continuation, true, ~"!")),
    ?assertMatch({binary, <<_:(?PIECE + 1)/binary>>}, recv_message(SockA)),
    ?assertEqual(?PIECE, held()).

message_the_size_of_the_budget(Config) ->
    %% A 2000-byte budget: an unfinished message of exactly 2000 bytes is
    %% held when it is alone, and beside another message it finds the
    %% budget full (1013), not a message too big for it (1009).
    {Sock, _Pid} = upgrade(Config),
    ok = gen_tcp:send(Sock, [
        frame(binary, false, payload(?PIECE)), frame(continuation, false, payload(?PIECE))
    ]),
    ok = sync(Sock),
    ?assertEqual(2 * ?PIECE, held()),
    ok = gen_tcp:send(Sock, frame(continuation, true, ~"!")),
    ?assertMatch({binary, <<_:(2 * ?PIECE + 1)/binary>>}, recv_message(Sock)),
    Witness = hold(Config, ?PIECE),
    {Other, _OtherPid} = upgrade(Config),
    ok = gen_tcp:send(Other, [
        frame(binary, false, payload(?PIECE)), frame(continuation, false, payload(?PIECE))
    ]),
    ?assertEqual({close, <<1013:16>>}, recv_message(Other)),
    ?assertEqual({terminated, {error, max_unfinished_bytes}}, terminated()),
    ok = witness_alone(Witness).

upgrade_cannot_set_the_budget(Config) ->
    %% The budget is the listener's, shared by its sessions: an upgrade
    %% that passes it is a handler bug, answered before any 101.
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}], 5000
    ),
    ok = gen_tcp:send(Sock, upgrade_request(~"/ws-opts")),
    ?assertMatch(<<"HTTP/1.1 500 ", _/binary>>, recv_all(Sock, <<>>)).

%% =============================================================================
%% Every end of a session gives back once
%% =============================================================================

%% Each case holds 1000 bytes on a witness session and 2000 on the session
%% it ends, so a give-back missed or made twice shows in what is left.

close_frame_gives_back(Config) ->
    {Witness, Sock, _Pid} = witness_and_holder(Config),
    ok = gen_tcp:send(Sock, frame(close, true, <<1000:16>>)),
    ?assertEqual({close, <<1000:16>>}, recv_message(Sock)),
    ?assertEqual({terminated, {remote, 1000, <<>>}}, terminated()),
    ok = witness_alone(Witness).

socket_close_gives_back(Config) ->
    {Witness, Sock, _Pid} = witness_and_holder(Config),
    ok = gen_tcp:close(Sock),
    ?assertEqual({terminated, {error, closed}}, terminated()),
    ok = witness_alone(Witness).

protocol_error_gives_back(Config) ->
    %% A new message while one is unfinished (RFC 6455 §5.4).
    {Witness, Sock, _Pid} = witness_and_holder(Config),
    ok = gen_tcp:send(Sock, frame(text, true, ~"new")),
    ?assertEqual({close, <<1002:16>>}, recv_message(Sock)),
    ?assertEqual({terminated, {error, protocol_error}}, terminated()),
    ok = witness_alone(Witness).

invalid_utf8_gives_back(Config) ->
    Witness = hold(Config, ?PIECE),
    {Sock, _Pid} = upgrade(Config),
    ok = gen_tcp:send(Sock, frame(text, false, binary:copy(~"a", 2 * ?PIECE))),
    ok = sync(Sock),
    ?assertEqual(3 * ?PIECE, held()),
    ok = gen_tcp:send(Sock, frame(continuation, false, <<16#FF>>)),
    ?assertEqual({close, <<1007:16>>}, recv_message(Sock)),
    ?assertEqual({terminated, {error, invalid_payload}}, terminated()),
    ok = witness_alone(Witness).

message_cap_gives_back(Config) ->
    %% A continuation that takes the message over `max_message_size`
    %% closes on its header, with 1009, and the message gives back.
    {Witness, Sock, _Pid} = witness_and_holder(Config),
    ok = gen_tcp:send(Sock, frame(continuation, false, payload(?PIECE))),
    ?assertEqual({close, <<1009:16>>}, recv_message(Sock)),
    ?assertEqual({terminated, {error, max_message_size}}, terminated()),
    ok = witness_alone(Witness).

handler_close_gives_back(Config) ->
    {Witness, _Sock, Pid} = witness_and_holder(Config),
    Pid ! close,
    ?assertEqual({terminated, normal}, terminated()),
    ok = witness_alone(Witness).

crash_gives_back(Config) ->
    %% A crash skips `terminate/2`; the session is gone once its process
    %% is, and it gave back on its way out.
    {Witness, _Sock, Pid} = witness_and_holder(Config),
    Ref = monitor(process, Pid),
    Pid ! crash,
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end,
    ok = witness_alone(Witness).

idle_timeout_gives_back(Config) ->
    %% A silent session holding part of a message is closed by its idle
    %% timeout (1001) and gives back. The fragment and a ping go in the
    %% same write as the upgrade, which the connection's 4 KB read buffer
    %% takes in one read, so the session has them before its idle timer
    %% starts, and the client sends nothing after: the first check finds the
    %% session idle however late the client or the session runs. Read in two
    %% parts, the rest would count as traffic and the second check close it.
    {Sock, _Pid} = upgrade_with(
        Config, [frame(binary, false, payload(2 * ?PIECE)), frame(ping, true, ~"p")]
    ),
    ?assertEqual({pong, ~"p"}, recv_message(Sock)),
    ?assertEqual({close, <<1001:16>>}, recv_message(Sock)),
    ?assertEqual({terminated, timeout}, terminated()),
    ?assertEqual(0, held()).

ended_message_then_close_gives_back_once(Config) ->
    %% A session whose message ended gave it back then: closing afterwards
    %% gives back nothing more. Its row in the budget's table stays while
    %% the session lives and goes with it.
    {Witness, Sock, _Pid} = witness_and_holder(Config),
    Holders = holders_table(),
    ?assertEqual(2, ets:info(Holders, size)),
    ok = gen_tcp:send(Sock, frame(continuation, true, ~"!")),
    ?assertMatch({binary, <<_:(2 * ?PIECE + 1)/binary>>}, recv_message(Sock)),
    ?assertEqual(?PIECE, held()),
    ?assertEqual(2, ets:info(Holders, size)),
    ok = gen_tcp:close(Sock),
    ?assertEqual({terminated, {error, closed}}, terminated()),
    ?assertEqual(1, ets:info(Holders, size)),
    ok = witness_alone(Witness).

hibernated_session_keeps_its_count(Config) ->
    %% A session that hibernates with its message unfinished (a handler's
    %% `hibernate`) reads nothing more until it has woken, so the fragments
    %% after the pong arrive after a hibernate: the message still gives
    %% back when it ends, and so does the next one when the session crashes
    %% after another hibernate.
    {Witness, Sock, Pid} = witness_and_holder(Config),
    %% The session wakes from a hibernate through `resume/1`: traced, so the
    %% test sees it did hibernate.
    1 = erlang:trace_pattern({roadrunner_ws_session, resume, 1}, true, [local]),
    try
        1 = erlang:trace(Pid, true, [call]),
        ok = gen_tcp:send(Sock, frame(ping, true, ~"hibernate")),
        ?assertEqual({pong, ~"hibernate"}, recv_message(Sock)),
        ok = gen_tcp:send(Sock, frame(continuation, true, ~"!")),
        receive
            {trace, Pid, call, {roadrunner_ws_session, resume, [_]}} -> ok
        after 5000 -> ct:fail(no_hibernate)
        end
    after
        erlang:trace_pattern({roadrunner_ws_session, resume, 1}, false, [local])
    end,
    ?assertMatch({binary, <<_:(2 * ?PIECE + 1)/binary>>}, recv_message(Sock)),
    ?assertEqual(?PIECE, held()),
    ok = gen_tcp:send(Sock, [frame(binary, false, payload(?PIECE)), frame(ping, true, ~"hibernate")]),
    ?assertEqual({pong, ~"hibernate"}, recv_message(Sock)),
    ?assertEqual(2 * ?PIECE, held()),
    Ref = monitor(process, Pid),
    Pid ! crash,
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end,
    ok = witness_alone(Witness).

killed_session_given_back_by_reaper(Config) ->
    %% A kill skips the session's exit path: its bytes stay counted until
    %% the listener's reaper finds it gone, and later ticks give back
    %% nothing more.
    {Witness, _Sock, Pid} = witness_and_holder(Config),
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, killed} -> ok
    end,
    Holders = holders_table(),
    ?assertEqual(3 * ?PIECE, held()),
    ?assertEqual(2, ets:info(Holders, size)),
    ok = reaper_tick(),
    ?assertEqual(?PIECE, held()),
    ?assertEqual(1, ets:info(Holders, size)),
    ok = reaper_tick(),
    ok = witness_alone(Witness).

%% =============================================================================
%% Sessions together
%% =============================================================================

sessions_share_the_budget(Config) ->
    %% 3500 bytes: three sessions hold 1000 each, a fourth is refused at its
    %% first fragment and, once it has ended, has left no row behind; once
    %% one message ends, a new one fits again.
    Holders = [hold(Config, ?PIECE) || _ <- lists:seq(1, 3)],
    ?assertEqual(3 * ?PIECE, held()),
    {Sock, _Pid} = upgrade(Config),
    ok = gen_tcp:send(Sock, frame(binary, false, payload(?PIECE))),
    ?assertEqual({close, <<1013:16>>}, recv_message(Sock)),
    ?assertEqual({terminated, {error, max_unfinished_bytes}}, terminated()),
    ?assertEqual(3, ets:info(holders_table(), size)),
    ?assertMatch(#{unfinished_bytes := 3000, unfinished_rejected := 1}, ws_info()),
    [{First, _} | _] = Holders,
    ok = gen_tcp:send(First, frame(continuation, true, ~"!")),
    ?assertMatch({binary, <<_:(?PIECE + 1)/binary>>}, recv_message(First)),
    ?assertEqual(2 * ?PIECE, held()),
    _ = hold(Config, ?PIECE),
    ?assertMatch(#{unfinished_bytes := 3000, unfinished_rejected := 1}, ws_info()).

concurrent_first_fragments_fill_the_budget_exactly(Config) ->
    %% Twelve sessions send a 1000-byte first fragment at once against a
    %% 5500-byte budget. However they interleave, the first five to reach
    %% the budget fit and every later one finds it full (a refused one gives
    %% back at once and holds nothing): five are held, seven closed with
    %% 1013. The five then end their messages, giving everything back.
    Self = self(),
    Port = ?config(port, Config),
    Clients = [spawn_link(fun() -> client(Self, Port) end) || _ <- lists:seq(1, 12)],
    Outcomes = [
        receive
            {Client, Outcome} -> Outcome
        end
     || Client <- Clients
    ],
    Held = [Client || {Client, held} <- lists:zip(Clients, Outcomes)],
    ?assertEqual(5, length(Held)),
    ?assertEqual(7, length([closed || closed <- Outcomes])),
    _ = [
        ?assertEqual({terminated, {error, max_unfinished_bytes}}, terminated())
     || _ <- lists:seq(1, 7)
    ],
    ?assertMatch(#{unfinished_bytes := 5000, unfinished_rejected := 7}, ws_info()),
    _ = [Client ! finish || Client <- Held],
    _ = [
        receive
            {Client, finished} -> ok
        end
     || Client <- Held
    ],
    ?assertMatch(#{unfinished_bytes := 0, unfinished_rejected := 7}, ws_info()),
    _ = [Client ! stop || Client <- Clients],
    ok = lists:foreach(
        fun(Client) ->
            Ref = monitor(process, Client),
            receive
                {'DOWN', Ref, process, Client, _} -> ok
            end
        end,
        Clients
    ).

%% =============================================================================
%% No budget, and no listener
%% =============================================================================

infinity_counts_nothing(Config) ->
    {Sock, _Pid} = upgrade(Config),
    ok = gen_tcp:send(Sock, frame(binary, false, payload(?PIECE))),
    ok = sync(Sock),
    ?assertEqual(
        #{max_unfinished_bytes => infinity, unfinished_bytes => 0, unfinished_rejected => 0},
        ws_info()
    ),
    ok = reaper_tick(),
    ok = gen_tcp:send(Sock, frame(continuation, true, ~"!")),
    ?assertMatch({binary, <<_:(?PIECE + 1)/binary>>}, recv_message(Sock)),
    ok = gen_tcp:close(Sock),
    ?assertEqual({terminated, {error, closed}}, terminated()).

session_outlives_its_listener(Config) ->
    %% `stop/1` does not wait for connections, and the budget's table goes
    %% with the listener. A session that takes from the budget after that,
    %% ends a message and ends with another unfinished still runs and
    %% closes cleanly.
    {Sock, Pid} = upgrade(Config),
    ok = roadrunner_listener:stop(?MODULE),
    Ref = monitor(process, Pid),
    ok = gen_tcp:send(Sock, frame(binary, false, payload(?PIECE))),
    ok = gen_tcp:send(Sock, frame(continuation, true, ~"!")),
    ?assertMatch({binary, <<_:(?PIECE + 1)/binary>>}, recv_message(Sock)),
    ok = gen_tcp:send(Sock, frame(binary, false, payload(?PIECE))),
    ok = sync(Sock),
    ok = gen_tcp:close(Sock),
    ?assertEqual({terminated, {error, closed}}, terminated()),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    end.

%% =============================================================================
%% Helpers
%% =============================================================================

%% A session holding `Bytes` of an unfinished binary message: its socket
%% and pid.
hold(Config, Bytes) ->
    {Sock, Pid} = upgrade(Config),
    ok = gen_tcp:send(Sock, frame(binary, false, payload(Bytes))),
    ok = sync(Sock),
    {Sock, Pid}.

%% A witness session holding 1000 bytes, and another holding 2000 that the
%% case then ends.
witness_and_holder(Config) ->
    Witness = hold(Config, ?PIECE),
    {Sock, Pid} = hold(Config, 2 * ?PIECE),
    ?assertEqual(3 * ?PIECE, held()),
    {Witness, Sock, Pid}.

%% Only the witness's 1000 bytes are left, and its message still ends.
witness_alone({Sock, _Pid}) ->
    ?assertEqual(?PIECE, held()),
    ok = gen_tcp:send(Sock, frame(continuation, true, ~"!")),
    ?assertMatch({binary, <<_:(?PIECE + 1)/binary>>}, recv_message(Sock)),
    ?assertEqual(0, held()),
    ok.

%% A concurrent client: upgrade, send a 1000-byte first fragment and a
%% ping, and report whether the session held it (the pong came back) or
%% was closed. A held one ends its message when told to.
client(Test, Port) ->
    Sock = upgrade_port(Port, []),
    ok = gen_tcp:send(Sock, [frame(binary, false, payload(?PIECE)), frame(ping, true, ~"p")]),
    case recv_message(Sock) of
        {pong, ~"p"} ->
            Test ! {self(), held},
            receive
                finish -> ok
            end,
            ok = gen_tcp:send(Sock, frame(continuation, true, ~"!")),
            {binary, <<_:(?PIECE + 1)/binary>>} = recv_message(Sock),
            Test ! {self(), finished};
        {close, <<1013:16>>} ->
            Test ! {self(), closed}
    end,
    receive
        stop -> ok
    end.

%% Run one reaper tick now rather than at its interval: the `info/1` call
%% after it is served once the tick is.
reaper_tick() ->
    whereis(?MODULE) ! reconcile_slots,
    ok.

%% The budget's table of the sessions that hold part of a message.
holders_table() ->
    ProtoOpts = element(4, sys:get_state(whereis(?MODULE))),
    {Holders, _Counts, _Max} = roadrunner_test_proto_opts:get(ws_unfinished, ProtoOpts),
    Holders.

ws_info() ->
    #{ws := Ws} = roadrunner_listener:info(?MODULE),
    Ws.

held() ->
    #{unfinished_bytes := Held} = ws_info(),
    Held.

%% Forward this listener's `ws_frame_rejected` events to the test.
attach_rejected() ->
    Self = self(),
    Id = make_ref(),
    ok = telemetry:attach(
        Id,
        [roadrunner, ws, frame_rejected],
        fun(_Event, #{size := Size}, #{listener_name := Name, reason := Reason}, _) ->
            case Name of
                ?MODULE -> Self ! {Id, Reason, Size};
                _ -> ok
            end
        end,
        undefined
    ),
    Id.

rejected(Id) ->
    receive
        {Id, Reason, Size} ->
            ok = telemetry:detach(Id),
            {Reason, Size}
    after 5000 -> ct:fail(no_frame_rejected)
    end.

%% Every frame sent before the ping has been taken once its pong is back:
%% the session answers in order.
sync(Sock) ->
    Tag = integer_to_binary(erlang:unique_integer([positive])),
    ok = gen_tcp:send(Sock, frame(ping, true, Tag)),
    {pong, Tag} = recv_message(Sock),
    ok.

terminated() ->
    receive
        {terminated, _} = Msg -> Msg
    after 5000 -> ct:fail(no_terminate)
    end.

upgrade(Config) ->
    upgrade(Config, []).

%% Upgrade and return the socket and the session pid, which the handler
%% reports once the 101 is out.
upgrade(Config, Extra) ->
    Sock = upgrade_port(?config(port, Config), Extra),
    receive
        {session, Pid} -> {Sock, Pid}
    after 5000 -> ct:fail(no_session)
    end.

%% Upgrade with `Frames` in the same write as the request, so the session
%% has them as soon as it starts, and return the socket and the session
%% pid. The head is read a byte at a time, so the frames' answers after it
%% stay in the socket.
upgrade_with(Config, Frames) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, ?config(port, Config), [binary, {active, false}, {nodelay, true}], 5000
    ),
    ok = gen_tcp:send(Sock, [upgrade_request(~"/ws"), Frames]),
    ok = recv_head_bytes(Sock, <<>>),
    receive
        {session, Pid} -> {Sock, Pid}
    after 5000 -> ct:fail(no_session)
    end.

recv_head_bytes(Sock, Acc) ->
    {ok, Byte} = gen_tcp:recv(Sock, 1, 5000),
    case <<Acc/binary, Byte/binary>> of
        <<"HTTP/1.1 101", _/binary>> = Head when
            binary_part(Head, byte_size(Head) - 4, 4) =:= ~"\r\n\r\n"
        ->
            ok;
        Head ->
            recv_head_bytes(Sock, Head)
    end.

upgrade_request(Path) ->
    [
        ~"GET ",
        Path,
        ~" HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    ].

%% Everything the server sends until it closes, or until it has sent
%% nothing for 5 s, so a failed assertion shows what did come.
recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_all(Sock, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

%% Upgrade and return the socket. A concurrent client leaves the session
%% pid in the test's mailbox, where the handler reports it.
upgrade_port(Port, Extra) ->
    %% `nodelay`: a ping right after a frame goes out at once rather than
    %% after the server's delayed ACK.
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}, {nodelay, true}], 5000
    ),
    ok = gen_tcp:send(Sock, [
        ~"GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        ~"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n",
        Extra,
        ~"\r\n"
    ]),
    ok = recv_head(Sock, <<>>),
    Sock.

recv_head(Sock, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [<<"HTTP/1.1 101", _/binary>>, <<>>] ->
            ok;
        [_] ->
            {ok, Data} = gen_tcp:recv(Sock, 0, 5000),
            recv_head(Sock, <<Acc/binary, Data/binary>>)
    end.

payload(Size) ->
    binary:copy(~"A", Size).

deflate(Data) ->
    Z = zlib:open(),
    ok = zlib:deflateInit(Z, default, deflated, -15, 8, default),
    Deflated = iolist_to_binary(zlib:deflate(Z, Data, sync)),
    ok = zlib:close(Z),
    binary:part(Deflated, 0, byte_size(Deflated) - 4).

%% A masked client frame.
frame(Opcode, Fin, Payload) ->
    Key = <<1, 2, 3, 4>>,
    Len = byte_size(Payload),
    KeySlice = binary:part(binary:copy(Key, Len div 4 + 1), 0, Len),
    LenBytes =
        if
            Len < 126 -> <<(16#80 bor Len)>>;
            Len < 65536 -> <<(16#80 bor 126), Len:16>>;
            true -> <<(16#80 bor 127), Len:64>>
        end,
    FinBit =
        case Fin of
            true -> 16#80;
            false -> 0
        end,
    <<
        (FinBit bor opcode(Opcode)),
        LenBytes/binary,
        Key/binary,
        (crypto:exor(Payload, KeySlice))/binary
    >>.

opcode(continuation) -> 0;
opcode(text) -> 1;
opcode(binary) -> 2;
opcode(close) -> 8;
opcode(ping) -> 9;
opcode(pong) -> 10.

%% One server message: its opcode and payload, inflated when RSV1 marks
%% it compressed.
recv_message(Sock) ->
    {ok, <<_Fin:1, Rsv1:1, _:2, Op:4, 0:1, Len7:7>>} = gen_tcp:recv(Sock, 2, 5000),
    Len =
        case Len7 of
            126 ->
                {ok, <<L:16>>} = gen_tcp:recv(Sock, 2, 5000),
                L;
            127 ->
                {ok, <<L:64>>} = gen_tcp:recv(Sock, 8, 5000),
                L;
            _ ->
                Len7
        end,
    {ok, Payload} =
        case Len of
            0 -> {ok, <<>>};
            _ -> gen_tcp:recv(Sock, Len, 5000)
        end,
    {name(Op), inflate(Rsv1, Payload)}.

name(1) -> text;
name(2) -> binary;
name(8) -> close;
name(10) -> pong.

inflate(0, Payload) ->
    Payload;
inflate(1, Payload) ->
    Z = zlib:open(),
    ok = zlib:inflateInit(Z, -15),
    Inflated = iolist_to_binary(zlib:inflate(Z, [Payload, <<0, 0, 16#FF, 16#FF>>])),
    ok = zlib:close(Z),
    Inflated.
