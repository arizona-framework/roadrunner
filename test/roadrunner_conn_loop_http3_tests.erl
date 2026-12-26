-module(roadrunner_conn_loop_http3_tests).
-moduledoc """
Unit tests for the pure request-stream frame folding + frame-sequence
state machine in `roadrunner_conn_loop_http3` (the live connection
paths are covered end-to-end by `roadrunner_http3_SUITE`).

The connection-error codes asserted here are RFC 9114 §8.1 values:
`16#0105` = H3_FRAME_UNEXPECTED, `16#0106` = H3_FRAME_ERROR,
`16#0107` = H3_EXCESSIVE_LOAD.
""".
-include_lib("eunit/include/eunit.hrl").

%% A single-handler listener: no route can raise a stream's body cap.
-define(HANDLER,
    roadrunner_test_proto_opts:new(#{
        dispatch => {handler, some_mod, fun some_mod:handle/1, undefined}
    })
).

new(MaxLen) ->
    roadrunner_conn_loop_http3:new_request_stream(MaxLen).

%% A request stream's fields by name.
fields(Stream) ->
    roadrunner_conn_loop_http3:request_stream_fields(Stream).

decode(Buf, MaxLen) ->
    roadrunner_conn_loop_http3:decode_request_frames(Buf, new(MaxLen), ?HANDLER).

decode(Buf, MaxLen, MaxHdrBlock) ->
    roadrunner_conn_loop_http3:decode_request_frames(Buf, new(MaxLen), ?HANDLER, MaxHdrBlock).

%% A HEADERS frame wrapping an arbitrary field block (the block is only
%% QPACK-decoded later, in the conn loop's dispatch, not here, except for
%% a route's body cap and for trailers that use the dynamic table). The native
%% encoders return iodata; these build on-wire frames (binary) fed to the
%% decoder, so flatten them.
hf(Block) -> iolist_to_binary(roadrunner_quic_h3_frame:encode_headers(Block)).

%% A 4096-byte QPACK dynamic table holding `Entries`, oldest first.
qpack_table(Entries) ->
    {ok, Empty} = roadrunner_qpack_table:set_capacity(4096, roadrunner_qpack_table:new(4096)),
    lists:foldl(
        fun({Name, Value}, Table) ->
            {ok, Table1} = roadrunner_qpack_table:insert(Name, Value, Table),
            Table1
        end,
        Empty,
        Entries
    ).
df(Bin) -> iolist_to_binary(roadrunner_quic_h3_frame:encode_data(Bin)).

new_request_stream_test() ->
    ?assertEqual(
        #{
            buf => <<>>,
            header_block => undefined,
            headers => undefined,
            body => [],
            body_len => 0,
            unreleased => 0,
            body_cap => 8,
            frame_state => expecting_headers,
            blocked => undefined,
            manual => false,
            reader => undefined,
            continue_owed => false,
            body_error => undefined,
            declared => undefined,
            fin => false,
            headers_at => undefined,
            request => undefined
        },
        fields(new(8))
    ).

headers_first_test() ->
    {ok, Stream} = decode(hf(~"block"), 1000),
    ?assertEqual(~"block", maps:get(header_block, fields(Stream))),
    ?assertEqual(expecting_data, maps:get(frame_state, fields(Stream))).

headers_then_data_test() ->
    {ok, Stream} = decode(<<(hf(~"blk"))/binary, (df(~"hello"))/binary>>, 1000),
    ?assertEqual(~"blk", maps:get(header_block, fields(Stream))),
    ?assertEqual(~"hello", iolist_to_binary(maps:get(body, fields(Stream)))),
    ?assertEqual(5, maps:get(body_len, fields(Stream))).

empty_data_adds_nothing_to_the_body_test() ->
    %% DATA frames with nothing in them leave the body as it was, so a
    %% stream of them holds no memory.
    Empty = binary:copy(df(<<>>), 100),
    {ok, Stream} = decode(<<(hf(~"blk"))/binary, Empty/binary, (df(~"hi"))/binary>>, 1000),
    ?assertEqual([[] | ~"hi"], maps:get(body, fields(Stream))),
    ?assertEqual(2, maps:get(body_len, fields(Stream))).

small_data_frames_gather_into_one_binary_test() ->
    %% A body sent a byte per DATA frame is held as one binary, not as a cell
    %% and a binary per byte.
    {ok, Stream} = decode(<<(hf(~"blk"))/binary, (byte_frames(~"abcdefgh"))/binary>>, 1000),
    ?assertEqual([[] | ~"abcdefgh"], maps:get(body, fields(Stream))),
    ?assertEqual(8, maps:get(body_len, fields(Stream))).

%% Each byte of `Bytes` in a DATA frame of its own.
byte_frames(Bytes) ->
    <<<<(df(<<C>>))/binary>> || <<C>> <= Bytes>>.

closed_reason_maps_each_quic_close_test() ->
    ?assertEqual(peer_closed, roadrunner_conn_loop_http3:closed_reason({peer, 0})),
    ?assertEqual(
        keep_alive_timeout, roadrunner_conn_loop_http3:closed_reason({local, idle_timeout})
    ),
    %% The close its listener's shutdown made, as on a drain.
    ?assertEqual(drained, roadrunner_conn_loop_http3:closed_reason({local, shutdown})),
    ?assertEqual(
        {transport, {local, protocol_violation}},
        roadrunner_conn_loop_http3:closed_reason({local, protocol_violation})
    ).

data_before_headers_test() ->
    %% RFC 9114 §4.1: a DATA frame before any HEADERS → H3_FRAME_UNEXPECTED.
    ?assertMatch({conn_error, 16#0105, _}, decode(df(~"x"), 1000)).

body_too_large_test() ->
    Buf = <<(hf(~"blk"))/binary, (df(binary:copy(<<"x">>, 20)))/binary>>,
    ?assertEqual(too_large, decode(Buf, 8)).

trailers_accepted_test() ->
    %% HEADERS, DATA, then trailing HEADERS — trailers are accepted but
    %% not surfaced (header_block keeps the request headers).
    Trailers = hf(roadrunner_qpack:encode([{~"x-checksum", ~"abc"}])),
    Buf = <<(hf(~"req"))/binary, (df(~"body"))/binary, Trailers/binary>>,
    {ok, Stream} = decode(Buf, 1000),
    ?assertEqual(expecting_done, maps:get(frame_state, fields(Stream))),
    ?assertEqual(~"req", maps:get(header_block, fields(Stream))).

pseudo_header_in_trailers_is_malformed_test() ->
    %% RFC 9114 §4.3: trailers carry no pseudo-header, whether they use the
    %% dynamic table (and are then owed an acknowledgment) or not.
    Request = <<(hf(<<0, 0, 16#D1>>))/binary, (df(~"body"))/binary>>,
    Static = hf(roadrunner_qpack:encode([{~"x-checksum", ~"abc"}, {~":path", ~"/admin"}])),
    ?assertEqual({malformed_trailers, 0}, decode(<<Request/binary, Static/binary>>, 1000)),
    ?assertEqual(
        {malformed_trailers, 1},
        roadrunner_conn_loop_http3:decode_request_frames(
            <<Request/binary, (hf(<<2, 0, 16#80>>))/binary>>,
            new(1000),
            ?HANDLER,
            16384,
            qpack_table([{~":path", ~"/admin"}])
        )
    ).

trailers_are_held_to_the_header_limits_test() ->
    %% Decoding them is bounded as the request's own field section is, and
    %% one that does not decode is H3_QPACK_DECOMPRESSION_FAILED.
    Request = <<(hf(~"req"))/binary, (df(~"body"))/binary>>,
    Large = hf(<<0, 0, (binary:copy(<<16#D1>>, 100))/binary>>),
    ?assertEqual(headers_too_large, decode(<<Request/binary, Large/binary>>, 1000, 50)),
    ?assertMatch(
        {conn_error, 16#0200, _}, decode(<<Request/binary, (hf(<<0, "trailer">>))/binary>>, 1000)
    ).

dynamic_trailers_acknowledged_test() ->
    %% Trailers that use the QPACK dynamic table (RFC 9204 §2.2.2.1) are
    %% decoded so they can be acknowledged; ones that do not decode are a
    %% connection error, and so is a frame after them.
    Table = qpack_table([{~"x-trailer", ~"t"}]),
    Request = <<(hf(<<0, 0, 16#D1>>))/binary, (df(~"body"))/binary>>,
    {ok, Stream, {section_ack, 1}} = roadrunner_conn_loop_http3:decode_request_frames(
        <<Request/binary, (hf(<<2, 0, 16#80>>))/binary>>, new(1000), ?HANDLER, 16384, Table
    ),
    ?assertEqual(expecting_done, maps:get(frame_state, fields(Stream))),
    ?assertMatch(
        {conn_error, 16#0200, _},
        roadrunner_conn_loop_http3:decode_request_frames(
            <<Request/binary, (hf(<<2, 0, 16#81>>))/binary>>, new(1000), ?HANDLER, 16384, Table
        )
    ),
    ?assertMatch(
        {conn_error, 16#0105, _},
        roadrunner_conn_loop_http3:decode_request_frames(
            <<Request/binary, (hf(<<2, 0, 16#80>>))/binary, (df(~"x"))/binary>>,
            new(1000),
            ?HANDLER,
            16384,
            Table
        )
    ).

blocked_headers_test() ->
    %% A request section that needs inserts not received yet stops the
    %% fold (RFC 9204 §2.2.1): its HEADERS frame and all after it stay in
    %% `buf`, unread. Once the table has them, the same bytes read on.
    Block = <<3, 0, 16#D1, 16#D7, 16#81, 16#80>>,
    Buf = <<(hf(Block))/binary, (df(~"body"))/binary>>,
    One = qpack_table([{~":authority", ~"localhost"}]),
    {blocked, 2, Stream} = roadrunner_conn_loop_http3:decode_request_frames(
        Buf, new(1000), ?HANDLER, 16384, One
    ),
    ?assertMatch(
        #{buf := Buf, header_block := undefined, frame_state := expecting_headers}, fields(Stream)
    ),
    Two = qpack_table([{~":authority", ~"localhost"}, {~"x-custom", ~"v"}]),
    {ok, Unblocked} = roadrunner_conn_loop_http3:decode_request_frames(
        Buf, Stream, ?HANDLER, 16384, Two
    ),
    ?assertMatch(#{header_block := Block, body_len := 4, buf := <<>>}, fields(Unblocked)).

blocked_trailers_test() ->
    %% Trailers block the same way, the body before them already read.
    Trailers = hf(<<3, 0, 16#80>>),
    Buf = <<(hf(<<0, 0, 16#D1>>))/binary, (df(~"body"))/binary, Trailers/binary>>,
    {blocked, 2, Stream} = roadrunner_conn_loop_http3:decode_request_frames(
        Buf, new(1000), ?HANDLER, 16384, qpack_table([{~"x-trailer", ~"t"}])
    ),
    ?assertMatch(#{buf := Trailers, body_len := 4, frame_state := expecting_data}, fields(Stream)).

frame_after_trailers_test() ->
    %% A DATA frame after the trailing HEADERS → H3_FRAME_UNEXPECTED.
    Trailers = hf(roadrunner_qpack:encode([{~"x-checksum", ~"abc"}])),
    Buf = <<(hf(~"req"))/binary, Trailers/binary, (df(~"x"))/binary>>,
    ?assertMatch({conn_error, 16#0105, _}, decode(Buf, 1000)).

settings_on_request_stream_test() ->
    %% A control-stream-only frame on a request stream → H3_FRAME_UNEXPECTED.
    ?assertMatch(
        {conn_error, 16#0105, _},
        decode(iolist_to_binary(roadrunner_quic_h3_frame:encode_settings(#{})), 1000)
    ).

unknown_frame_ignored_test() ->
    %% Grease frame type 0x21 (empty payload) — ignored (RFC 9114 §9).
    {ok, Stream} = decode(<<16#21, 0>>, 1000),
    ?assertEqual(expecting_headers, maps:get(frame_state, fields(Stream))).

partial_frame_buffered_test() ->
    {ok, Stream} = decode(<<1>>, 1000),
    ?assertEqual(<<1>>, maps:get(buf, fields(Stream))).

h2_reserved_frame_test() ->
    %% Frame type 0x02 is HTTP/2-reserved → H3_FRAME_UNEXPECTED (§7.2.8).
    ?assertMatch({conn_error, 16#0105, _}, decode(<<2, 0>>, 1000)).

oversized_frame_test() ->
    %% A frame declaring a length above the size we buffer → our own limit,
    %% H3_EXCESSIVE_LOAD (§10.5).
    Oversized = iolist_to_binary([
        roadrunner_quic_varint:encode(0), roadrunner_quic_varint:encode(16#FFFFFFFF)
    ]),
    ?assertMatch({conn_error, 16#0107, _}, decode(Oversized, 1000)).

malformed_control_frame_test() ->
    %% A control-stream frame type on a request stream is H3_FRAME_UNEXPECTED
    %% (§7.2.3 - §7.2.7) even when its payload is malformed too: an empty
    %% CANCEL_PUSH (0x03), and a GOAWAY (0x07) with a byte past its id.
    ?assertMatch({conn_error, 16#0105, _}, decode(<<16#03, 0>>, 1000)),
    ?assertMatch({conn_error, 16#0105, _}, decode(<<16#07, 2, 0, 0>>, 1000)).

oversized_header_block_test() ->
    %% A complete HEADERS frame whose field section exceeds MAX_HEADER_BLOCK
    %% (16384) is rejected; the conn loop answers 431.
    ?assertEqual(headers_too_large, decode(hf(binary:copy(<<"x">>, 16385)), 1000000)).

dribbled_header_block_test() ->
    %% A still-incomplete HEADERS frame already past the cap is rejected
    %% without buffering the rest (the dribble guard in the `{more}` branch).
    Frame = hf(binary:copy(<<"x">>, 20000)),
    Partial = binary:part(Frame, 0, 17000),
    ?assertEqual(headers_too_large, decode(Partial, 1000000)).

configured_max_header_block_complete_test() ->
    %% A complete 300-byte HEADERS block (well under the default 16384) is
    %% rejected when the configured `max_header_block` is 200, accepted at
    %% the default. Proves the configured cap, not the macro, is enforced.
    Block = binary:copy(<<"x">>, 300),
    ?assertEqual(headers_too_large, decode(hf(Block), 1000000, 200)),
    ?assertMatch({ok, _}, decode(hf(Block), 1000000, 16384)).

configured_max_header_block_dribbled_test() ->
    %% The `{more}` dribble guard also honors the configured cap: a partial
    %% HEADERS frame already past a 200-byte cap is rejected.
    Frame = hf(binary:copy(<<"x">>, 1000)),
    Partial = binary:part(Frame, 0, 400),
    ?assertEqual(headers_too_large, decode(Partial, 1000000, 200)).

%% --- a route's own body cap ---

%% A body past the listener's cap (8 here) asks its route, which may set a
%% larger one; `/up` sets 64, `/plain` none.
route_cap_test_() ->
    {setup,
        fun() ->
            persistent_term:put(
                {roadrunner_routes, h3_route_cap},
                roadrunner_router:compile(
                    [
                        #{path => ~"/up", handler => up, max_content_length => 64},
                        {~"/plain", plain}
                    ],
                    []
                )
            )
        end,
        fun(_) -> persistent_term:erase({roadrunner_routes, h3_route_cap}) end, [
            fun raises_to_route_cap/0,
            fun raise_keeps_small_frames_together/0,
            fun route_cap_still_too_small/0,
            fun route_without_cap/0,
            fun undecodable_block_on_raise/0,
            fun raises_with_decoded_headers/0,
            fun raises_with_dynamic_headers/0
        ]}.

-define(ROUTER, roadrunner_test_proto_opts:new(#{dispatch => {router, h3_route_cap}})).

req_block(Path) ->
    iolist_to_binary(
        roadrunner_qpack:encode([
            {~":method", ~"POST"},
            {~":scheme", ~"https"},
            {~":authority", ~"x"},
            {~":path", Path}
        ])
    ).

raises_to_route_cap() ->
    %% HEADERS and the over-cap DATA in one chunk: the field section is
    %% decoded for the route and kept for dispatch.
    Buf = <<(hf(req_block(~"/up")))/binary, (df(binary:copy(~"x", 20)))/binary>>,
    {ok, Stream} = roadrunner_conn_loop_http3:decode_request_frames(Buf, new(8), ?ROUTER),
    ?assertMatch(#{body_len := 20, body_cap := 64, headers := [_ | _]}, fields(Stream)).

raise_keeps_small_frames_together() ->
    %% The frame that raises the cap joins the ones before and after it.
    Buf = <<(hf(req_block(~"/up")))/binary, (byte_frames(~"abcdefghijkl"))/binary>>,
    {ok, Stream} = roadrunner_conn_loop_http3:decode_request_frames(Buf, new(8), ?ROUTER),
    ?assertMatch(#{body_cap := 64, body := [[] | ~"abcdefghijkl"]}, fields(Stream)).

route_cap_still_too_small() ->
    Buf = <<(hf(req_block(~"/up")))/binary, (df(binary:copy(~"x", 65)))/binary>>,
    ?assertEqual(
        too_large, roadrunner_conn_loop_http3:decode_request_frames(Buf, new(8), ?ROUTER)
    ).

route_without_cap() ->
    Buf = <<(hf(req_block(~"/plain")))/binary, (df(binary:copy(~"x", 9)))/binary>>,
    ?assertEqual(
        too_large, roadrunner_conn_loop_http3:decode_request_frames(Buf, new(8), ?ROUTER)
    ).

undecodable_block_on_raise() ->
    %% The field section has to decode to be routed; one that does not is
    %% the connection error it would be at dispatch (H3_QPACK_DECOMPRESSION_FAILED).
    Buf = <<(hf(~"blk"))/binary, (df(binary:copy(~"x", 9)))/binary>>,
    ?assertMatch(
        {conn_error, 16#0200, _},
        roadrunner_conn_loop_http3:decode_request_frames(Buf, new(8), ?ROUTER)
    ).

raises_with_dynamic_headers() ->
    %% A field section that uses the QPACK dynamic table is decoded for the
    %% route but not kept: the conn decodes it again, and acknowledges it,
    %% once the chunk is in.
    Table = qpack_table([{~":path", ~"/up"}]),
    %% Required Insert Count 1 (encoded 2), Base 1; :method POST and
    %% :scheme https from the static table, :path from absolute 0.
    Block = <<2, 0, 16#D4, 16#D7, 16#80>>,
    Buf = <<(hf(Block))/binary, (df(binary:copy(~"x", 20)))/binary>>,
    {ok, Stream} = roadrunner_conn_loop_http3:decode_request_frames(
        Buf, new(8), ?ROUTER, 16384, Table
    ),
    ?assertMatch(#{body_len := 20, body_cap := 64, headers := undefined}, fields(Stream)).

raises_with_decoded_headers() ->
    %% Headers decoded earlier (on their own chunk) are used as they are: the
    %% raw block is not decoded again. Past the raised cap, the route is asked
    %% again and the body refused.
    Decoded = roadrunner_conn_loop_http3:request_stream(#{
        body_cap => 8,
        header_block => ~"not qpack",
        headers => [{~":method", ~"POST"}, {~":path", ~"/up"}],
        frame_state => expecting_data
    }),
    {ok, Raised} = roadrunner_conn_loop_http3:decode_request_frames(
        df(binary:copy(~"x", 60)), Decoded, ?ROUTER
    ),
    ?assertMatch(#{body_len := 60, body_cap := 64}, fields(Raised)),
    ?assertEqual(
        too_large,
        roadrunner_conn_loop_http3:decode_request_frames(df(~"12345"), Raised, ?ROUTER)
    ).

%% =============================================================================
%% The QUIC connection ends under the loop: its `max_clients` slot is freed
%% =============================================================================

%% A connection its first datagram closed can be gone before the loop asks
%% for its peer.
connection_gone_at_start_frees_the_slot_test() ->
    ?assertEqual({0, normal}, loop_ended(fun() -> ok end)).

%% The connection crashes: no `closed` event comes, only its exit.
connection_crash_frees_the_slot_test() ->
    ?assertEqual(
        {0, {shutdown, crashed}},
        loop_ended(fun() ->
            _Loop = answer(peername, {ok, {{127, 0, 0, 1}, 4433}}),
            exit(crashed)
        end)
    ).

%% The connection closes and is gone while the loop has work of its own for
%% it: opening the control stream, then the QPACK decoder stream.
connection_gone_mid_call_frees_the_slot_test() ->
    Peer = {ok, {{127, 0, 0, 1}, 4433}},
    ?assertEqual(
        {0, normal},
        loop_ended(fun() ->
            Loop = answer(peername, Peer),
            Loop ! {quic, self(), {connected, #{}}},
            Loop ! {quic, self(), {closed, {peer, 0}}}
        end)
    ),
    %% Encoder stream: its type, a 4096-byte table, one literal insert.
    Insert = <<2, 16#3F, 16#E1, 16#1F, 16#41, $x, 1, $y>>,
    ?assertEqual(
        {0, normal},
        loop_ended(fun() ->
            Loop = answer(peername, Peer),
            Loop ! {quic, self(), {connected, #{}}},
            Loop = answer(open_uni, {ok, 3}),
            Loop = answer_send(ok),
            Loop ! {quic, self(), {stream_data, 6, Insert, false}},
            Loop ! {quic, self(), {closed, {peer, 0}}}
        end)
    ).

%% With the QPACK decoder stream never opened, what the client sent before
%% the end is read without it: here a field section that uses the table and a
%% request reset.
connection_gone_before_the_decoder_stream_frees_the_slot_test() ->
    Insert = <<2, 16#3F, 16#E1, 16#1F, 16#41, $x, 1, $y>>,
    ?assertEqual(
        {0, normal},
        loop_ended(fun() ->
            Loop = answer(peername, {ok, {{127, 0, 0, 1}, 4433}}),
            Loop ! {quic, self(), {connected, #{}}},
            Loop = answer(open_uni, {ok, 3}),
            Loop = answer_send(ok),
            Loop ! {quic, self(), {stream_data, 6, Insert, false}},
            Loop ! {quic, self(), {stream_data, 0, hf(<<2, 0, 16#80>>), true}},
            Loop ! {quic, self(), {stream_data, 4, <<1>>, false}},
            Loop ! {quic, self(), {stream_reset, 4, 16#10C}},
            Loop ! {quic, self(), {closed, {peer, 0}}}
        end)
    ).

%% With the control stream never opened there is none for the GOAWAY of a
%% listener that stopped, whose rate-limit store is gone.
connection_gone_before_the_control_stream_frees_the_slot_test() ->
    Table = ets:new(?MODULE, [public]),
    true = ets:delete(Table),
    RateLimit = #{rate => 1, period => 1, burst => 1, table => Table},
    ?assertEqual(
        {0, normal},
        loop_ended(
            #{rate_limit => RateLimit, rate_limited_counter => atomics:new(1, [])},
            fun() ->
                Loop = answer(peername, {ok, {{127, 0, 0, 1}, 4433}}),
                Loop ! {quic, self(), {connected, #{}}},
                Loop ! {quic, self(), {stream_data, 0, hf(req_block(~"/")), true}},
                Loop ! {quic, self(), {closed, {peer, 0}}}
            end
        )
    ).

%% =============================================================================
%% `tls_handshake_timeout`
%% =============================================================================

%% A connection still mid-handshake at the timeout is closed and its slot
%% freed. The fake QUIC connection sends no `connected`.
handshake_timeout_closes_the_connection_test() ->
    ?assertEqual(
        {0, normal},
        loop_ended(#{tls_handshake_timeout => 1}, fun() ->
            _ = answer(peername, {ok, {{127, 0, 0, 1}, 4433}}),
            _ = answer({close, 16#0100, ~"handshake timeout"}, ok)
        end)
    ).

%% One whose handshake completed is left alone: it ends on its own close.
handshake_timeout_spares_an_established_connection_test() ->
    ?assertEqual(
        {0, normal},
        loop_ended(#{}, fun() ->
            Loop = answer(peername, {ok, {{127, 0, 0, 1}, 4433}}),
            Loop ! {quic, self(), {connected, #{}}},
            Loop = answer(open_uni, {ok, 3}),
            Loop = answer_send(ok),
            Loop ! {timeout, make_ref(), tls_handshake},
            Loop ! {quic, self(), {closed, {peer, 0}}},
            Mon = monitor(process, Loop),
            receive
                {'DOWN', Mon, process, Loop, _Reason} -> ok;
                {quic_call, _From, _Ref, Request} -> exit({unexpected_call, Request})
            end
        end)
    ).

%% Run the loop over a fake QUIC connection running `Script`, holding one
%% `max_clients` slot; the slots left and the loop's exit reason. `Extra`
%% sets options over the defaults.
loop_ended(Script) ->
    loop_ended(#{}, Script).

loop_ended(Extra, Script) ->
    Counter = counters:new(1, []),
    Defaults = #{
        dispatch => {handler, some_mod, fun some_mod:handle/1, undefined},
        listener_name => ?MODULE,
        client_counter => Counter,
        max_clients => 1,
        tls_handshake_timeout => 60000
    },
    ProtoOpts = roadrunner_test_proto_opts:new(maps:merge(Defaults, Extra)),
    Conn = spawn(fun() ->
        receive
            go -> Script()
        end
    end),
    {ok, Loop} = roadrunner_conn_loop_http3:start(Conn, ProtoOpts),
    Mon = monitor(process, Loop),
    ?assertEqual(1, counters:get(Counter, 1)),
    Conn ! go,
    receive
        {'DOWN', Mon, process, Loop, Reason} -> {counters:get(Counter, 1), Reason}
    end.

answer(Request, Result) ->
    receive
        {quic_call, From, Ref, Request} -> reply(From, Ref, Result)
    end.

answer_send(Result) ->
    receive
        {quic_call, From, Ref, {queue_data, _StreamId, _IoData}} -> reply(From, Ref, Result)
    end.

reply(From, Ref, Result) ->
    From ! {quic_reply, Ref, Result},
    From.

%% The loop reports each chunk of a client's stream consumed once it has
%% dealt with it, one that carries nothing left out. The client earns its
%% credit there (the QUIC connection holds it back until then).
uni_stream_chunks_are_reported_consumed_test() ->
    %% The encoder stream's type and capacity, half an instruction, nothing.
    Chunks = [{2, <<2, 16#3F, 16#E1, 16#1F>>}, {2, <<16#41, $x>>}, {2, <<>>}],
    ?assertEqual([{2, 4}, {2, 2}], consumed(#{}, [{Sid, C, false} || {Sid, C} <- Chunks])).

%% So it does a request stream's, one it refused included, but for the chunk
%% that ends it. In manual mode the handler's reads give the credit back.
request_stream_chunks_are_reported_consumed_test() ->
    Head = hf(req_block(~"/")),
    Refused = hf(<<0, 0, 16#D1>>),
    Chunks = [
        {0, Head, false}, {0, <<0, 1>>, false}, {0, <<"x", 0, 0>>, false}, {0, <<33, 0>>, true}
    ],
    Late = [{4, Refused, false}, {4, ~"late", false}],
    ?assertEqual(
        [{0, byte_size(Head)}, {0, 2}, {0, 3}, {4, byte_size(Refused)}, {4, 4}],
        consumed(#{}, Chunks ++ Late)
    ),
    ?assertEqual([], consumed(#{body_buffering => manual}, Late)).

%% What the loop reports consumed of `Chunks`, handed to it one by one.
consumed(Extra, Chunks) ->
    Test = self(),
    Conn = spawn(fun() ->
        Loop = answer(peername, {ok, {{127, 0, 0, 1}, 4433}}),
        [Loop ! {quic, self(), {stream_data, Sid, C, Fin}} || {Sid, C, Fin} <- Chunks],
        Loop ! {quic, self(), {closed, {peer, 0}}},
        Test ! {consumed, consumed_until_down(monitor(process, Loop))}
    end),
    Defaults = #{
        dispatch => {handler, some_mod, fun some_mod:handle/1, undefined},
        listener_name => ?MODULE,
        client_counter => counters:new(1, []),
        max_clients => 1
    },
    {ok, _Loop} = roadrunner_conn_loop_http3:start(
        Conn, roadrunner_test_proto_opts:new(maps:merge(Defaults, Extra))
    ),
    receive
        {consumed, Reports} -> Reports
    end.

consumed_until_down(Mon) ->
    receive
        {quic_consumed, StreamId, Bytes} ->
            [{StreamId, Bytes} | consumed_until_down(Mon)];
        {quic_call, From, Ref, _Request} ->
            From = reply(From, Ref, ok),
            consumed_until_down(Mon);
        {'DOWN', Mon, process, _Loop, _Reason} ->
            []
    end.
