-module(roadrunner_quic_flow_tests).

-include_lib("eunit/include/eunit.hrl").

-define(M, roadrunner_quic_flow).

%% =============================================================================
%% Initial state.
%% =============================================================================

new_test() ->
    Flow = ?M:new(500, 700),
    ?assertEqual(700, ?M:send_window(Flow)),
    ?assertEqual(500, ?M:recv_window(Flow)),
    ?assertEqual(0, ?M:bytes_sent(Flow)),
    ?assertEqual(0, ?M:bytes_received(Flow)),
    ?assertNot(?M:send_blocked(Flow)).

%% =============================================================================
%% Send side (RFC 9000 §4): bounded by the peer's limit.
%% =============================================================================

send_side_test() ->
    Flow = ?M:new(786432, 1000),
    ?assert(?M:can_send(1000, Flow)),
    ?assertNot(?M:can_send(1001, Flow)),
    {ok, Flow1} = ?M:on_data_sent(400, 5, Flow),
    ?assertEqual(600, ?M:send_window(Flow1)),
    ?assertEqual(400, ?M:bytes_sent(Flow1)),
    ?assertNot(?M:send_blocked(Flow1)),
    {blocked, Flow2} = ?M:on_data_sent(600, 6, Flow1),
    ?assert(?M:send_blocked(Flow2)),
    ?assertEqual(0, ?M:send_window(Flow2)).

%% A received MAX_DATA raises the limit and clears the block; a lower value
%% is ignored (limits only increase).
max_data_raises_and_never_lowers_test() ->
    {blocked, Flow1} = ?M:on_data_sent(1000, 5, ?M:new(786432, 1000)),
    Flow2 = ?M:on_max_data_received(1500, Flow1),
    ?assertNot(?M:send_blocked(Flow2)),
    ?assertEqual(500, ?M:send_window(Flow2)),
    Flow3 = ?M:on_max_data_received(100, Flow2),
    ?assertEqual(500, ?M:send_window(Flow3)).

%% =============================================================================
%% Receive side (RFC 9000 §4.1): an overrun is a flow-control error.
%% =============================================================================

recv_side_rejects_overrun_test() ->
    Flow = ?M:new(1000, 786432),
    {ok, Flow1} = ?M:on_data_received(1000, Flow),
    ?assertEqual(0, ?M:recv_window(Flow1)),
    ?assertEqual(1000, ?M:bytes_received(Flow1)),
    ?assertEqual({error, flow_control_error}, ?M:on_data_received(1, Flow1)),
    ?assertEqual({error, flow_control_error}, ?M:on_data_received(1001, Flow)).

%% A new limit is granted once more than a quarter of the window
%% (1000 - 1000*3/4 = 250) has been consumed; bytes only received do not
%% count.
grant_threshold_test() ->
    Flow = ?M:new(1000, 786432),
    {ok, Received} = ?M:on_data_received(900, Flow),
    ?assertEqual(none, ?M:refill(Received)),
    ?assertEqual(none, ?M:refill(?M:on_data_consumed(250, Received))),
    ?assertMatch({grant, 1251, _}, ?M:refill(?M:on_data_consumed(251, Received))).

grant_extends_window_test() ->
    Flow = ?M:new(1000, 786432),
    {ok, Flow1} = ?M:on_data_received(300, Flow),
    {grant, 1300, Flow2} = ?M:refill(?M:on_data_consumed(300, Flow1)),
    ?assertEqual(1000, ?M:recv_window(Flow2)),
    ?assertEqual(none, ?M:refill(Flow2)).

%% Bytes handed over earn nothing until they are dealt with. Once they would
%% earn a new limit, one mark goes out behind them, and none for what is
%% handed over while it is out.
one_mark_at_the_threshold_test() ->
    {ok, Flow} = ?M:on_data_received(900, ?M:new(1000, 786432)),
    Below = ?M:on_data_handed(250, Flow),
    ?assertEqual(none, ?M:refill(Below)),
    {mark, 251, Marked} = ?M:refill(?M:on_data_handed(1, Below)),
    ?assertEqual(none, ?M:refill(Marked)),
    ?assertEqual(none, ?M:refill(?M:on_data_handed(100, Marked))),
    ?assertMatch({grant, 1251, _}, ?M:refill(?M:on_mark(251, Marked))).

%% What was handed over behind a mark can earn the next limit with nothing
%% more to come, from a peer that is out of credit: it is marked as the
%% first one is back.
mark_back_with_more_handed_test() ->
    {ok, Flow} = ?M:on_data_received(1000, ?M:new(1000, 786432)),
    {mark, 300, Marked} = ?M:refill(?M:on_data_handed(300, Flow)),
    Back = ?M:on_mark(300, ?M:on_data_handed(700, Marked)),
    {grant, 1300, Granted} = ?M:refill(Back),
    {mark, 700, Marked1} = ?M:refill(Granted),
    ?assertMatch({grant, 2000, _}, ?M:refill(?M:on_mark(700, Marked1))).

%% Credit from elsewhere can take what was handed over past the threshold.
consumed_bytes_can_make_a_mark_due_test() ->
    {ok, Flow} = ?M:on_data_received(1000, ?M:new(1000, 786432)),
    Handed = ?M:on_data_handed(200, Flow),
    ?assertEqual(none, ?M:refill(Handed)),
    ?assertMatch({mark, 200, _}, ?M:refill(?M:on_data_consumed(100, Handed))).

sent_at_test() ->
    %% When data last went out, or when some began to wait.
    Flow = ?M:new(1000, 1000),
    ?assertEqual(undefined, ?M:sent_at(Flow)),
    Waiting = ?M:on_wait(-50, Flow),
    ?assertEqual(-50, ?M:sent_at(Waiting)),
    {ok, Sent} = ?M:on_data_sent(10, -20, Waiting),
    ?assertEqual(-20, ?M:sent_at(Sent)),
    {blocked, Blocked} = ?M:on_data_sent(990, -10, Sent),
    ?assertEqual(-10, ?M:sent_at(?M:on_max_data_received(2000, Blocked))).
