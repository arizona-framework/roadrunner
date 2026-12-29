-module(roadrunner_conn_loop_http3_tests).
-moduledoc """
Unit tests for the pure request-stream frame folding + frame-sequence
state machine in `roadrunner_conn_loop_http3` (the live connection
paths are covered end-to-end by `roadrunner_http3_SUITE`).

The connection-error codes asserted here are RFC 9114 §8.1 values:
`16#0105` = H3_FRAME_UNEXPECTED, `16#0106` = H3_FRAME_ERROR.
""".
-include_lib("eunit/include/eunit.hrl").
-include("roadrunner_http3_control.hrl").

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
            partial => <<>>,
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
    ?assertEqual(
        {transport, timeout}, roadrunner_conn_loop_http3:closed_reason({local, send_timeout})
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
    ?assertMatch(#{header_block := Block, body_len := 4, partial := <<>>}, fields(Unblocked)).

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

partial_frame_kept_test() ->
    {ok, Stream} = decode(<<1>>, 1000),
    ?assertEqual(<<1>>, maps:get(partial, fields(Stream))).

data_is_taken_as_it_comes_test() ->
    %% A DATA frame's payload joins the body before the frame is whole, and
    %% counts against its cap: a longer body is refused as it goes past it,
    %% however much the frame still has to come.
    Head = <<(hf(~"blk"))/binary, 0, (roadrunner_quic_varint:encode(100000))/binary>>,
    {ok, Stream} = decode(<<Head/binary, "abc">>, 5),
    ?assertMatch(#{body_len := 3, partial := {data, 99997}}, fields(Stream)),
    {ok, Stream1} = more(~"de", Stream),
    ?assertMatch(#{body := [[] | ~"abcde"], body_len := 5}, fields(Stream1)),
    ?assertEqual(too_large, more(~"f", Stream1)).

unknown_frame_is_not_kept_test() ->
    Head = <<16#21, (roadrunner_quic_varint:encode(100000))/binary>>,
    {ok, Stream} = decode(<<Head/binary, (binary:copy(~"x", 60000))/binary>>, 1000),
    ?assertMatch(
        #{partial := {skipped, 40000}, body := [], frame_state := expecting_headers},
        fields(Stream)
    ),
    {ok, Stream1} = more(<<(binary:copy(~"x", 40000))/binary, (hf(~"blk"))/binary>>, Stream),
    ?assertMatch(#{partial := <<>>, header_block := ~"blk"}, fields(Stream1)).

%% Read on from what `Stream` holds.
more(Bytes, Stream) ->
    roadrunner_conn_loop_http3:decode_request_frames(Bytes, Stream, ?HANDLER).

%% A megabyte in one-byte pieces costs the same per piece however much of its
%% frame came before, and what is held stays near the bytes. The work is
%% counted in reductions, which the emulator charges for the bytes a copy
%% moves (one per KB).
one_byte_pieces_cost_the_same_all_along_test_() ->
    Mega = 1000000,
    Length = roadrunner_quic_varint:encode(Mega),
    Control = {control, <<>>, #h3_control{settings = #{}}},
    ProtoOpts = ?HANDLER,
    Table = roadrunner_qpack_table:new(0),
    ReadRequest = fun(Bytes, Stream) ->
        {ok, Stream1} = roadrunner_conn_loop_http3:decode_request_frames(
            Bytes, Stream, ProtoOpts, Mega, Table
        ),
        Stream1
    end,
    ReadControl = fun(Bytes, UniState) ->
        {UniState1, #{}} = roadrunner_conn_loop_http3:uni_event(UniState, #{}, Bytes, false),
        UniState1
    end,
    {ok, Request} = decode(hf(~"blk"), Mega),
    Held = fun(#{body := [[] | Body]}) -> binary:referenced_byte_size(Body) end,
    [
        {Name, fun() ->
            {First, State1} = cost(Read, Read(<<Type, Length/binary>>, State0), 10000),
            %% On to 10,001 bytes from its end in pieces as small as a body
            %% gathers, which leaves what a million of one byte would.
            State2 = pieces(Read, binary:copy(~"x", 500), State1, (Mega - 20000) div 500 - 1),
            State3 = Read(binary:copy(~"x", 499), State2),
            {Last, State4} = cost(Read, State3, 10000),
            ?assert(Last < 2 * First, {First, Last}),
            Check(State4)
        end}
     || {Name, Type, Read, State0, Check} <- [
            {"DATA", 16#00, ReadRequest, Request, fun(Stream) ->
                ?assertMatch(#{partial := {data, 1}, body_len := 999999}, fields(Stream)),
                ?assert(Held(fields(Stream)) =< 2 * Mega)
            end},
            {"an unknown type", 16#21, ReadRequest, Request, fun(Stream) ->
                ?assertMatch(#{partial := {skipped, 1}, body := []}, fields(Stream))
            end},
            {"an unknown type on the control stream", 16#21, ReadControl, Control, fun(UniState) ->
                ?assertMatch({control, {skipped, 1}, _}, UniState)
            end},
            {"HEADERS, held until whole", 16#01, ReadRequest, new(0), fun(Stream) ->
                #{partial := {headers, 1, Block}} = fields(Stream),
                ?assertEqual(999999, byte_size(Block)),
                ?assert(binary:referenced_byte_size(Block) =< 2 * Mega)
            end}
        ]
    ].

%% The reductions `Count` one-byte pieces take, each read on from the state
%% the one before left, and the state after the last.
cost(Read, State, Count) ->
    {reductions, Before} = process_info(self(), reductions),
    State1 = pieces(Read, ~"x", State, Count),
    {reductions, After} = process_info(self(), reductions),
    {After - Before, State1}.

pieces(_Read, _Piece, State, 0) -> State;
pieces(Read, Piece, State, Count) -> pieces(Read, Piece, Read(Piece, State), Count - 1).

h2_reserved_frame_test() ->
    %% Frame type 0x02 is HTTP/2-reserved → H3_FRAME_UNEXPECTED (§7.2.8).
    ?assertMatch({conn_error, 16#0105, _}, decode(<<2, 0>>, 1000)).

data_frame_of_any_length_test() ->
    %% What a DATA frame says it holds is no limit: the bytes that come are,
    %% against the body's cap.
    Length = roadrunner_quic_varint:encode(16#3FFFFFFFFFFFFFFF),
    {ok, Stream} = decode(<<(hf(~"blk"))/binary, 0, Length/binary, "abc">>, 5),
    ?assertMatch(#{body_len := 3}, fields(Stream)),
    ?assertEqual(too_large, more(~"def", Stream)).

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
    %% A HEADERS frame past the cap is rejected from its length, before its
    %% field section comes.
    Frame = hf(binary:copy(<<"x">>, 20000)),
    ?assertEqual(headers_too_large, decode(binary:part(Frame, 0, 17000), 1000000)),
    ?assertEqual(headers_too_large, decode(binary:part(Frame, 0, 5), 1000000)).

configured_max_header_block_complete_test() ->
    %% A complete 300-byte HEADERS block (well under the default 16384) is
    %% rejected when the configured `max_header_block` is 200, accepted at
    %% the default. Proves the configured cap, not the macro, is enforced.
    Block = binary:copy(<<"x">>, 300),
    ?assertEqual(headers_too_large, decode(hf(Block), 1000000, 200)),
    ?assertMatch({ok, _}, decode(hf(Block), 1000000, 16384)).

configured_max_header_block_dribbled_test() ->
    %% A partial HEADERS frame is held to the configured cap too.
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

%% The loop sends a mark back once it has dealt with what came before it, and
%% not sooner: the client earns its credit there. Here that is a request it
%% refuses, whose reset is out by then, and what still comes on its stream.
%% It reports no bytes of its own, in either body mode.
mark_is_sent_back_in_its_turn_test() ->
    Refused = {stream_data, 0, hf(<<0, 0, 16#D1>>), false},
    Events = [
        {mark, {0, 1}},
        Refused,
        {mark, {0, 2}},
        {stream_data, 0, ~"late", false},
        {stream_data, 2, <<2, 16#3F, 16#E1, 16#1F>>, false},
        {mark, {connection, 3}}
    ],
    [
        ?assertMatch(
            [{mark, {0, 1}}, {call, {reset_stream, 0, _}} | _],
            [Told || Told <- told(#{body_buffering => Mode}, Events), Told =/= other]
        )
     || Mode <- [auto, manual]
    ],
    Told = told(#{}, Events),
    ?assertEqual([{0, 1}, {0, 2}, {connection, 3}], [Mark || {mark, Mark} <- Told]),
    ?assertEqual({mark, {connection, 3}}, lists:last(Told)),
    ?assertEqual([], [Sid || {consumed, Sid, _Bytes} <- Told]).

%% RFC 9114 §7.1: a request stream that ends inside a frame is a connection
%% error of type H3_FRAME_ERROR, whatever the frame, so a cut body never
%% passes for a whole one.
stream_ending_inside_a_frame_test() ->
    Head = hf(req_block(~"/")),
    [
        ?assertEqual({16#0106, ~"stream ended inside a frame"}, closed_with(#{}, Chunks))
     || Cut <- [
            %% Two of a DATA payload's 5 bytes, one of an unknown type's 3,
            %% trailers with a byte to come, a type with no length.
            <<0, 5, "ab">>,
            <<33, 3, 0>>,
            <<1, 3, 0, 0>>,
            <<0>>
        ],
        Chunks <- [
            [{0, <<Head/binary, Cut/binary>>, true}],
            [{0, Head, false}, {0, Cut, false}, {0, <<>>, true}]
        ]
    ],
    %% With its field section waiting on a QPACK insert, once it is read.
    ?assertEqual(
        {16#0106, ~"stream ended inside a frame"},
        closed_with(#{}, [
            {2, <<2, 16#3F, 16#E1, 16#1F>>, false},
            {0, <<(hf(<<2, 0, 16#80>>))/binary, 0, 5, "ab">>, true},
            {2, <<16#41, $x, 1, $y>>, false}
        ])
    ).

%% A refused request whose client still sends keeps nothing of what came,
%% what waits on a QPACK insert included.
refused_request_holds_nothing_test() ->
    Connect = roadrunner_qpack:encode([{~":method", ~"CONNECT"}, {~":authority", ~"a:443"}]),
    Unknown = <<33, (roadrunner_quic_varint:encode(200000))/binary>>,
    Chunk = iolist_to_binary([
        hf(Connect), hf(<<2, 0, 16#80>>), Unknown, binary:copy(~"x", 200000)
    ]),
    [
        ?assertMatch(
            {Mode, Held} when Held < 20000,
            {Mode, held(#{body_buffering => Mode}, [{0, Chunk}])}
        )
     || Mode <- [auto, manual]
    ].

%% A request whose body is still to come keeps its headers, not all that came
%% with them, whether they were read at once or waited on a QPACK insert.
waiting_request_holds_its_headers_test() ->
    Fields = [
        {~":method", ~"POST"},
        {~":scheme", ~"https"},
        {~":authority", ~"x"},
        {~":path", ~"/"},
        {~"x-long", binary:copy(~"~", 300)}
    ],
    <<_:2/binary, Lines/binary>> = iolist_to_binary(roadrunner_qpack:encode(Fields)),
    Unknown = <<33, (roadrunner_quic_varint:encode(200000))/binary, 0:(200000 * 8)>>,
    [
        ?assertMatch({Case, Held} when Held < 20000, {Case, held(#{}, Chunks)})
     || {Case, Chunks} <- [
            {read_at_once, [{0, <<(hf(<<0, 0, Lines/binary>>))/binary, Unknown/binary>>}]},
            {waited, [
                {0, <<(hf(<<2, 0, Lines/binary, 16#80>>))/binary, Unknown/binary>>},
                {2, <<2, 16#3F, 16#E1, 16#1F, 16#41, $x, 1, $y>>}
            ]}
        ]
    ].

%% What a body holds stays near its bytes, however little of what comes is
%% body: here 600 bytes of every 60 KB, the rest a frame of an unknown type,
%% or the rest of the packet, which was not for this stream.
body_among_other_bytes_holds_its_bytes_test() ->
    Data = df(binary:copy(~"x", 600)),
    Unknown = <<33, (roadrunner_quic_varint:encode(59000))/binary, 0:(59000 * 8)>>,
    Packet = <<Data/binary, 0:(59000 * 8)>>,
    [
        begin
            Chunks = [{0, hf(req_block(~"/"))} | [{0, Chunk()} || _ <- lists:seq(1, 50)]],
            Held = held(#{max_content_length => 100000}, Chunks),
            ?assert(Held >= 50 * 600, {Case, Held}),
            ?assert(Held < 2 * 50 * 600, {Case, Held})
        end
     || {Case, Chunk} <- [
            {other_frames, fun() -> <<Data/binary, Unknown/binary>> end},
            {other_streams, fun() -> binary:part(binary:copy(Packet), 0, byte_size(Data)) end}
        ]
    ].

%% Pieces that together are most of what they came in are held as they are,
%% however small each one is, so an ordinary upload copies nothing.
body_that_fills_its_chunk_is_not_copied_test() ->
    Chunk = binary:copy(df(binary:copy(~"x", 1000)), 60),
    {ok, Stream} = decode(<<(hf(~"blk"))/binary, Chunk/binary>>, 100000),
    #{body := Body, body_len := 60000} = fields(Stream),
    Pieces = [Piece || Piece <- lists:flatten(Body)],
    ?assertEqual(60, length(Pieces)),
    [?assert(binary:referenced_byte_size(Piece) >= byte_size(Chunk)) || Piece <- Pieces].

%% The encoder stream applies the same a byte at a time: two inserts, each
%% told to the encoder as its last byte comes, or both at once when it all
%% comes together.
encoder_stream_in_pieces_test() ->
    Bytes = <<2, 16#3F, 16#E1, 16#1F, 16#41, $x, 1, $y, 16#C1, 2, "/a">>,
    %% The first opens the stream, with its type. The others need no packet of
    %% their own.
    Increments = fun(Chunks) ->
        Told = told(#{}, [{stream_data, 2, C, false} || C <- Chunks]),
        [
            {How, iolist_to_binary(Sent)}
         || {How, Sent} <- lists:append([
                [{at_once, Sent} || {call, {queue_data, 3, Sent}} <- Told],
                [{later, Sent} || {later, 3, Sent} <- Told]
            ])
        ]
    end,
    ?assertEqual([{at_once, <<16#03, 2>>}], Increments([Bytes])),
    ?assertEqual(
        [{at_once, <<16#03, 1>>}, {later, <<1>>}], Increments([<<B>> || <<B>> <= Bytes])
    ).

%% An encoder instruction that comes in pieces costs what its bytes do,
%% however long the part of it that is in takes to decode: here a name of one
%% byte or of 2,000, all in, before a value a byte at a time.
encoder_instruction_in_pieces_costs_its_bytes_test() ->
    Cost = fun(NameLen) ->
        Name = roadrunner_http2_hpack_huffman:encode(binary:copy(<<1>>, NameLen)),
        Begun = iolist_to_binary([
            <<2, 16#3F, 16#E1, 16#1F>>,
            roadrunner_http2_hpack:encode_integer(5, 2#01100000, byte_size(Name)),
            Name,
            roadrunner_http2_hpack:encode_integer(7, 0, 1000)
        ]),
        reductions(#{}, Begun, lists:duplicate(999, ~"v"))
    end,
    {Short, Long} = {Cost(1), Cost(2000)},
    ?assert(Long < 2 * Short, {Short, Long}).

%% The reductions the loop takes for `Chunks` of the encoder stream, one by
%% one, after `Begun`.
reductions(Extra, Begun, Chunks) ->
    Test = self(),
    _ = told_by(Extra, fun(Loop) ->
        Loop ! {quic, self(), {stream_data, 2, Begun, false}},
        ok = settle(Loop),
        {reductions, Before} = process_info(Loop, reductions),
        [Loop ! {quic, self(), {stream_data, 2, Chunk, false}} || Chunk <- Chunks],
        ok = settle(Loop),
        {reductions, After} = process_info(Loop, reductions),
        Test ! {reductions, After - Before}
    end),
    receive
        {reductions, Reductions} -> Reductions
    end.

%% The bytes of the binaries the loop holds once it has dealt with `Chunks`,
%% each with its stream.
held(Extra, Chunks) ->
    Test = self(),
    _ = told_by(Extra, fun(Loop) ->
        [
            Loop ! {quic, self(), {stream_data, StreamId, Chunk, false}}
         || {StreamId, Chunk} <- Chunks
        ],
        ok = settle(Loop),
        true = erlang:garbage_collect(Loop),
        {binary, Binaries} = process_info(Loop, binary),
        Test ! {held, lists:sum([Size || {_Id, Size, _Refs} <- Binaries])}
    end),
    receive
        {held, Held} -> Held
    end.

%% Wait until the loop has dealt with all it was sent: it answers this, a
%% read that nobody waits on taken back, in its turn.
settle(Loop) ->
    Loop ! {roadrunner_body_withdraw, self(), none},
    settled().

settled() ->
    receive
        {roadrunner_body_withdrawn, none} ->
            ok;
        {quic_call, From, Ref, open_uni} ->
            From = reply(From, Ref, {ok, 3}),
            settled();
        {quic_call, From, Ref, _Request} ->
            From = reply(From, Ref, ok),
            settled()
    end.

%% The error the loop closes the connection with over `Chunks`.
closed_with(Extra, Chunks) ->
    {close, Code, Reason} = lists:last(calls(Extra, Chunks)),
    {Code, Reason}.

%% What the loop asks of the QUIC connection over `Chunks`.
calls(Extra, Chunks) ->
    Events = [{stream_data, Sid, C, Fin} || {Sid, C, Fin} <- Chunks],
    [Request || {call, Request} <- told(Extra, Events)].

%% All the loop tells the QUIC connection over `Events`, handed to it one by
%% one, until it ends.
told(Extra, Events) ->
    told_by(Extra, fun(Loop) -> [Loop ! {quic, self(), Event} || Event <- Events] end).

%% All the loop tells the QUIC connection from the end of `Script` on, which
%% the connection's process runs on it, until it ends.
told_by(Extra, Script) ->
    Test = self(),
    Conn = spawn(fun() ->
        Loop = answer(peername, {ok, {{127, 0, 0, 1}, 4433}}),
        _ = Script(Loop),
        Loop ! {quic, self(), {closed, {peer, 0}}},
        Test ! {told, told_until_down(monitor(process, Loop))}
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
        {told, Told} -> Told
    end.

told_until_down(Mon) ->
    receive
        {quic_send_later, StreamId, IoData} ->
            [{later, StreamId, IoData} | told_until_down(Mon)];
        {quic_mark, Mark} ->
            [{mark, Mark} | told_until_down(Mon)];
        {quic_consumed, StreamId, Bytes} ->
            [{consumed, StreamId, Bytes} | told_until_down(Mon)];
        {quic_call, From, Ref, open_uni} ->
            From = reply(From, Ref, {ok, 3}),
            [{call, open_uni} | told_until_down(Mon)];
        {quic_call, From, Ref, Request} ->
            From = reply(From, Ref, ok),
            [{call, Request} | told_until_down(Mon)];
        {'DOWN', Mon, process, _Loop, _Reason} ->
            []
    end.

%% Without a process for the loop the connection is closed and its place comes back.
loop_that_cannot_start_gives_its_place_back_test() ->
    Counter = counters:new(1, [write_concurrency]),
    ok = counters:add(Counter, 1, 2),
    ProtoOpts = roadrunner_test_proto_opts:new(#{client_counter => Counter}),
    Me = self(),
    %% Stands in for the connection, whose close is a call.
    Conn = spawn_link(fun() ->
        receive
            {quic_call, From, Ref, Asked} ->
                Me ! {asked, Asked},
                From ! {quic_reply, Ref, ok}
        end
    end),
    ?assertEqual({ok, Me}, roadrunner_conn_loop_http3:started(Me, Conn, ProtoOpts)),
    ?assertEqual(2, counters:get(Counter, 1)),
    ?assertEqual(
        {error, no_process}, roadrunner_conn_loop_http3:started(no_process, Conn, ProtoOpts)
    ),
    ?assertEqual(1, counters:get(Counter, 1)),
    receive
        {asked, {close, _Code}} -> ok
    after 1000 -> error(not_closed)
    end.
