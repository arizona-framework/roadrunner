-module(roadrunner_h3_frames_props).
-moduledoc """
Property-based tests for how `roadrunner_conn_loop_http3` reads the frames
of a request stream and of the client's control stream.

Invariant: a stream reads the same however its bytes are cut into chunks,
down to a byte each: the same fields, body and unfinished frame at its
end, or the same error. The streams are mostly requests in order, some with
a frame out of place, malformed or past a limit, and end anywhere, inside a
frame included.
""".

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct_property_test.hrl").

%% The request's body and field section limits, small enough to go past.
-define(MAX_BODY, 60).
-define(MAX_HEADERS, 40).

prop_any_split_of_a_request_reads_the_same() ->
    ?FORALL(
        {Bytes, Sizes},
        {cut_short([request_headers() | list(request_frame())]), list(integer(1, 30))},
        begin
            Whole = request([Bytes]),
            Whole =:= request(split(Bytes, Sizes)) andalso Whole =:= request(bytes(Bytes))
        end
    ).

prop_any_split_of_the_control_stream_reads_the_same() ->
    ?FORALL(
        {Bytes, Sizes},
        {cut_short([control_start() | list(control_frame())]), list(integer(1, 30))},
        begin
            Whole = control([Bytes]),
            Whole =:= control(split(Bytes, Sizes)) andalso Whole =:= control(bytes(Bytes))
        end
    ).

%% --- reading ---

%% What a request stream comes to over its `Chunks`.
request(Chunks) ->
    ProtoOpts = roadrunner_test_proto_opts:new(#{
        dispatch => {handler, some_mod, fun some_mod:handle/1, undefined}
    }),
    {ok, Empty} = roadrunner_qpack_table:set_capacity(4096, roadrunner_qpack_table:new(4096)),
    {ok, Table} = roadrunner_qpack_table:insert(~"x-trailer", ~"t", Empty),
    Read = fun(Chunk, Stream) ->
        roadrunner_conn_loop_http3:decode_request_frames(
            Chunk, Stream, ProtoOpts, ?MAX_HEADERS, Table
        )
    end,
    request(Chunks, Read, roadrunner_conn_loop_http3:new_request_stream(?MAX_BODY), no_ack).

request([], _Read, Stream, Ack) ->
    {read, fields(Stream), Ack};
request([Chunk | Rest], Read, Stream, Ack) ->
    case Read(Chunk, Stream) of
        {ok, Stream1} ->
            request(Rest, Read, Stream1, Ack);
        {ok, Stream1, Ack1} ->
            request(Rest, Read, Stream1, Ack1);
        {blocked, Ric, Stream1} ->
            %% The loop adds what comes after to what the stream holds.
            Fields = #{buf := Buf} = fields(Stream1),
            {blocked, Ric, Fields#{buf := iolist_to_binary([Buf | Rest])}};
        Refused ->
            Refused
    end.

fields(Stream) ->
    Fields = #{body := Body} = roadrunner_conn_loop_http3:request_stream_fields(Stream),
    Fields#{body := iolist_to_binary(Body)}.

%% What the client's control stream comes to over its `Chunks`.
control(Chunks) ->
    lists:foldl(
        fun
            (Chunk, {UniState, Critical}) ->
                roadrunner_conn_loop_http3:uni_event(UniState, Critical, Chunk, false);
            (_Chunk, ConnError) ->
                ConnError
        end,
        {{pending, <<>>}, #{}},
        Chunks
    ).

split(Bytes, [Size | Sizes]) when byte_size(Bytes) > Size ->
    <<Chunk:Size/binary, Rest/binary>> = Bytes,
    [Chunk | split(Rest, Sizes)];
split(Bytes, _Sizes) ->
    [Bytes].

bytes(Bytes) ->
    [<<Byte>> || <<Byte>> <= Bytes].

%% --- generators ---

%% The bytes of `Frames`, up to 12 of the last ones left out.
cut_short(Frames) ->
    ?LET(
        {Parts, Cut},
        {Frames, frequency([{2, 0}, {1, integer(1, 12)}])},
        begin
            Bytes = iolist_to_binary(Parts),
            binary:part(Bytes, 0, max(0, byte_size(Bytes) - Cut))
        end
    ).

request_headers() ->
    frequency([
        {12, frame(1, <<0, 0, 16#D1>>)},
        %% One that uses the entry the table holds, and one that waits for
        %% the next.
        {2, frame(1, <<2, 0, 16#80>>)},
        {1, frame(1, <<3, 0, 16#80>>)},
        {1, <<>>}
    ]).

request_frame() ->
    frequency([
        {12, frame(0, binary())},
        {4, frame(16#21, binary())},
        {2, frame(16#1021, binary())},
        %% One longer than all that comes of it.
        {1, ?LET(Piece, binary(), [<<0, 3:2, 16#3FFFFFFFFFFFFFFF:62>>, Piece])},
        {2, trailers()},
        {1, misplaced()}
    ]).

trailers() ->
    oneof([
        frame(1, iolist_to_binary(roadrunner_qpack:encode([{~"x-trailer", ~"t"}]))),
        frame(1, iolist_to_binary(roadrunner_qpack:encode([{~":path", ~"/"}]))),
        frame(1, <<2, 0, 16#80>>),
        frame(1, <<3, 0, 16#80>>),
        frame(1, binary:copy(<<0>>, ?MAX_HEADERS + 1))
    ]).

control_start() ->
    Settings = frame(4, <<6, 32, 16#21, 0>>),
    frequency([
        {8, ?LET(Frame, Settings, [0, Frame])},
        {1, ?LET(Frame, control_frame(), [0, Frame])}
    ]).

control_frame() ->
    frequency([
        {6, frame(16#21, binary())},
        {4, frame(16#0D, <<9>>)},
        {4, frame(7, <<4>>)},
        {1, frame(4, <<6, 32>>)},
        {1, misplaced()}
    ]).

%% Frames an error follows on one stream or the other: of the wrong kind,
%% malformed, or of a type HTTP/2 uses.
misplaced() ->
    oneof([
        frame(0, ~"data"),
        frame(1, <<0, 0, 16#D1>>),
        frame(4, <<3, 0>>),
        frame(5, <<16#40>>),
        frame(7, <<1, 2>>),
        frame(7, <<0:72>>),
        frame(3, <<5>>),
        frame(6, <<>>)
    ]).

%% A frame, its length in any of the varint sizes.
frame(Type, Payload) ->
    ?LET(
        {Bin, Size},
        {Payload, integer(1, 3)},
        [
            roadrunner_quic_varint:encode(Type),
            <<Size:2, (byte_size(Bin)):((1 bsl Size) * 8 - 2)>>,
            Bin
        ]
    ).
