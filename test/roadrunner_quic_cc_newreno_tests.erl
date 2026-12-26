-module(roadrunner_quic_cc_newreno_tests).

-include_lib("eunit/include/eunit.hrl").

-define(M, roadrunner_quic_cc_newreno).
%% More in flight than any window here: the window is in full use.
-define(FULL, 1000000).

%% =============================================================================
%% Initial state (RFC 9002 §7.2).
%% =============================================================================

new_test() ->
    Cc = ?M:new(),
    ?assertEqual(12000, ?M:cwnd(Cc)),
    ?assertEqual(infinity, ?M:ssthresh(Cc)),
    ?assert(?M:in_slow_start(Cc)),
    ?assert(?M:can_send(0, Cc)),
    ?assert(?M:can_send(11999, Cc)),
    ?assertNot(?M:can_send(12000, Cc)).

%% =============================================================================
%% Window growth (RFC 9002 §7.3.1).
%% =============================================================================

slow_start_grows_by_acked_bytes_test() ->
    Cc = ?M:on_packets_acked([{0, 1200}], ?FULL, ?M:new()),
    ?assertEqual(13200, ?M:cwnd(Cc)),
    ?assert(?M:in_slow_start(Cc)).

congestion_avoidance_grows_by_one_datagram_per_window_test() ->
    %% After a loss the window leaves slow start; growth is
    %% max_datagram_size * acked div cwnd = 1200 * 1200 div 6600 = 218.
    AfterLoss = ?M:on_congestion_event(5, 100, ?M:on_packets_acked([{0, 1200}], ?FULL, ?M:new())),
    ?assertEqual(6600, ?M:cwnd(AfterLoss)),
    ?assertNot(?M:in_slow_start(AfterLoss)),
    Grown = ?M:on_packets_acked([{200, 1200}], ?FULL, AfterLoss),
    ?assertEqual(6818, ?M:cwnd(Grown)).

%% =============================================================================
%% Congestion recovery (RFC 9002 §7.3.2).
%% =============================================================================

congestion_event_halves_window_test() ->
    Cc = ?M:on_congestion_event(5, 100, ?M:on_packets_acked([{0, 1200}], ?FULL, ?M:new())),
    ?assertEqual(6600, ?M:cwnd(Cc)),
    ?assertEqual(6600, ?M:ssthresh(Cc)).

%% A second loss from a packet sent within the recovery period is ignored;
%% one sent after it starts a new reduction.
recovery_period_deduplicates_loss_test() ->
    Cc = ?M:on_congestion_event(5, 100, ?M:on_packets_acked([{0, 1200}], ?FULL, ?M:new())),
    Same = ?M:on_congestion_event(50, 200, Cc),
    ?assertEqual(6600, ?M:cwnd(Same)),
    Newer = ?M:on_congestion_event(150, 200, Cc),
    ?assertEqual(3300, ?M:cwnd(Newer)).

%% A packet sent before the recovery period began does not grow the window.
no_growth_during_recovery_test() ->
    Cc = ?M:on_congestion_event(5, 100, ?M:on_packets_acked([{0, 1200}], ?FULL, ?M:new())),
    Held = ?M:on_packets_acked([{50, 1200}], ?FULL, Cc),
    ?assertEqual(6600, ?M:cwnd(Held)).

%% RFC 9002 Appendix B.5 looks at each acknowledged packet: of an ACK for some
%% sent before the recovery period, at its start and after it, only the last
%% count.
ack_across_the_start_of_recovery_test() ->
    Cc = ?M:on_congestion_event(5, 100, ?M:on_packets_acked([{0, 1200}], ?FULL, ?M:new())),
    Acked = [{120, 1200}, {101, 1000}, {100, 1200}, {99, 1200}],
    ?assertEqual(6600 + 1200 * 2200 div 6600, ?M:cwnd(?M:on_packets_acked(Acked, ?FULL, Cc))).

%% Repeated losses floor the window at the minimum (2 * max_datagram_size).
minimum_window_floor_test() ->
    Cc0 = ?M:new(),
    Cc1 = ?M:on_congestion_event(10, 10, Cc0),
    Cc2 = ?M:on_congestion_event(20, 20, Cc1),
    Cc3 = ?M:on_congestion_event(30, 30, Cc2),
    ?assertEqual(1500, ?M:ssthresh(Cc3)),
    ?assertEqual(2400, ?M:cwnd(Cc3)).

%% =============================================================================
%% Persistent congestion (RFC 9002 §7.6).
%% =============================================================================

%% Persistent congestion collapses the window to the minimum and ends the
%% recovery period (Appendix B.8): the threshold from the congestion event
%% stays, and the next acknowledgement grows the window in slow start even
%% for a packet sent before the event.
persistent_congestion_collapses_window_test() ->
    Lost = ?M:on_congestion_event(5, 100, ?M:on_packets_acked([{0, 1200}], ?FULL, ?M:new())),
    Cc = ?M:on_persistent_congestion(Lost),
    ?assertEqual(2400, ?M:cwnd(Cc)),
    ?assertEqual(6600, ?M:ssthresh(Cc)),
    ?assert(?M:in_slow_start(Cc)),
    ?assertEqual(3600, ?M:cwnd(?M:on_packets_acked([{50, 1200}], ?FULL, Cc))).

%% RFC 9000 §9.4: a new path's controller starts from the initial window,
%% and the packets sent on the old path, before the reset, neither grow it
%% when acknowledged nor shrink it when lost; a later packet's do.
new_path_test() ->
    Cc = ?M:new_path(100),
    ?assertEqual(12000, ?M:cwnd(Cc)),
    ?assertEqual(Cc, ?M:on_packets_acked([{90, 1200}], ?FULL, Cc)),
    ?assertEqual(Cc, ?M:on_congestion_event(100, 150, Cc)),
    ?assertEqual(13200, ?M:cwnd(?M:on_packets_acked([{110, 1200}], ?FULL, Cc))),
    %% Also when one ACK is for packets on both.
    Both = [{110, 1200} | lists:duplicate(400, {90, 1200})],
    ?assertEqual(13200, ?M:cwnd(?M:on_packets_acked(Both, ?FULL, Cc))).

%% RFC 9002 §7.8: a window that is not in use is not grown, however many
%% acknowledgments come.
barely_used_window_is_held_test_() ->
    AckedOneByOne = fun(InFlight, Cc) ->
        lists:foldl(
            fun(_, Acc) -> ?M:on_packets_acked([{200, 1200}], InFlight, Acc) end,
            Cc,
            lists:seq(1, 1000)
        )
    end,
    Avoidance = ?M:on_congestion_event(5, 100, ?M:new()),
    [
        ?_assertEqual(12000, ?M:cwnd(AckedOneByOne(1200, ?M:new()))),
        ?_assertEqual(6000, ?M:cwnd(AckedOneByOne(1200, Avoidance))),
        %% From half the window on it is in use, and grows until it is not.
        ?_assertEqual(13200, ?M:cwnd(AckedOneByOne(6000, ?M:new())))
    ].
