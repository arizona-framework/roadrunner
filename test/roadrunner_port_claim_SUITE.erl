-module(roadrunner_port_claim_SUITE).
-moduledoc """
Taking a port for several sockets of one listener: a server that is there is
found, and of two that start at the same moment at most one stays.

A claim binds its socket through a function the caller hands in, after it
found the port free and before it looks who else is on it. The cases use that
function to bring in another socket at exactly that moment, and to hold two
claims there at once, so no case depends on timing.
""".

-behaviour(ct_suite).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([
    a_free_port_is_claimed/1,
    port_0_gets_a_port_of_its_own/1,
    a_held_port_is_refused/1,
    an_address_no_host_has_is_refused/1,
    a_socket_that_comes_meanwhile_is_in_the_way/1,
    a_socket_that_goes_again_is_not_in_the_way/1,
    of_two_at_the_same_moment_one_stays/1,
    two_that_do_not_overlap_both_stay/1,
    one_at_another_address_is_not_in_the_way/1,
    a_port_taken_after_the_check_is_tried_again/1,
    another_socket_does_not_stand_in_for_the_claim/1,
    a_list_without_the_claim_proves_nothing/1,
    a_system_without_a_list_proves_nothing/1,
    an_unknown_socket_proves_nothing/1,
    handshakes_do_not_end_the_list/1,
    connections_end_the_list/1
]).

-define(LOOPBACK4, {127, 0, 0, 1}).
-define(LOOPBACK6, {0, 0, 0, 0, 0, 0, 0, 1}).
-define(LISTENING, "0A").
-define(ESTABLISHED, "01").
-define(HANDSHAKE, "03").
-define(PROC, {roadrunner_port_claim, proc}).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        a_free_port_is_claimed,
        port_0_gets_a_port_of_its_own,
        a_held_port_is_refused,
        an_address_no_host_has_is_refused,
        a_socket_that_comes_meanwhile_is_in_the_way,
        a_socket_that_goes_again_is_not_in_the_way,
        of_two_at_the_same_moment_one_stays,
        two_that_do_not_overlap_both_stay,
        one_at_another_address_is_not_in_the_way,
        a_port_taken_after_the_check_is_tried_again,
        another_socket_does_not_stand_in_for_the_claim,
        a_list_without_the_claim_proves_nothing,
        a_system_without_a_list_proves_nothing,
        an_unknown_socket_proves_nothing,
        handshakes_do_not_end_the_list,
        connections_end_the_list
    ].

init_per_testcase(_Case, Config) ->
    Config.

end_per_testcase(_Case, _Config) ->
    _ = persistent_term:erase(?PROC),
    ok.

%% =============================================================================
%% Against the kernel's own list
%% =============================================================================

a_free_port_is_claimed(_Config) ->
    [
        begin
            {ok, Port} = roadrunner_port_claim:free_port(Proto, 0, Bind),
            {ok, Port, Claim} = claim(Proto, Port, Bind),
            ?assertEqual({ok, Port}, inet:port(Claim)),
            %% The caller's other sockets go next to the claim.
            {ok, Next} = open(Proto, Port, Bind),
            ok = inet:close(Next),
            ok = inet:close(Claim)
        end
     || Proto <- [tcp, udp],
        Bind <- [
            [],
            [{ip, ?LOOPBACK4}],
            [{ip, ?LOOPBACK6}],
            [{ip, ?LOOPBACK6}, {ipv6_v6only, true}]
        ]
    ].

port_0_gets_a_port_of_its_own(_Config) ->
    [
        begin
            {ok, One, Claim1} = claim(Proto, 0, []),
            {ok, Two, Claim2} = claim(Proto, 0, []),
            ?assertEqual([{ok, One}, {ok, Two}], [inet:port(Claim1), inet:port(Claim2)]),
            ?assertNotEqual(One, Two),
            ok = inet:close(Claim1),
            ok = inet:close(Claim2)
        end
     || Proto <- [tcp, udp]
    ].

a_held_port_is_refused(_Config) ->
    %% Whether the holder shares the port, as a listener with several sockets
    %% does, or not.
    [
        begin
            {ok, Holder} = Hold(),
            {ok, Port} = inet:port(Holder),
            ?assertEqual({error, eaddrinuse}, claim(Proto, Port, [])),
            ok = inet:close(Holder)
        end
     || {Proto, Hold} <- [
            {tcp, fun() -> open(tcp, 0, []) end},
            {tcp, fun() -> gen_tcp:listen(0, [{reuseaddr, true}]) end},
            {udp, fun() -> open(udp, 0, []) end},
            {udp, fun() -> gen_udp:open(0) end}
        ]
    ].

an_address_no_host_has_is_refused(_Config) ->
    %% 192.0.2.1 is for documentation (RFC 5737).
    ?assertEqual(
        [{error, eaddrnotavail}, {error, eaddrnotavail}],
        [claim(Proto, 0, [{ip, {192, 0, 2, 1}}]) || Proto <- [tcp, udp]]
    ).

a_socket_that_comes_meanwhile_is_in_the_way(_Config) ->
    %% The port was free, and it shares the port, so only the kernel's list can
    %% show it, whether it came before the claim or after it.
    [
        begin
            Port = free_port(Proto),
            Test = self(),
            Open = fun(Free) ->
                {ok, First} = open(Proto, Free, []),
                {ok, Second} = open(Proto, Free, []),
                {Claim, Other} =
                    case Order of
                        claim_first -> {First, Second};
                        other_first -> {Second, First}
                    end,
                Test ! {opened, Claim, Other},
                {ok, Claim}
            end,
            ?assertEqual({error, eaddrinuse}, roadrunner_port_claim:claim(Proto, Port, [], Open)),
            [{Claim, Other}] = opened(),
            %% Ours is gone, the other one is not.
            ?assertMatch({error, _}, inet:port(Claim)),
            ?assertEqual({ok, Port}, inet:port(Other)),
            ok = inet:close(Other)
        end
     || Proto <- [tcp, udp], Order <- [claim_first, other_first]
    ].

a_socket_that_goes_again_is_not_in_the_way(_Config) ->
    %% The other one closes when the claim does, like a server that steps back
    %% at the same moment, so the next round has the port to itself.
    [
        begin
            Port = free_port(Proto),
            Open = fun(Free) ->
                {ok, Claim} = open(Proto, Free, []),
                case put({opened, Proto}, true) of
                    undefined -> ok = other_until_closed(Proto, Free, Claim);
                    true -> ok
                end,
                {ok, Claim}
            end,
            {ok, Port, Claim} = roadrunner_port_claim:claim(Proto, Port, [], Open),
            ok = inet:close(Claim)
        end
     || Proto <- [tcp, udp]
    ].

of_two_at_the_same_moment_one_stays(_Config) ->
    [
        begin
            Port = free_port(Proto),
            %% Either one: if the first steps back before the second looks,
            %% the second finds itself alone.
            {First, Second} = tied(Proto, Port, [], []),
            ?assertMatch([{error, eaddrinuse}, {ok, Port, _}], lists:sort([First, Second]))
        end
     || Proto <- [tcp, udp]
    ].

two_that_do_not_overlap_both_stay(_Config) ->
    %% An IPv4 and an IPv6 address: each finds the other in the list, steps
    %% back, and then learns from the kernel that it is not in the way.
    [
        begin
            Port = free_port(Proto),
            {First, Second} = tied(Proto, Port, [{ip, ?LOOPBACK4}], [
                {ip, ?LOOPBACK6}, {ipv6_v6only, true}
            ]),
            ?assertMatch({ok, Port, _}, First),
            ?assertMatch({ok, Port, _}, Second)
        end
     || Proto <- [tcp, udp]
    ].

one_at_another_address_is_not_in_the_way(_Config) ->
    %% An IPv6-only server has the port number, which the first round does not
    %% know. The second one does, and the kernel let it pass.
    [ok = claimed_beside_another_address(Proto, 20) || Proto <- [tcp, udp]].

%% The number is free at the server's address. At the other one some socket on this
%% machine can have it, a client's connection for example, so another number is
%% tried then.
claimed_beside_another_address(Proto, Tries) ->
    {ok, Holder} = open(Proto, 0, [{ip, ?LOOPBACK6}, {ipv6_v6only, true}]),
    {ok, Port} = inet:port(Holder),
    Test = self(),
    Open = fun(Free) ->
        Test ! {bound, Proto},
        open(Proto, Free, [{ip, ?LOOPBACK4}])
    end,
    Claimed = roadrunner_port_claim:claim(Proto, Port, [{ip, ?LOOPBACK4}], Open),
    ok = inet:close(Holder),
    Bound = bound(Proto),
    case Claimed of
        {error, eaddrinuse} when Tries > 1 ->
            claimed_beside_another_address(Proto, Tries - 1);
        _ ->
            {ok, Port, Claim} = Claimed,
            ?assertEqual(2, Bound),
            inet:close(Claim)
    end.

a_port_taken_after_the_check_is_tried_again(_Config) ->
    %% Another server's own check holds the port for a moment, so the claim
    %% cannot bind it.
    Port = free_port(udp),
    Open = fun(Free) ->
        case put(tried, true) of
            undefined -> {error, eaddrinuse};
            true -> open(udp, Free, [])
        end
    end,
    {ok, Port, Claim} = roadrunner_port_claim:claim(udp, Port, [], Open),
    ok = inet:close(Claim).

%% =============================================================================
%% Against a list of the case's own
%% =============================================================================

another_socket_does_not_stand_in_for_the_claim(Config) ->
    %% One socket on the port, as expected, but not ours, which the list left
    %% out: counting would take it for the claim.
    Lines = fun(Port, Inode) -> [line(?LISTENING, Port, Inode + 1)] end,
    ?assertEqual({error, unproven}, claim_with_list(Config, Lines)).

a_list_without_the_claim_proves_nothing(Config) ->
    %% The claim does not stay behind.
    Test = self(),
    _ = proc_dir(Config),
    Open = fun(Free) ->
        {ok, Claim} = open(tcp, Free, []),
        Test ! {opened, Claim},
        {ok, Claim}
    end,
    ?assertEqual({error, unproven}, roadrunner_port_claim:claim(tcp, 0, [], Open)),
    receive
        {opened, Claim} -> ?assertMatch({error, _}, inet:port(Claim))
    end.

a_system_without_a_list_proves_nothing(Config) ->
    ok = file:delete(filename:join([proc_dir(Config), "net", "tcp"])),
    ?assertEqual({error, unproven}, claim(tcp, 0, [])),
    ?assertEqual({error, unproven}, claim(udp, 0, [])).

an_unknown_socket_proves_nothing(Config) ->
    %% The list is there, but not which socket is which.
    Dir = proc_dir(Config),
    ok = file:delete(filename:join(Dir, "fd")),
    ?assertEqual({error, unproven}, claim(tcp, 0, [])).

handshakes_do_not_end_the_list(Config) ->
    %% Kernels before 4.4 list them between the listening sockets.
    Lines = fun(Port, Inode) ->
        [
            line(?LISTENING, Port, Inode),
            line(?HANDSHAKE, Port, 0),
            line(?LISTENING, Port, Inode + 1)
        ]
    end,
    ?assertEqual({error, eaddrinuse}, claim_with_list(Config, Lines)).

connections_end_the_list(Config) ->
    %% A server that starts again meets a line for every connection of the one
    %% before it. Nothing behind the first one is read.
    Lines = fun(Port, Inode) ->
        [
            line(?LISTENING, Port, Inode),
            line(?ESTABLISHED, Port, Inode + 1),
            ~"not a line of the kernel's"
        ]
    end,
    ?assertMatch({ok, _, _}, claim_with_list(Config, Lines)).

%% =============================================================================
%% Helpers
%% =============================================================================

claim(Proto, Port, Bind) ->
    roadrunner_port_claim:claim(Proto, Port, Bind, fun(Free) -> open(Proto, Free, Bind) end).

%% A socket that shares its port.
open(tcp, Port, Opts) -> gen_tcp:listen(Port, [{reuseport, true}, {reuseaddr, true} | Opts]);
open(udp, Port, Opts) -> gen_udp:open(Port, [{reuseport, true} | Opts]).

%% Another socket on the port, in a process that ends when `Claim` closes.
other_until_closed(Proto, Port, Claim) ->
    Test = self(),
    Other = spawn_link(fun() ->
        {ok, _} = open(Proto, Port, []),
        Closed = inet:monitor(Claim),
        Test ! {there, self()},
        receive
            {'DOWN', Closed, _Type, _Claim, _Reason} -> ok
        end
    end),
    receive
        {there, Other} -> ok
    end.

bound(Proto) ->
    receive
        {bound, Proto} -> 1 + bound(Proto)
    after 0 -> 0
    end.

opened() ->
    receive
        {opened, Claim, Other} -> [{Claim, Other} | opened()]
    after 0 -> []
    end.

free_port(Proto) ->
    {ok, Port} = roadrunner_port_claim:free_port(Proto, 0, []),
    Port.

%% Two claims of one port. Both find it free before either binds, and both
%% bind before either looks again. The second one's later rounds do not bind
%% before the first is done.
tied(Proto, Port, FirstBind, SecondBind) ->
    Test = self(),
    First = claimer(Test, Proto, Port, FirstBind, fun() -> ok end),
    Second = claimer(Test, Proto, Port, SecondBind, fun() ->
        receive
            first_done -> self() ! first_done
        end
    end),
    [
        begin
            _ = [
                receive
                    {Step, Pid} -> ok
                end
             || Pid <- [First, Second]
            ],
            _ = [Pid ! {go_on, Step} || Pid <- [First, Second]]
        end
     || Step <- [found_free, bound]
    ],
    FirstResult = result(First),
    Second ! first_done,
    SecondResult = result(Second),
    _ = [Pid ! stop || Pid <- [First, Second]],
    {FirstResult, SecondResult}.

%% Claims in a process of its own, which keeps the socket until told to stop.
claimer(Test, Proto, Port, Bind, Later) ->
    spawn_link(fun() ->
        Open = fun(Free) ->
            case put(bound, true) of
                undefined ->
                    ok = meet(Test, found_free),
                    Socket = open(Proto, Free, Bind),
                    ok = meet(Test, bound),
                    Socket;
                true ->
                    _ = Later(),
                    open(Proto, Free, Bind)
            end
        end,
        Test ! {result, self(), roadrunner_port_claim:claim(Proto, Port, Bind, Open)},
        receive
            stop -> ok
        end
    end).

meet(Test, Step) ->
    Test ! {Step, self()},
    receive
        {go_on, Step} -> ok
    end.

result(Pid) ->
    receive
        {result, Pid, Result} -> Result
    end.

%% A claim that finds `Lines(Port, Inode)` in the list once it has bound its
%% socket, `Inode` being the socket's own.
claim_with_list(Config, Lines) ->
    Dir = proc_dir(Config),
    Open = fun(Free) ->
        {ok, Socket} = open(tcp, Free, []),
        {ok, Fd} = inet:getfd(Socket),
        {ok, "socket:[" ++ Inode} = file:read_link("/proc/self/fd/" ++ integer_to_list(Fd)),
        ok = write_list(Dir, Lines(Free, list_to_integer(lists:droplast(Inode)))),
        {ok, Socket}
    end,
    Result = roadrunner_port_claim:claim(tcp, 0, [], Open),
    _ = [ok = inet:close(Claim) || {ok, _Port, Claim} <- [Result]],
    Result.

%% A directory like `/proc/self`, its list of TCP sockets empty, on a system
%% without IPv6.
proc_dir(Config) ->
    Dir = filename:join(
        ?config(priv_dir, Config), integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = filelib:ensure_path(filename:join(Dir, "net")),
    ok = file:make_symlink("/proc/self/fd", filename:join(Dir, "fd")),
    ok = write_list(Dir, []),
    ok = persistent_term:put(?PROC, Dir),
    Dir.

write_list(Dir, Lines) ->
    Header =
        ~"  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n",
    file:write_file(filename:join([Dir, "net", "tcp"]), [Header | Lines]).

line(State, Port, Inode) ->
    io_lib:format(
        "   0: 0100007F:~4.16.0B 00000000:0000 ~s 00000000:00000000 00:00000000 00000000  1000"
        "        0 ~b 1 0000000000000000 100 0 0 10 0\n",
        [Port, State, Inode]
    ).
