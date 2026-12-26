-module(roadrunner_quic_h3_frame_tests).

-include_lib("eunit/include/eunit.hrl").

-define(M, roadrunner_quic_h3_frame).

%% =============================================================================
%% Reading a stream's frames.
%% =============================================================================

%% The first frame of a stream that starts with `Bin`.
read(Bin) ->
    ?M:read(Bin, <<>>, infinity).

read_keeps_trailing_bytes_test() ->
    Frame = iolist_to_binary(?M:encode_data(<<"ab">>)),
    Buf = <<Frame/binary, 16#ff, 16#ee>>,
    ?assertEqual({ok, {data, <<"ab">>}, <<16#ff, 16#ee>>, <<>>}, read(Buf)).

read_unknown_grease_frame_test() ->
    %% Type 0x21 (a reserved/grease type) comes from its type and length, and
    %% its 3-byte payload is dropped as it comes, up to the next frame.
    ?assertEqual({ok, {unknown, 16#21}, <<16#aa>>, {skipped, 3}}, read(<<16#21, 3, 16#aa>>)),
    ?assertEqual({more, {skipped, 2}}, ?M:read(<<16#aa>>, {skipped, 3}, infinity)),
    ?assertEqual({more, {skipped, 2}}, ?M:read(<<>>, {skipped, 2}, infinity)),
    ?assertEqual(
        {ok, {headers, ~"h"}, <<9>>, <<>>},
        ?M:read(<<16#bb, 16#cc, 1, 1, "h", 9>>, {skipped, 2}, infinity)
    ),
    ?assertEqual({more, <<>>}, ?M:read(<<>>, {skipped, 0}, infinity)).

read_h2_reserved_frames_test() ->
    [
        begin
            Buf = <<Type, 0>>,
            ?assertEqual({error, {h2_reserved_frame, Type}}, read(Buf))
        end
     || Type <- [16#02, 16#06, 16#08, 16#09]
    ].

read_a_frame_of_any_length_test() ->
    %% What is not held whole has no limit but the largest a length can say.
    Most = 16#3FFFFFFFFFFFFFFF,
    Length = roadrunner_quic_varint:encode(Most),
    ?assertEqual({ok, {data, ~"a"}, <<>>, {data, Most - 1}}, read(<<0, Length/binary, "a">>)),
    ?assertEqual({ok, {unknown, 33}, ~"a", {skipped, Most}}, read(<<33, Length/binary, "a">>)).

read_data_as_it_comes_test() ->
    %% DATA type 0, length 5: the first piece comes with the header, empty
    %% if nothing of the payload is in, and the rest a piece per chunk.
    ?assertEqual({ok, {data, <<>>}, <<>>, {data, 5}}, read(<<0, 5>>)),
    ?assertEqual({ok, {data, <<1, 2>>}, <<>>, {data, 3}}, read(<<0, 5, 1, 2>>)),
    ?assertEqual({more, {data, 3}}, ?M:read(<<>>, {data, 3}, infinity)),
    ?assertEqual({ok, {data, <<3>>}, <<>>, {data, 2}}, ?M:read(<<3>>, {data, 3}, infinity)),
    ?assertEqual(
        {ok, {data, <<4, 5>>}, <<9>>, <<>>}, ?M:read(<<4, 5, 9>>, {data, 2}, infinity)
    ),
    ?assertEqual({ok, {data, <<>>}, <<>>, <<>>}, read(<<0, 0>>)).

read_type_and_length_in_pieces_test() ->
    %% A two-byte type and a four-byte length, a byte at a time.
    ?assertEqual({more, <<>>}, read(<<>>)),
    Read = fun(Byte, {more, Start}) -> ?M:read(<<Byte>>, Start, infinity) end,
    ?assertEqual(
        {more, <<16#40, 1, 16#80, 0, 0>>},
        lists:foldl(Read, {more, <<>>}, [16#40, 1, 16#80, 0, 0])
    ),
    ?assertEqual(
        {more, {headers, 7, <<>>}},
        lists:foldl(Read, {more, <<>>}, [16#40, 1, 16#80, 0, 0, 7])
    ).

read_holds_a_frame_until_it_is_whole_test() ->
    ?assertEqual({more, {headers, 2, ~"a"}}, read(<<1, 3, "a">>)),
    ?assertEqual({more, {headers, 1, ~"ab"}}, ?M:read(~"b", {headers, 2, ~"a"}, infinity)),
    ?assertEqual({more, {headers, 1, ~"ab"}}, ?M:read(<<>>, {headers, 1, ~"ab"}, infinity)),
    ?assertEqual(
        {ok, {headers, ~"abc"}, ~"d", <<>>}, ?M:read(~"cd", {headers, 1, ~"ab"}, infinity)
    ).

read_past_the_limit_test() ->
    %% A frame read whole is held up to `Max` bytes. A longer one is told
    %% from its length, before its payload comes, and that is dropped.
    ?assertEqual({ok, {headers, ~"abcde"}, <<>>, <<>>}, ?M:read(<<1, 5, "abcde">>, <<>>, 5)),
    ?assertEqual({ok, {too_large, headers}, <<>>, {skipped, 5}}, ?M:read(<<1, 5>>, <<>>, 4)),
    ?assertEqual(
        {ok, {too_large, settings}, ~"abcde", {skipped, 5}}, ?M:read(<<4, 5, "abcde">>, <<>>, 4)
    ),
    %% DATA and unknown frames are not held, whatever their length.
    ?assertEqual({ok, {data, ~"abcde"}, <<>>, <<>>}, ?M:read(<<0, 5, "abcde">>, <<>>, 4)),
    ?assertEqual({ok, {unknown, 33}, <<>>, {skipped, 5}}, ?M:read(<<33, 5>>, <<>>, 4)).

what_is_held_is_not_the_chunk_it_came_in_test() ->
    %% A few bytes kept of a chunk must not keep all of it alive.
    Data = binary:copy(~"x", 1000),
    Chunk = fun(Tail) -> <<(iolist_to_binary(?M:encode_data(Data)))/binary, Tail/binary>> end,
    [
        begin
            {ok, {data, Data}, Rest, Partial0} = read(Chunk(Tail)),
            Held =
                case ?M:read(Rest, Partial0, infinity) of
                    {more, {headers, _Left, Payload}} -> Payload;
                    {more, Start} -> Start
                end,
            ?assert(binary:referenced_byte_size(Held) =< 256)
        end
     || Tail <- [
            <<>>,
            <<16#40>>,
            <<1, 9>>,
            <<1, 9, "ab">>,
            %% Past 64 bytes the emulator makes a view of the chunk, no copy.
            <<1, 16#40, 200, (binary:copy(~"h", 100))/binary>>
        ]
    ].

read_single_id_extra_and_malformed_test() ->
    %% GOAWAY (type 0x07) whose payload carries a trailing byte after the id.
    Extra = <<16#07, 2, 5, 16#ff>>,
    ?assertEqual({error, {frame_error, goaway, extra_data}}, read(Extra)),
    %% MAX_PUSH_ID with a truncated (multi-byte) varint as its whole payload.
    Malformed = <<16#0d, 1, 16#40>>,
    ?assertEqual({error, {frame_error, max_push_id, malformed_varint}}, read(Malformed)).

read_single_id_past_its_size_test() ->
    %% An ID takes 8 bytes at most: a longer frame is malformed (RFC 9114
    %% §7.1) from its length, before any of it comes.
    [
        begin
            ?assertEqual({more, {Name, 8, <<>>}}, read(<<Type, 8>>)),
            ?assertEqual({error, {frame_error, Name, extra_data}}, read(<<Type, 9>>)),
            %% Past what the caller takes, it is that first.
            ?assertEqual(
                {ok, {too_large, Name}, <<>>, {skipped, 9}}, ?M:read(<<Type, 9>>, <<>>, 8)
            )
        end
     || {Type, Name} <- [{16#07, goaway}, {16#0D, max_push_id}, {16#03, cancel_push}]
    ].

read_push_promise_malformed_test() ->
    %% PUSH_PROMISE (type 5) whose payload is a truncated push-id varint.
    Buf = <<16#05, 1, 16#40>>,
    ?assertEqual({error, {frame_error, push_promise, malformed_varint}}, read(Buf)).

read_cancel_push_test() ->
    %% CANCEL_PUSH (type 0x03) carrying a single push-id varint.
    ?assertEqual({ok, {cancel_push, 5}, <<>>, <<>>}, read(<<16#03, 1, 5>>)).

%% =============================================================================
%% SETTINGS payload edge cases.
%% =============================================================================

read_settings_forbidden_and_duplicate_test() ->
    %% Each HTTP/2 setting forbidden in HTTP/3 (RFC 9114 §7.2.4.1):
    %% ENABLE_PUSH, MAX_CONCURRENT_STREAMS, INITIAL_WINDOW_SIZE, MAX_FRAME_SIZE.
    [
        begin
            Forbidden = <<16#04, 2, Id, 0>>,
            ?assertEqual(
                {error, {frame_error, settings, {forbidden_setting, Id}}}, read(Forbidden)
            )
        end
     || Id <- [16#02, 16#03, 16#04, 16#05]
    ],
    %% Duplicate identifier 0x06 (max_field_section_size).
    Dup = <<16#04, 4, 16#06, 1, 16#06, 2>>,
    ?assertEqual(
        {error, {frame_error, settings, {duplicate_setting, max_field_section_size}}},
        read(Dup)
    ).

read_settings_malformed_pairs_test() ->
    %% SETTINGS payload with an id but a truncated value varint.
    BadValue = <<16#04, 2, 16#06, 16#40>>,
    ?assertEqual({error, {frame_error, settings, malformed_varint}}, read(BadValue)),
    %% SETTINGS payload that is a single truncated id varint.
    BadId = <<16#04, 1, 16#40>>,
    ?assertEqual({error, {frame_error, settings, malformed_varint}}, read(BadId)).

read_settings_unknown_id_kept_as_integer_test() ->
    %% Unknown id 0x0b survives as its integer key (RFC 9114 §7.2.4.1).
    Buf = iolist_to_binary(?M:encode_settings(#{16#0b => 9})),
    ?assertEqual({ok, {settings, #{16#0b => 9}}, <<>>, <<>>}, read(Buf)).

read_settings_all_standard_ids_test() ->
    %% Every id that maps to an atom (ids 1, 6, 7, 8) decodes to its atom key.
    Buf = iolist_to_binary(
        ?M:encode_settings(#{
            qpack_max_table_capacity => 0,
            max_field_section_size => 65536,
            qpack_blocked_streams => 0,
            enable_connect_protocol => 1
        })
    ),
    Expected = #{
        qpack_max_table_capacity => 0,
        max_field_section_size => 65536,
        qpack_blocked_streams => 0,
        enable_connect_protocol => 1
    },
    ?assertEqual({ok, {settings, Expected}, <<>>, <<>>}, read(Buf)).

%% =============================================================================
%% decode_stream_type/1.
%% =============================================================================

decode_stream_type_more_test() ->
    ?assertMatch({more, _}, ?M:decode_stream_type(<<>>)),
    %% A multi-byte stream-type varint that is not fully buffered.
    ?assertMatch({more, _}, ?M:decode_stream_type(<<16#40>>)).
