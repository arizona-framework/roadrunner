-module(roadrunner_quic_h3_frame).
-moduledoc false.

%% HTTP/3 frame codec (RFC 9114 §7). Frame type and length are QUIC
%% varints (`roadrunner_quic_varint`); the payload follows.
%%
%% Pure wire syntax only: this module parses bytes into typed frame
%% terms and encodes typed terms back to bytes. It does NOT enforce the
%% frame-sequence rules (SETTINGS first, DATA-after-HEADERS, control vs
%% request streams) — `roadrunner_conn_loop_http3` owns those.
%%
%% `read/3` reads a stream's frames as its bytes come, in chunks of any
%% size, each byte once: what a chunk leaves unfinished goes on as a
%% `partial()`, never as bytes to read again. A DATA payload is handed out
%% as it comes and an unknown one dropped, so only a frame that has to be
%% whole to be read is held, up to the size its caller allows. The error
%% reasons the loop tells apart are `{frame_error, settings, _}` (mapped
%% to H3_SETTINGS_ERROR upstream) and `{h2_reserved_frame, Type}` (the
%% HTTP/2-only types reserved by RFC 9114 §7.2.8).
%%
%% Encoders return `iodata()` so a large DATA/HEADERS payload is framed
%% by prepending a header, never copied.

-export([
    encode_data/1,
    encode_data/2,
    encode_headers/1,
    encode_settings/1,
    encode_goaway/1,
    encode_stream_type/1,
    read/3,
    decode_stream_type/1
]).

-export_type([frame/0, partial/0]).

%% RFC 9114 §7.2 frame types.
-define(FRAME_DATA, 16#00).
-define(FRAME_HEADERS, 16#01).
-define(FRAME_CANCEL_PUSH, 16#03).
-define(FRAME_SETTINGS, 16#04).
-define(FRAME_PUSH_PROMISE, 16#05).
-define(FRAME_GOAWAY, 16#07).
-define(FRAME_MAX_PUSH_ID, 16#0D).

%% RFC 9114 §6.2 unidirectional stream types.
-define(STREAM_CONTROL, 16#00).
-define(STREAM_PUSH, 16#01).
-define(STREAM_QPACK_ENCODER, 16#02).
-define(STREAM_QPACK_DECODER, 16#03).

%% RFC 9114 §7.2.4.1 settings identifiers we map to atoms; any other id
%% (extension / grease) is surfaced under its integer key.
-define(SETTINGS_QPACK_MAX_TABLE_CAPACITY, 16#01).
-define(SETTINGS_MAX_FIELD_SECTION_SIZE, 16#06).
-define(SETTINGS_QPACK_BLOCKED_STREAMS, 16#07).
-define(SETTINGS_ENABLE_CONNECT_PROTOCOL, 16#08).

%% The frames read whole: a payload that means nothing in part.
-type whole() ::
    headers | cancel_push | settings | push_promise | goaway | max_push_id.

%% A DATA frame is one `data` or more, each a piece of its payload. An
%% unknown frame, and one longer than its caller takes whole, come from
%% their type and length alone.
-type frame() ::
    {data, Piece :: binary()}
    | {headers, binary()}
    | {cancel_push, non_neg_integer()}
    | {settings, map()}
    | {push_promise, non_neg_integer(), binary()}
    | {goaway, non_neg_integer()}
    | {max_push_id, non_neg_integer()}
    | {too_large, whole()}
    | {unknown, Type :: non_neg_integer()}.

%% The frame a stream is in, kept from one chunk to the next:
%%
%% - a binary up to its payload: the bytes of its type and length so far,
%%   none (`<<>>`) between two frames;
%% - `{data, Left}`, and `{skipped, Left}` for a payload that is dropped,
%%   with the payload bytes still to come;
%% - `{Name, Left, Held}` for a frame read whole, with those held as well.
%%   Nothing reads them before the last one is in: the emulator adds to a
%%   binary in place only while nothing has matched on it, and copies all of
%%   it otherwise.
-type partial() ::
    binary()
    | {data | skipped, Left :: non_neg_integer()}
    | {whole(), Left :: non_neg_integer(), Held :: binary()}.

-type stream_type() ::
    control | qpack_encoder | qpack_decoder | push | {unknown, non_neg_integer()}.

-type read_result() ::
    {ok, frame(), Rest :: binary(), partial()}
    | {more, partial()}
    | {error, term()}.

%% =============================================================================
%% Frame encoding
%% =============================================================================

-doc "Encode a DATA frame (RFC 9114 §7.2.1) as an iolist.".
-spec encode_data(iodata()) -> iolist().
encode_data(Payload) ->
    encode_data(Payload, iolist_size(Payload)).

-doc """
Like `encode_data/1`, for a caller that already knows the payload size.
The payload is kept by reference, never flattened.
""".
-spec encode_data(iodata(), non_neg_integer()) -> iolist().
encode_data(Payload, Size) ->
    [roadrunner_quic_varint:encode(?FRAME_DATA), roadrunner_quic_varint:encode(Size), Payload].

-doc "Encode a HEADERS frame (RFC 9114 §7.2.2) wrapping a QPACK field section.".
-spec encode_headers(iodata()) -> iolist().
encode_headers(HeaderBlock) ->
    frame_io(?FRAME_HEADERS, HeaderBlock).

-doc """
Encode a SETTINGS frame (RFC 9114 §7.2.4) from a settings map. Every
entry in the map is emitted as an id+value varint pair, in
`maps:to_list/1` order.
""".
-spec encode_settings(map()) -> iolist().
encode_settings(Settings) ->
    frame_io(?FRAME_SETTINGS, encode_settings_pairs(maps:to_list(Settings))).

-doc "Encode a GOAWAY frame (RFC 9114 §7.2.6) naming the last stream id.".
-spec encode_goaway(non_neg_integer()) -> iolist().
encode_goaway(StreamId) ->
    frame_io(?FRAME_GOAWAY, roadrunner_quic_varint:encode(StreamId)).

-doc "Encode the leading stream-type varint for a server unidirectional stream.".
-spec encode_stream_type(control | qpack_encoder | qpack_decoder | push | non_neg_integer()) ->
    binary().
encode_stream_type(control) -> roadrunner_quic_varint:encode(?STREAM_CONTROL);
encode_stream_type(qpack_encoder) -> roadrunner_quic_varint:encode(?STREAM_QPACK_ENCODER);
encode_stream_type(qpack_decoder) -> roadrunner_quic_varint:encode(?STREAM_QPACK_DECODER);
encode_stream_type(push) -> roadrunner_quic_varint:encode(?STREAM_PUSH);
encode_stream_type(Type) when is_integer(Type) -> roadrunner_quic_varint:encode(Type).

%% A frame is its type varint, its length varint, then the payload. Kept
%% as an iolist so the (possibly large) payload is never recopied.
-spec frame_io(non_neg_integer(), iodata()) -> iolist().
frame_io(Type, Payload) ->
    [
        roadrunner_quic_varint:encode(Type),
        roadrunner_quic_varint:encode(iolist_size(Payload)),
        Payload
    ].

%% Encode each {id, value} setting as a varint pair, building the payload
%% by consing on the way out (no reverse, no quadratic binary append).
-spec encode_settings_pairs([{atom() | non_neg_integer(), non_neg_integer()}]) -> iolist().
encode_settings_pairs([]) ->
    [];
encode_settings_pairs([{Key, Value} | Rest]) ->
    [
        roadrunner_quic_varint:encode(setting_to_id(Key)),
        roadrunner_quic_varint:encode(Value)
        | encode_settings_pairs(Rest)
    ].

%% =============================================================================
%% Frame decoding
%% =============================================================================

-doc """
Read the next frame of a stream from `Bin`, the bytes that came after
`Partial` was returned (`<<>>` before the first ones).

- `{ok, Frame, Rest, Partial1}`: a frame, or a piece of a DATA one, with
  `Rest` still to be read with `Partial1`.
- `{more, Partial1}`: `Bin` is read to its end, and the bytes to come are to
  be read with `Partial1`, which is `<<>>` when they start a new frame.
- `{error, Reason}`: a malformed payload, or an HTTP/2-reserved frame type
  (RFC 9114 §7.1 / §7.2.8). `Reason` is a term the caller maps to an HTTP/3
  connection error code.

A frame read whole whose payload is over `Max` bytes is `{too_large, Name}`
as soon as its length is in, its payload then dropped as it comes.
""".
-spec read(binary(), partial(), Max :: non_neg_integer() | infinity) -> read_result().
read(<<>>, {data, _Left} = Partial, _Max) ->
    {more, Partial};
read(Bin, {data, Left}, _Max) ->
    data(Bin, Left);
read(Bin, {skipped, Left}, Max) ->
    case Bin of
        <<_:Left/binary, Rest/binary>> -> read(Rest, <<>>, Max);
        _ -> {more, {skipped, Left - byte_size(Bin)}}
    end;
read(Bin, {Name, Left, Held}, _Max) ->
    case Bin of
        <<Last:Left/binary, Rest/binary>> ->
            whole(Name, roadrunner_bin:append(Held, Last), Rest);
        _ ->
            {more, {Name, Left - byte_size(Bin), <<Held/binary, Bin/binary>>}}
    end;
read(Bin, Start, Max) ->
    %% `Start` is a type and length not all in, 15 bytes at most.
    Head = roadrunner_bin:append(Start, Bin),
    maybe
        {ok, Type, AfterType} ?= roadrunner_quic_varint:decode(Head),
        {ok, Length, Payload} ?= roadrunner_quic_varint:decode(AfterType),
        payload_begins(name(Type), Length, Payload, Max)
    else
        {more, _} -> {more, Head}
    end.

%% A frame's type and length are in, `Bin` starting with its payload.
-spec payload_begins(
    data | whole() | {h2_reserved | unknown, non_neg_integer()},
    non_neg_integer(),
    binary(),
    non_neg_integer() | infinity
) -> read_result().
payload_begins({h2_reserved, Type}, _Length, _Bin, _Max) ->
    %% RFC 9114 §7.2.8: the frame types HTTP/2 uses are reserved in HTTP/3 and
    %% receiving one is a connection error of type H3_FRAME_UNEXPECTED.
    {error, {h2_reserved_frame, Type}};
payload_begins({unknown, _Type} = Unknown, Length, Bin, _Max) ->
    {ok, Unknown, Bin, {skipped, Length}};
payload_begins(data, Length, Bin, _Max) ->
    data(Bin, Length);
payload_begins(Name, Length, Bin, Max) when Length > Max ->
    {ok, {too_large, Name}, Bin, {skipped, Length}};
payload_begins(Name, Length, _Bin, _Max) when
    Length > 8, (Name =:= goaway orelse Name =:= max_push_id orelse Name =:= cancel_push)
->
    %% An ID takes 8 bytes at most: more of them follow it (RFC 9114 §7.1).
    {error, {frame_error, Name, extra_data}};
payload_begins(Name, Length, Bin, Max) ->
    read(Bin, {Name, Length, <<>>}, Max).

%% What has come of a DATA payload with `Left` bytes to come, as one piece.
%% The first is handed out even with nothing in it, so the caller learns of
%% the frame as it begins.
-spec data(binary(), non_neg_integer()) -> read_result().
data(Bin, Left) ->
    case Bin of
        <<Piece:Left/binary, Rest/binary>> -> {ok, {data, Piece}, Rest, <<>>};
        _ -> {ok, {data, Bin}, <<>>, {data, Left - byte_size(Bin)}}
    end.

-spec name(non_neg_integer()) -> data | whole() | {h2_reserved | unknown, non_neg_integer()}.
name(?FRAME_DATA) ->
    data;
name(?FRAME_HEADERS) ->
    headers;
name(?FRAME_CANCEL_PUSH) ->
    cancel_push;
name(?FRAME_SETTINGS) ->
    settings;
name(?FRAME_PUSH_PROMISE) ->
    push_promise;
name(?FRAME_GOAWAY) ->
    goaway;
name(?FRAME_MAX_PUSH_ID) ->
    max_push_id;
name(Type) when Type =:= 16#02; Type =:= 16#06; Type =:= 16#08; Type =:= 16#09 ->
    {h2_reserved, Type};
%% Unknown / grease type (0x1f*N + 0x21), for the caller to ignore (RFC
%% 9114 §9).
name(Type) ->
    {unknown, Type}.

-spec whole(whole(), binary(), binary()) -> read_result().
whole(Name, Payload, Rest) ->
    case decode_payload(Name, Payload) of
        {error, _} = Error -> Error;
        Frame -> {ok, Frame, Rest, <<>>}
    end.

-spec decode_payload(whole(), binary()) -> frame() | {error, term()}.
decode_payload(headers, Payload) ->
    {headers, Payload};
decode_payload(settings, Payload) ->
    case decode_settings_pairs(Payload, #{}) of
        {ok, Settings} -> {settings, Settings};
        {error, Reason} -> {error, {frame_error, settings, Reason}}
    end;
decode_payload(push_promise, Payload) ->
    case roadrunner_quic_varint:decode(Payload) of
        {ok, PushId, HeaderBlock} -> {push_promise, PushId, HeaderBlock};
        {more, _} -> {error, {frame_error, push_promise, malformed_varint}}
    end;
decode_payload(Name, Payload) ->
    %% GOAWAY / MAX_PUSH_ID / CANCEL_PUSH: exactly one varint id; trailing
    %% bytes after it are malformed.
    case roadrunner_quic_varint:decode(Payload) of
        {ok, Id, <<>>} -> {Name, Id};
        {ok, _Id, _Extra} -> {error, {frame_error, Name, extra_data}};
        {more, _} -> {error, {frame_error, Name, malformed_varint}}
    end.

-doc """
Decode the leading stream-type varint of a peer unidirectional stream
(RFC 9114 §6.2): `{ok, Type, Rest} | {more, Need}`, where `Type` is
`control | qpack_encoder | qpack_decoder | push | {unknown, Id}`.
""".
-spec decode_stream_type(binary()) -> {ok, stream_type(), binary()} | {more, pos_integer()}.
decode_stream_type(Bin) ->
    case roadrunner_quic_varint:decode(Bin) of
        {ok, ?STREAM_CONTROL, Rest} -> {ok, control, Rest};
        {ok, ?STREAM_PUSH, Rest} -> {ok, push, Rest};
        {ok, ?STREAM_QPACK_ENCODER, Rest} -> {ok, qpack_encoder, Rest};
        {ok, ?STREAM_QPACK_DECODER, Rest} -> {ok, qpack_decoder, Rest};
        {ok, Type, Rest} -> {ok, {unknown, Type}, Rest};
        {more, Need} -> {more, Need}
    end.

%% =============================================================================
%% SETTINGS payload (RFC 9114 §7.2.4)
%% =============================================================================

%% Decode id+value varint pairs into a map. A forbidden HTTP/2 setting or
%% a duplicate identifier is an error (H3_SETTINGS_ERROR upstream);
%% unknown ids are kept under their integer key (RFC 9114 §7.2.4.1).
-spec decode_settings_pairs(binary(), map()) -> {ok, map()} | {error, term()}.
decode_settings_pairs(<<>>, Acc) ->
    {ok, Acc};
decode_settings_pairs(Data, Acc) ->
    maybe
        {ok, Id, AfterId} ?= roadrunner_quic_varint:decode(Data),
        {ok, Value, Rest} ?= roadrunner_quic_varint:decode(AfterId),
        add_setting(Id, Value, Rest, Acc)
    else
        {more, _} -> {error, malformed_varint}
    end.

-spec add_setting(non_neg_integer(), non_neg_integer(), binary(), map()) ->
    {ok, map()} | {error, term()}.
add_setting(Id, Value, Rest, Acc) ->
    case is_forbidden_setting(Id) of
        true ->
            {error, {forbidden_setting, Id}};
        false ->
            Key = id_to_setting(Id),
            case Acc of
                #{Key := _} -> {error, {duplicate_setting, Key}};
                _ -> decode_settings_pairs(Rest, Acc#{Key => Value})
            end
    end.

%% RFC 9114 §7.2.4.1: the HTTP/2 settings ENABLE_PUSH / MAX_CONCURRENT_STREAMS
%% / INITIAL_WINDOW_SIZE / MAX_FRAME_SIZE have no meaning in HTTP/3 and their
%% receipt is a connection error.
-spec is_forbidden_setting(non_neg_integer()) -> boolean().
is_forbidden_setting(16#02) -> true;
is_forbidden_setting(16#03) -> true;
is_forbidden_setting(16#04) -> true;
is_forbidden_setting(16#05) -> true;
is_forbidden_setting(_) -> false.

-spec setting_to_id(atom() | non_neg_integer()) -> non_neg_integer().
setting_to_id(qpack_max_table_capacity) -> ?SETTINGS_QPACK_MAX_TABLE_CAPACITY;
setting_to_id(max_field_section_size) -> ?SETTINGS_MAX_FIELD_SECTION_SIZE;
setting_to_id(qpack_blocked_streams) -> ?SETTINGS_QPACK_BLOCKED_STREAMS;
setting_to_id(enable_connect_protocol) -> ?SETTINGS_ENABLE_CONNECT_PROTOCOL;
setting_to_id(Id) when is_integer(Id) -> Id.

-spec id_to_setting(non_neg_integer()) -> atom() | non_neg_integer().
id_to_setting(?SETTINGS_QPACK_MAX_TABLE_CAPACITY) -> qpack_max_table_capacity;
id_to_setting(?SETTINGS_MAX_FIELD_SECTION_SIZE) -> max_field_section_size;
id_to_setting(?SETTINGS_QPACK_BLOCKED_STREAMS) -> qpack_blocked_streams;
id_to_setting(?SETTINGS_ENABLE_CONNECT_PROTOCOL) -> enable_connect_protocol;
id_to_setting(Id) -> Id.
