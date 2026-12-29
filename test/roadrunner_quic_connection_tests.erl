-module(roadrunner_quic_connection_tests).

-include_lib("eunit/include/eunit.hrl").
-include("../include/roadrunner_quic.hrl").

-define(CONN, roadrunner_quic_connection).
-define(TC, roadrunner_quic_test_client).
-define(FINISHED, 20).

%% A fixed client DCID (the server's routing id) and an 8-byte server SCID
%% (matching the server's fixed ?SCID_LEN).
-define(DCID, <<1, 2, 3, 4, 5, 6, 7, 8>>).
-define(SCID, <<8, 7, 6, 5, 4, 3, 2, 1>>).

%% Each case spawns a fresh shell over a pair of loopback sockets: the
%% server socket the shell sends on, and a client socket bound so the
%% shell's datagrams land where the test can read them.
shell_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun handshake_completes/1,
        fun issued_connection_id_routes_to_shell/1,
        fun send_data_round_trip/1,
        fun large_response_goes_out_in_steps/1,
        fun waiting_responses_go_out_together/1,
        fun large_response_does_not_wait_for_others/1,
        fun waiting_datagrams_are_answered_together/1,
        fun a_batch_has_a_limit/1,
        fun datagram_from_another_address_is_answered_there/1,
        fun handshake_ends_before_what_waits_behind_it/1,
        fun peer_close_terminates_shell/1,
        fun datagrams_count_until_they_are_taken/1,
        fun peername_round_trip/1,
        fun migration_follows_new_address/1,
        fun set_owner_emits_connected/1,
        fun system_message_handled/1,
        fun unsupported_call_replies/1,
        fun cast_ignored/1,
        fun stray_message_ignored/1,
        fun crash_shows_none_of_its_state/1,
        fun stale_timer_fire_ignored/1,
        fun later_deadline_keeps_armed_timer/1,
        fun earlier_deadline_rearms_timer/1,
        fun early_fire_rearms_for_deadline/1,
        fun loss_timer_fires/1
    ]}.

setup() ->
    {ok, ServerSocket} = roadrunner_quic_socket:open(0),
    {ok, ClientSocket} = roadrunner_quic_socket:open(0),
    {ok, {_Ip, ClientPort}} = roadrunner_quic_socket:sockname(ClientSocket),
    Peer = {{127, 0, 0, 1}, ClientPort},
    {Registry, Settings, Ctx} = config(),
    Backlog = roadrunner_quic_backlog:new(),
    {ok, Shell} = ?CONN:start(
        ServerSocket, Registry, Settings, Peer, ?DCID, ?SCID, ?SCID, false, Backlog, #{}
    ),
    #{
        shell => Shell,
        peer => Peer,
        client => ClientSocket,
        server => ServerSocket,
        ctx => Ctx,
        registry => Registry,
        backlog => Backlog
    }.

cleanup(#{shell := Shell, client := ClientSocket, server := ServerSocket}) ->
    exit(Shell, kill),
    ok = roadrunner_quic_socket:close(ClientSocket),
    ok = roadrunner_quic_socket:close(ServerSocket).

%% =============================================================================
%% A full handshake driven over real sockets reaches HANDSHAKE_DONE.
%% =============================================================================

handshake_completes(#{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}) ->
    fun() ->
        {_ClientApSecret, ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
        AppFrames = ?TC:frames(
            recv_all(ClientSocket),
            application,
            #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
            byte_size(?DCID)
        ),
        ?assert(lists:member(handshake_done, AppFrames))
    end.

%% The spare connection id the core issues on confirmation routes to the shell
%% in the registry (RFC 9000 §5.1.1), and stops routing once the client
%% retires it (§19.16), while its replacement takes over. A client id's
%% stateless reset token routes to the shell too (§10.3.1), until the id is
%% retired. All of them count for the one backlog of the shell.
issued_connection_id_routes_to_shell(#{
    shell := Shell,
    peer := Peer,
    client := ClientSocket,
    ctx := Ctx,
    registry := Registry,
    backlog := Backlog
}) ->
    fun() ->
        {ClientApSecret, ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
        ServerKeys = #{
            application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)
        },
        [{new_connection_id, 1, 0, CID1, _}] = new_cids(
            ?TC:frames(recv_all(ClientSocket), application, ServerKeys, byte_size(?DCID))
        ),
        ?assertEqual({ok, Shell, Backlog}, roadrunner_quic_cid_registry:lookup(Registry, CID1)),
        Retire = ?TC:seal(
            application,
            0,
            roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientApSecret),
            [{retire_connection_id, 1}],
            ?DCID,
            ?SCID
        ),
        Shell ! {quic_datagram, Peer, Retire},
        [{new_connection_id, 2, 0, CID2, _}] = new_cids(
            ?TC:frames(recv_all(ClientSocket), application, ServerKeys, byte_size(?DCID))
        ),
        ?assertEqual(error, roadrunner_quic_cid_registry:lookup(Registry, CID1)),
        ?assertEqual({ok, Shell, Backlog}, roadrunner_quic_cid_registry:lookup(Registry, CID2)),
        ClientKeys = roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientApSecret),
        Spare = ?TC:seal(
            application,
            1,
            ClientKeys,
            [{new_connection_id, 1, 0, <<21:64>>, <<1:128>>}],
            ?DCID,
            ?SCID
        ),
        Shell ! {quic_datagram, Peer, Spare},
        true = still_running(Shell),
        ?assertEqual(
            {ok, Shell, Backlog}, roadrunner_quic_cid_registry:lookup_reset(Registry, <<1:128>>)
        ),
        Next = ?TC:seal(
            application,
            2,
            ClientKeys,
            [{new_connection_id, 2, 2, <<22:64>>, <<2:128>>}],
            ?DCID,
            ?SCID
        ),
        Shell ! {quic_datagram, Peer, Next},
        true = still_running(Shell),
        ?assertEqual(error, roadrunner_quic_cid_registry:lookup_reset(Registry, <<1:128>>)),
        ?assertEqual(
            {ok, Shell, Backlog}, roadrunner_quic_cid_registry:lookup_reset(Registry, <<2:128>>)
        )
    end.

%% A stream write round-trips through the shell: {quic_send, ...} is answered
%% with {quic_reply, Ref, ok} and the data goes out as a 1-RTT STREAM frame.
send_data_round_trip(#{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}) ->
    fun() ->
        {_ClientApSecret, ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
        Ref = make_ref(),
        Shell ! {quic_send, self(), Ref, 0, ~"hello", true},
        receive
            {quic_reply, Ref, ok} -> ok
        after 1000 ->
            erlang:error(no_reply)
        end,
        Frames = ?TC:frames(
            recv_all(ClientSocket),
            application,
            #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
            byte_size(?DCID)
        ),
        ?assert(lists:member({stream, 0, 0, ~"hello", true}, Frames))
    end.

%% As the client's acknowledgments open the congestion window, more and more of
%% a large response goes out for each: 32 packets to the socket at a time, and
%% all of it without another message.
large_response_goes_out_in_steps(
    #{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}
) ->
    {timeout, 20, fun() ->
        {ClientApSecret, ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
        Shell !
            {quic_datagram, Peer, app_datagram([{stream, 0, 0, ~"r", true}], 0, ClientApSecret)},
        _HandshakeDone = recv_all(ClientSocket),
        MFA = {roadrunner_quic_socket, send_batch, 4},
        1 = erlang:trace_pattern(MFA, true, []),
        1 = erlang:trace(Shell, true, [call]),
        Shell ! {quic_send_final, 0, binary:copy(~"x", 300000)},
        Received = acknowledging(1, Shell, Peer, ClientSocket, ClientApSecret, ServerApSecret),
        ?assertEqual(300000, Received),
        true = still_running(Shell),
        1 = erlang:trace(Shell, false, [call]),
        _ = erlang:trace_pattern(MFA, false, []),
        Delivered = erlang:trace_delivered(Shell),
        receive
            {trace_delivered, Shell, Delivered} -> ok
        end,
        ?assertEqual(32, lists:max(batches(Shell)))
    end}.

%% The bytes of the response that reach a client that acknowledges all it gets.
acknowledging(PN, Shell, Peer, ClientSocket, ClientApSecret, ServerApSecret) ->
    Keys = #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
    Packets = [
        Packet
     || Datagram <- recv_all(ClientSocket),
        {ok, Packet} <- roadrunner_quic_recv:datagram(Datagram, byte_size(?DCID), Keys, #{})
    ],
    Frames = lists:append([Packet || #quic_decoded{frames = Packet} <- Packets]),
    Bytes = lists:sum([byte_size(Data) || {stream, 0, _, Data, _} <- Frames]),
    case [Fin || {stream, 0, _, _, true = Fin} <- Frames] of
        [] ->
            Largest = lists:max([N || #quic_decoded{pn = N} <- Packets]),
            Ack = [{ack, Largest, 0, Largest, [], undefined}],
            Shell ! {quic_datagram, Peer, app_datagram(Ack, PN, ClientApSecret)},
            Bytes +
                acknowledging(PN + 1, Shell, Peer, ClientSocket, ClientApSecret, ServerApSecret);
        [true] ->
            Bytes
    end.

batches(Shell) ->
    receive
        {trace, Shell, call, {_, _, [_Socket, _Ip, _Port, Datagrams]}} ->
            [length(Datagrams) | batches(Shell)]
    after 0 -> []
    end.

%% Final writes that wait in the mailbox share a send pass, 64 at most: the
%% first ones do not wait for all the others.
waiting_responses_go_out_together(
    #{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}
) ->
    fun() ->
        ServerApSecret = with_requests(70, Shell, Peer, ClientSocket, Ctx),
        Counted = counted(Shell, fun() ->
            ok = queue_finals(Shell, [{4 * N, ~"x"} || N <- lists:seq(0, 69)])
        end),
        ?assertEqual(
            [[4 * N || N <- lists:seq(0, 63)], [4 * N || N <- lists:seq(64, 69)]],
            streams_by_datagram(ClientSocket, ServerApSecret)
        ),
        ?assertEqual([64, 6], Counted)
    end.

%% Nor does one that is large. Its last packet has room for the next one, which
%% is not there yet when it goes out.
large_response_does_not_wait_for_others(
    #{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}
) ->
    fun() ->
        ServerApSecret = with_requests(3, Shell, Peer, ClientSocket, Ctx),
        MFA = {roadrunner_quic_conn_state, handle_send_finals, 3},
        1 = erlang:trace_pattern(MFA, true, []),
        1 = erlang:trace(Shell, true, [call]),
        Large = binary:copy(~"x", 65536),
        ok = queue_finals(Shell, [{0, ~"a"}, {4, Large}, {8, ~"b"}]),
        [First | _] = streams_by_datagram(ClientSocket, ServerApSecret),
        ?assertEqual([0, 4], First),
        Together = fun() ->
            receive
                {trace, Shell, call, {_, _, [Finals | _]}} -> [Sid || {Sid, _} <- Finals]
            after 1000 -> error(no_send)
            end
        end,
        ?assertEqual([[0, 4], [8]], [Together(), Together()]),
        _ = erlang:trace_pattern(MFA, false, []),
        ok
    end.

%% A client that has finished its handshake and made `N` requests. Returns the
%% server's secret for what comes back.
with_requests(N, Shell, Peer, ClientSocket, Ctx) ->
    {ClientApSecret, ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
    Requests = [{stream, 4 * I, 0, ~"r", true} || I <- lists:seq(0, N - 1)],
    Shell ! {quic_datagram, Peer, app_datagram(Requests, 0, ClientApSecret)},
    _HandshakeDone = recv_all(ClientSocket),
    ServerApSecret.

%% How many messages the shell counts at a time (`roadrunner_busy_heap`) while
%% it handles those `Fun` sends it.
counted(Shell, Fun) ->
    MFA = {roadrunner_busy_heap, count, 2},
    {module, _} = code:ensure_loaded(roadrunner_busy_heap),
    1 = erlang:trace_pattern(MFA, true, [local]),
    1 = erlang:trace(Shell, true, [call]),
    Fun(),
    true = still_running(Shell),
    1 = erlang:trace(Shell, false, [call]),
    _ = erlang:trace_pattern(MFA, false, [local]),
    Delivered = erlang:trace_delivered(Shell),
    receive
        {trace_delivered, Shell, Delivered} -> calls(Shell)
    end.

calls(Shell) ->
    receive
        {trace, Shell, call, {_, _, [Messages | _]}} -> [Messages | calls(Shell)]
    after 0 -> []
    end.

app_datagram(Frames, PN, ClientApSecret) ->
    Keys = roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientApSecret),
    ?TC:seal(application, PN, Keys, Frames, ?DCID, ?SCID).

%% Have the final writes wait in the shell's mailbox, all of them before it
%% takes the first.
queue_finals(Shell, Finals) ->
    true = erlang:suspend_process(Shell),
    _ = [Shell ! {quic_send_final, Sid, IoData} || {Sid, IoData} <- Finals],
    true = erlang:resume_process(Shell),
    ok.

%% The streams with a frame in each 1-RTT datagram that comes, but for those
%% that hold none (an ACK, a MAX_STREAMS).
streams_by_datagram(Socket, ServerApSecret) ->
    Keys = #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
    [
        Streams
     || Datagram <- recv_all(Socket),
        Frames <- [?TC:frames([Datagram], application, Keys, byte_size(?DCID))],
        [_ | _] = Streams <- [[Sid || {stream, Sid, _, _, _} <- Frames]]
    ].
%% Datagrams that wait in the mailbox are processed before anything is sent,
%% so the first ACK covers them all, not the first two.
waiting_datagrams_are_answered_together(
    #{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}
) ->
    fun() ->
        {ClientApSecret, ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
        _HandshakeDone = recv_all(ClientSocket),
        ok = queue(Shell, [
            {Peer, app_datagram([ping], PN, ClientApSecret)}
         || PN <- lists:seq(0, 4)
        ]),
        ?assertMatch([{ack, 4, _, 4, [], _} | _], acks(ClientSocket, ServerApSecret))
    end.

%% 16 at most: the acknowledgment of the first ones does not wait for all the
%% others.
a_batch_has_a_limit(#{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}) ->
    fun() ->
        {ClientApSecret, ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
        _HandshakeDone = recv_all(ClientSocket),
        Counted = counted(Shell, fun() ->
            ok = queue(Shell, [
                {Peer, app_datagram([ping], PN, ClientApSecret)}
             || PN <- lists:seq(0, 19)
            ])
        end),
        ?assertMatch(
            [{ack, 15, _, 15, [], _}, {ack, 19, _, 19, [], _} | _],
            acks(ClientSocket, ServerApSecret)
        ),
        ?assertMatch([16, 4 | _], Counted)
    end.

%% RFC 9000 §8.2.2: a PATH_CHALLENGE is answered on the path it came by, so one
%% that waits among the client's own datagrams is not answered with them.
datagram_from_another_address_is_answered_there(
    #{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}
) ->
    fun() ->
        {ClientApSecret, ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
        _HandshakeDone = recv_all(ClientSocket),
        {ok, OtherSocket} = roadrunner_quic_socket:open(0),
        {ok, {_Ip, OtherPort}} = roadrunner_quic_socket:sockname(OtherSocket),
        Other = {{127, 0, 0, 1}, OtherPort},
        %% A spare connection id, which the answer is addressed with.
        Spare = {new_connection_id, 1, 0, <<21:64>>, <<1:128>>},
        ok = queue(Shell, [
            {Peer, app_datagram([Spare], 0, ClientApSecret)},
            {Other, app_datagram([{path_challenge, ~"12345678"}], 1, ClientApSecret)},
            {Peer, app_datagram([ping], 2, ClientApSecret)}
        ]),
        Responses = fun(Socket) ->
            [Data || {path_response, Data} <- app_frames(recv_all(Socket), ServerApSecret)]
        end,
        ?assertEqual([~"12345678"], Responses(OtherSocket)),
        ?assertEqual([], Responses(ClientSocket)),
        ok = roadrunner_quic_socket:close(OtherSocket)
    end.

%% A request and a close that wait behind the client's Finished are not taken
%% together with it: the owner hears of the handshake, then of the request,
%% then of the close.
handshake_ends_before_what_waits_behind_it(
    #{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}
) ->
    fun() ->
        Shell ! {quic_call, self(), make_ref(), {set_owner, self()}},
        {Finished, ClientApSecret} = client_finished(Shell, Peer, ClientSocket, Ctx),
        Close = {connection_close, transport, 0, 0, <<>>},
        ok = queue(Shell, [
            {Peer, Finished},
            {Peer, app_datagram([{stream, 0, 0, ~"hi", true}], 0, ClientApSecret)},
            {Peer, app_datagram([Close], 1, ClientApSecret)}
        ]),
        ?assertEqual(
            [{connected, ~"h3"}, {stream_data, 0, ~"hi", true}],
            events_until_closed(Shell)
        )
    end.

%% What the owner hears before the connection's `{closed, _}`.
events_until_closed(Shell) ->
    receive
        {quic, Shell, {closed, {peer, 0}}} -> [];
        {quic, Shell, Event} -> [Event | events_until_closed(Shell)]
    after 1000 ->
        erlang:error(no_closed_event)
    end.

%% Have `Datagrams` wait in the shell's mailbox, all of them before it takes
%% the first.
queue(Shell, Datagrams) ->
    true = erlang:suspend_process(Shell),
    _ = [Shell ! {quic_datagram, From, Datagram} || {From, Datagram} <- Datagrams],
    true = erlang:resume_process(Shell),
    ok.

acks(Socket, ServerApSecret) ->
    [Ack || {ack, _, _, _, _, _} = Ack <- app_frames(recv_all(Socket), ServerApSecret)].

app_frames(Datagrams, ServerApSecret) ->
    Keys = #{application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)},
    ?TC:frames(Datagrams, application, Keys, byte_size(?DCID)).

%% A peer CONNECTION_CLOSE emits {closed, _} to the owner immediately, lingers in
%% draining for ~3x PTO (RFC 9000 §10.2), then terminates the shell cleanly (a
%% normal proc_lib exit, not a crash). The close also acks the server's
%% HANDSHAKE_DONE so a real RTT sample collapses the drain to tens of ms, the way
%% an established connection that exchanged data drains.
peer_close_terminates_shell(#{
    shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx, registry := Registry
}) ->
    {timeout, 10, fun() ->
        {ClientApSecret, ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
        ServerKeys = #{
            application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)
        },
        [{new_connection_id, 1, 0, CID1, _}] = new_cids(
            ?TC:frames(recv_all(ClientSocket), application, ServerKeys, byte_size(?DCID))
        ),
        ?assertMatch({ok, Shell, _}, roadrunner_quic_cid_registry:lookup(Registry, CID1)),
        %% Install self as owner (handshake already done, so {connected, _}
        %% comes back immediately) to receive the {closed, _} event.
        Ref = make_ref(),
        Shell ! {quic_call, self(), Ref, {set_owner, self()}},
        receive
            {quic_reply, Ref, ok} -> ok
        after 1000 ->
            erlang:error(no_reply)
        end,
        receive
            {quic, Shell, {connected, _}} -> ok
        after 1000 ->
            erlang:error(no_connected_event)
        end,
        Close = ?TC:seal(
            application,
            0,
            roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientApSecret),
            [
                {ack, 0, 0, 0, [], undefined},
                {new_connection_id, 1, 0, <<21:64>>, <<1:128>>},
                {connection_close, transport, 0, 0, <<>>}
            ],
            ?DCID,
            ?SCID
        ),
        Shell ! {quic_datagram, Peer, Close},
        receive
            {quic, Shell, {closed, {peer, 0}}} -> ok
        after 1000 ->
            erlang:error(no_closed_event)
        end,
        wait_dead(Shell, 150),
        %% The closed shell removed its own routing rows on the way out, the
        %% client's stateless reset token included.
        ?assertEqual(error, roadrunner_quic_cid_registry:lookup(Registry, CID1)),
        ?assertEqual(error, roadrunner_quic_cid_registry:lookup_reset(Registry, <<1:128>>))
    end}.

%% A datagram counts as waiting until the shell takes it from its mailbox,
%% whatever becomes of it then: one it reads, one it can't open, and those
%% that close the connection and come while it closes.
datagrams_count_until_they_are_taken(#{
    shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx, backlog := Backlog
}) ->
    fun() ->
        {ClientApSecret, _ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
        true = still_running(Shell),
        ClientKeys = roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientApSecret),
        Packet = fun(PN, Frame) ->
            ?TC:seal(application, PN, ClientKeys, [Frame], ?DCID, ?SCID)
        end,
        %% The handshake's own datagrams came by themselves here, uncounted.
        Before = atomics:get(Backlog, 1),
        Crowd = roadrunner_quic_backlog:crowd(1048576, 1),
        Come = fun(Datagram) ->
            ok = roadrunner_quic_backlog:admit(byte_size(Datagram), Shell, Backlog, Crowd),
            ?assert(atomics:get(Backlog, 1) >= Before + byte_size(Datagram)),
            Shell ! {quic_datagram, Peer, Datagram}
        end,
        Taken = fun() ->
            true = still_running(Shell),
            ?assertEqual(Before, atomics:get(Backlog, 1))
        end,
        %% Twenty that wait together.
        true = erlang:suspend_process(Shell),
        _ = [Come(Packet(PN, ping)) || PN <- lists:seq(1, 20)],
        true = erlang:resume_process(Shell),
        ok = Taken(),
        lists:foreach(
            fun(Datagram) ->
                _ = Come(Datagram),
                ok = Taken()
            end,
            [
                Packet(21, ping),
                <<16#40, ?DCID/binary, 0:(1191 * 8)>>,
                <<>>,
                Packet(22, {connection_close, transport, 0, 0, <<>>}),
                Packet(23, ping)
            ]
        )
    end.

%% A synchronous peername control call round-trips through the shell.
peername_round_trip(#{shell := Shell, peer := Peer}) ->
    fun() ->
        Ref = make_ref(),
        Shell ! {quic_call, self(), Ref, peername},
        receive
            {quic_reply, Ref, Result} -> ?assertEqual({ok, Peer}, Result)
        after 1000 ->
            erlang:error(no_reply)
        end
    end.

%% RFC 9000 §9.3: a non-probing packet from a new address moves the shell's
%% sends there ({migrate, _}), while the old path gets its own challenge as a
%% probing packet sent to it ({send_to, _, _}, §9.3.3).
migration_follows_new_address(#{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}) ->
    fun() ->
        {ClientApSecret, ServerApSecret} = do_handshake(Shell, Peer, ClientSocket, Ctx),
        _HandshakeDone = recv_all(ClientSocket),
        {ok, NewSocket} = roadrunner_quic_socket:open(0),
        {ok, {_Ip, NewPort}} = roadrunner_quic_socket:sockname(NewSocket),
        NewPeer = {{127, 0, 0, 1}, NewPort},
        %% The client still addresses the server's handshake id, as after a
        %% NAT rebinding.
        Ping = ?TC:seal(
            application,
            0,
            roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientApSecret),
            [ping],
            ?SCID,
            ?SCID
        ),
        Shell ! {quic_datagram, NewPeer, Ping},
        ServerKeys = #{
            application => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerApSecret)
        },
        Challenges = fun(Socket) ->
            [D || {path_challenge, D} <- ?TC:frames(recv_all(Socket), application, ServerKeys, 8)]
        end,
        ?assertMatch([_], Challenges(NewSocket)),
        ?assertMatch([_], Challenges(ClientSocket)),
        Ref = make_ref(),
        Shell ! {quic_call, self(), Ref, peername},
        receive
            {quic_reply, Ref, Result} -> ?assertEqual({ok, NewPeer}, Result)
        after 1000 ->
            erlang:error(no_reply)
        end,
        ok = roadrunner_quic_socket:close(NewSocket)
    end.

%% Installing this process as owner on a connected shell emits the once-only
%% {connected, _} event back to it.
set_owner_emits_connected(#{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}) ->
    fun() ->
        _Secrets = do_handshake(Shell, Peer, ClientSocket, Ctx),
        %% do_handshake sent the client Finished before this set_owner, so by
        %% mailbox FIFO the shell is already connected when set_owner runs and
        %% the {connected, _} emit takes the deferred (install_owner) path.
        Ref = make_ref(),
        Shell ! {quic_call, self(), Ref, {set_owner, self()}},
        receive
            {quic_reply, Ref, ok} -> ok
        after 1000 ->
            erlang:error(no_reply)
        end,
        receive
            {quic, Shell, {connected, Alpn}} -> ?assertEqual(~"h3", Alpn)
        after 1000 ->
            erlang:error(no_connected_event)
        end
    end.

%% =============================================================================
%% OTP / stray messages keep the long-lived loop alive.
%% =============================================================================

system_message_handled(#{shell := Shell}) ->
    fun() ->
        %% sys:get_state drives the {system, _, _} clause; the handler state
        %% is opaque, so the assertion is only that the loop resumed.
        _State = sys:get_state(Shell),
        ?assert(is_process_alive(Shell))
    end.

unsupported_call_replies(#{shell := Shell}) ->
    fun() ->
        ?assertEqual({error, not_supported}, gen_server:call(Shell, ping))
    end.

cast_ignored(#{shell := Shell}) ->
    fun() ->
        ok = gen_server:cast(Shell, anything),
        ?assert(still_running(Shell))
    end.

stray_message_ignored(#{shell := Shell}) ->
    fun() ->
        Shell ! some_stray_message,
        ?assert(still_running(Shell))
    end.

crash_shows_none_of_its_state(#{shell := Shell}) ->
    fun() -> crash(Shell) end.

%% It wakes in a function of its own, which has to know what not to show too.
crash_after_hibernation_shows_none_of_its_state_test() ->
    {ok, Socket} = roadrunner_quic_socket:open(0),
    {Registry, Settings, _Ctx} = config(),
    {ok, Shell} = ?CONN:start(
        Socket,
        Registry,
        Settings,
        {{127, 0, 0, 1}, 9},
        ?DCID,
        ?SCID,
        ?SCID,
        false,
        roadrunner_quic_backlog:new(),
        #{hibernate_after => 1}
    ),
    ok = until_hibernated(Shell, 200),
    ok = crash(Shell),
    ok = roadrunner_quic_socket:close(Socket).

until_hibernated(Pid, Tries) when Tries > 0 ->
    case process_info(Pid, current_function) of
        {current_function, {_, hibernate, _}} ->
            ok;
        {current_function, _} ->
            timer:sleep(10),
            until_hibernated(Pid, Tries - 1)
    end.

%% By a call that nothing in the core takes: the state is an argument of what
%% fails, and with it the keys of the connection.
crash(Shell) ->
    Mon = monitor(process, Shell),
    Shell ! {quic_call, self(), make_ref(), no_such_call},
    receive
        {'DOWN', Mon, process, Shell, Reason} ->
            {function_clause, [{roadrunner_quic_conn_state, _, _, _} | _] = Stack} = Reason,
            ?assertEqual([], [Args || {_, _, Args, _} <- Stack, is_list(Args)])
    after 5000 -> error(still_running)
    end.

%% =============================================================================
%% Timers.
%% =============================================================================

stale_timer_fire_ignored(#{shell := Shell}) ->
    fun() ->
        %% A timer fire whose ref is not the armed one is dropped.
        Shell ! {timeout, make_ref(), ?CONN},
        ?assert(still_running(Shell))
    end.

%% The shell's timer fields, read through sys (#shell{timer, deadline}).
timer_state(Shell) ->
    State = sys:get_state(Shell),
    {element(5, State), element(6, State)}.

%% Feed the ClientHello so the shell sends its flight and arms a PTO.
start_handshake(Shell, Peer, ClientSocket, Ctx) ->
    {InitialDatagram, _ClientHelloFramed} = client_hello(Ctx),
    Shell ! {quic_datagram, Peer, InitialDatagram},
    _Flight = recv_all(ClientSocket),
    InitialDatagram.

later_deadline_keeps_armed_timer(#{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}) ->
    fun() ->
        %% A deadline at or after the armed time leaves the timer running: a
        %% duplicate Initial moves the PTO deadline no earlier, and the armed
        %% timer and its time stay the same.
        InitialDatagram = start_handshake(Shell, Peer, ClientSocket, Ctx),
        {{TRef, ArmedAt}, {pto, _}} = timer_state(Shell),
        Shell ! {quic_datagram, Peer, InitialDatagram},
        {Timer, {pto, AtMs}} = timer_state(Shell),
        ?assertEqual({TRef, ArmedAt}, Timer),
        ?assert(AtMs >= ArmedAt)
    end.

earlier_deadline_rearms_timer(#{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}) ->
    fun() ->
        %% With the timer armed far in the future, a nearer deadline cancels
        %% it and arms a new one at the deadline.
        InitialDatagram = start_handshake(Shell, Peer, ClientSocket, Ctx),
        {{TRef, _ArmedAt}, _} = timer_state(Shell),
        Far = erlang:monotonic_time(millisecond) + 3600000,
        _ = sys:replace_state(Shell, fun(State) -> setelement(5, State, {TRef, Far}) end),
        Shell ! {quic_datagram, Peer, InitialDatagram},
        {{TRef1, ArmedAt1}, {pto, AtMs}} = timer_state(Shell),
        ?assertNotEqual(TRef, TRef1),
        ?assertEqual(AtMs, ArmedAt1),
        ?assertEqual(false, erlang:read_timer(TRef))
    end.

early_fire_rearms_for_deadline(#{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}) ->
    fun() ->
        %% A timer that fires before the current deadline does not run the
        %% core; it is re-armed for the deadline.
        _ = start_handshake(Shell, Peer, ClientSocket, Ctx),
        {{TRef, _ArmedAt}, {pto, _}} = timer_state(Shell),
        Later = erlang:monotonic_time(millisecond) + 3600000,
        _ = sys:replace_state(Shell, fun(State) -> setelement(6, State, {pto, Later}) end),
        Shell ! {timeout, TRef, ?CONN},
        {{TRef1, ArmedAt1}, Deadline} = timer_state(Shell),
        ?assertNotEqual(TRef, TRef1),
        ?assertEqual(Later, ArmedAt1),
        ?assertEqual({pto, Later}, Deadline)
    end.

loss_timer_fires(#{shell := Shell, peer := Peer, client := ClientSocket, ctx := Ctx}) ->
    {timeout, 10, fun() ->
        %% Feed only the ClientHello so the handshake stalls; the shell sends
        %% its flight and arms a probe timer that fires with no peer response,
        %% driving the armed-ref timer path. The probe timeout is ~1s (initial
        %% RTT 333ms), so wait past it. That the re-arm backs off rather than
        %% busy-spinning is proven in roadrunner_quic_conn_state_tests
        %% (pto_backoff_advances_deadline_test); here we only confirm the shell
        %% handled the fire and stayed alive.
        {InitialDatagram, _ClientHelloFramed} = client_hello(Ctx),
        Shell ! {quic_datagram, Peer, InitialDatagram},
        _Flight = recv_all(ClientSocket),
        timer:sleep(1500),
        ?assert(still_running(Shell))
    end}.

%% =============================================================================
%% Helpers
%% =============================================================================

config() ->
    {Scheme, PrivKey} = ?TC:key_material(),
    {ClientPub, ClientPriv} = ?TC:gen_keypair(),
    Settings = roadrunner_quic_conn_state:settings(
        [~"leaf-cert-der"],
        ?TC:signer(PrivKey),
        ~"h3",
        roadrunner_quic_transport_params:new([
            {initial_max_data, 1048576},
            {initial_max_stream_data_bidi_remote, 262144},
            {initial_max_stream_data_uni, 262144},
            {initial_max_streams_bidi, 100},
            {initial_max_streams_uni, 100}
        ]),
        roadrunner_secret:new(crypto:strong_rand_bytes(32)),
        roadrunner_secret:new(crypto:strong_rand_bytes(32)),
        on_receipt,
        infinity,
        infinity
    ),
    {roadrunner_quic_cid_registry:new(), Settings, #{
        scheme => Scheme,
        client_pub => ClientPub,
        client_priv => ClientPriv
    }}.

client_hello(#{scheme := Scheme, client_pub := ClientPub}) ->
    Framed = ?TC:client_hello_framed(Scheme, ClientPub, ?SCID),
    Datagram = ?TC:seal(
        initial, 0, roadrunner_quic_keys:initial_client(?DCID), [{crypto, 0, Framed}], ?DCID, ?SCID
    ),
    {Datagram, Framed}.

%% Drive the shell to `connected`: feed the ClientHello, derive the schedule
%% from the server's flight, then feed the client Finished. The shell sends
%% HANDSHAKE_DONE (left on the socket for the caller). Returns both
%% application secrets, the server's for decoding the 1-RTT reply.
do_handshake(Shell, Peer, ClientSocket, Ctx) ->
    {Finished, ClientApSecret, ServerApSecret} = finished_datagram(Shell, Peer, ClientSocket, Ctx),
    Shell ! {quic_datagram, Peer, Finished},
    {ClientApSecret, ServerApSecret}.

%% The same up to the client Finished, returned rather than fed.
client_finished(Shell, Peer, ClientSocket, Ctx) ->
    {Finished, ClientApSecret, _} = finished_datagram(Shell, Peer, ClientSocket, Ctx),
    {Finished, ClientApSecret}.

finished_datagram(Shell, Peer, ClientSocket, Ctx) ->
    #{client_priv := ClientPriv} = Ctx,
    {InitialDatagram, ClientHelloFramed} = client_hello(Ctx),
    Shell ! {quic_datagram, Peer, InitialDatagram},
    Flight1 = recv_all(ClientSocket),
    ServerHello = ?TC:crypto_bytes(
        Flight1, initial, #{initial => roadrunner_quic_keys:initial_server(?DCID)}, byte_size(?DCID)
    ),
    ?assertNotEqual(<<>>, ServerHello),
    Shared = crypto:compute_key(ecdh, ?TC:server_hello_key_share(ServerHello), ClientPriv, x25519),
    HandshakeSecret = roadrunner_quic_tls_crypto:handshake_secret(
        sha256, roadrunner_quic_tls_crypto:early_secret(sha256), Shared
    ),
    HelloHash = roadrunner_quic_tls_crypto:transcript_hash(sha256, [ClientHelloFramed, ServerHello]),
    ClientHsSecret = roadrunner_quic_tls_crypto:traffic_secret(
        sha256, client, handshake, HandshakeSecret, HelloHash
    ),
    ServerHsSecret = roadrunner_quic_tls_crypto:traffic_secret(
        sha256, server, handshake, HandshakeSecret, HelloHash
    ),
    Flight = ?TC:crypto_bytes(
        Flight1,
        handshake,
        #{handshake => roadrunner_quic_keys:traffic_keys(aes_128_gcm, ServerHsSecret)},
        byte_size(?DCID)
    ),
    FinishedHash = roadrunner_quic_tls_crypto:transcript_hash(sha256, [
        ClientHelloFramed, ServerHello, Flight
    ]),
    ClientFinishedBody = roadrunner_quic_tls_crypto:verify_data(
        sha256, roadrunner_quic_tls_crypto:finished_key(sha256, ClientHsSecret), FinishedHash
    ),
    ClientFinishedFramed = iolist_to_binary(
        roadrunner_quic_tls_handshake:encode(?FINISHED, ClientFinishedBody)
    ),
    FinishedDatagram = ?TC:seal(
        handshake,
        0,
        roadrunner_quic_keys:traffic_keys(aes_128_gcm, ClientHsSecret),
        [{crypto, 0, ClientFinishedFramed}],
        ?DCID,
        ?SCID
    ),
    MasterSecret = roadrunner_quic_tls_crypto:master_secret(sha256, HandshakeSecret),
    ServerApSecret = roadrunner_quic_tls_crypto:traffic_secret(
        sha256, server, application, MasterSecret, FinishedHash
    ),
    ClientApSecret = roadrunner_quic_tls_crypto:traffic_secret(
        sha256, client, application, MasterSecret, FinishedHash
    ),
    {FinishedDatagram, ClientApSecret, ServerApSecret}.

%% Collect the datagrams the shell sends, from the first one, which may take its
%% time on a busy machine, until a quiet gap (no in-test loss, so the whole
%% flight arrives back to back).
recv_all(Socket) ->
    recv_all(Socket, 2000).

recv_all(Socket, Wait) ->
    case roadrunner_quic_socket:recv(Socket, Wait) of
        {ok, _Peer, Data} -> [Data | recv_all(Socket, 200)];
        {error, timeout} -> []
    end.

new_cids(Frames) ->
    [F || {new_connection_id, _, _, _, _} = F <- Frames].

%% A synchronous round-trip after an async message proves the loop consumed
%% that message (mailbox order) and is still looping.
still_running(Shell) ->
    _State = sys:get_state(Shell),
    is_process_alive(Shell).

%% Poll until the shell process has exited (a clean teardown), failing if it
%% is still alive after the budget of ~20ms ticks.
wait_dead(_Shell, 0) ->
    erlang:error(still_alive);
wait_dead(Shell, N) ->
    case is_process_alive(Shell) of
        false ->
            ok;
        true ->
            timer:sleep(20),
            wait_dead(Shell, N - 1)
    end.
