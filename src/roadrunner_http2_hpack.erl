-module(roadrunner_http2_hpack).
-moduledoc false.

%% HPACK header compression for HTTP/2 (RFC 7541).
%%
%% HPACK encodes header lists as a sequence of representations,
%% each referring to a static (61-entry, RFC-defined) or dynamic
%% (per-connection, FIFO) header table. Names and values are
%% length-prefixed strings, optionally Huffman-encoded
%% (`roadrunner_http2_hpack_huffman`).
%%
%% This module exposes:
%%
%% - `new_decoder/1` / `new_encoder/1` — fresh per-connection
%%   contexts pinned at a max table size.
%% - `decode/2` — parse a header block fragment, mutating the
%%   decoder's dynamic table per the spec.
%% - `encode/2` — emit a header block, mutating the encoder's
%%   dynamic table.
%% - `set_max_table_size/2` — drop the configured maximum;
%%   decoders apply the change to inbound updates, encoders MUST
%%   emit a Dynamic Table Size Update on the next `encode/2`
%%   call.
%%
%% Each literal field is checked as it is decoded against RFC 9113
%% §8.2.1 (`roadrunner_http:valid_field_name/1` and
%% `valid_field_value/1`): a name that is not a lowercase RFC 9110 token
%% after a pseudo-header's leading `:` is `bad_header_name`; a
%% value with NUL, CR or LF, or leading or trailing SP or HTAB, is
%% `bad_header_value`. Fields from the static table are valid, and a
%% dynamic-table field was checked when its literal arrived, so a field
%% the table repeats costs nothing more.
%%
%% ## Representations (RFC 7541 §6)
%%
%% | Prefix bits | Meaning |
%% |----|---|
%% | `1xxxxxxx` | Indexed Header Field |
%% | `01xxxxxx` | Literal w/ Incremental Indexing — indexed/new name |
%% | `001xxxxx` | Dynamic Table Size Update |
%% | `0001xxxx` | Literal Never Indexed |
%% | `0000xxxx` | Literal w/o Indexing |
%%
%% The encoder here always uses Literal w/ Incremental Indexing
%% when emitting non-indexed pairs. Indexed-name + literal-value
%% takes priority when the name appears in the static table.

-export([
    new_decoder/1,
    new_encoder/1,
    decode/2,
    encode/2,
    set_max_table_size/2,
    max_table_size/1
]).

%% The RFC 7541 §5.1 prefixed-integer codec is byte-identical to QPACK's
%% RFC 9204 §4.1.1 prefixed integers, so `roadrunner_qpack` reuses these two
%% rather than duplicating the math. Exported for that cross-module use only.
-export([encode_integer/3, prefix_integer/3]).

-export_type([context/0, decode_error/0]).

%% RFC 7541 Appendix A — 61 static-table entries. Defined up here
%% so it expands in every later guard / arithmetic site below.
-define(STATIC_TABLE_LEN, 61).
%% Table size past which an encoder indexes its dynamic table (see the
%% `index` field). Maps up to 32 keys are flat sorted arrays searched
%% linearly, barely faster than the tuple scan; from 33 they are hash
%% tries, where a lookup is ~12 ns against ~640 ns to scan 64 entries.
-define(INDEX_MIN, 32).
%% How many blocks in a row may have other headers than the one that the encoder
%% remembers, until it remembers another one instead (`encode_kind/4`).
-define(OTHERS_MOST, 8).

-record(hpack_ctx, {
    %% Dynamic-table entries, newest at element 1 (lowest dynamic
    %% index, HPACK index 62). Eldest is dropped first when the size
    %% limit forces eviction.
    %% A tuple so decode-time index lookup is `element/2` (O(1)) — the
    %% hot path when a header-heavy request references a populated
    %% dynamic table. Insert (`insert_element/3`) and eviction (rebuild)
    %% are O(n), but the table is small (<=64 entries) and read far more
    %% often than it is mutated.
    table = {} :: tuple(),
    %% Sum of `byte_size(Name) + byte_size(Value) + 32` per entry,
    %% per RFC 7541 §4.1.
    size = 0 :: non_neg_integer(),
    %% Number of dynamic-table entries (always == tuple_size(table)),
    %% maintained on mutation so index lookups bounds-check against a
    %% field instead of recomputing the tuple arity on every call.
    count = 0 :: non_neg_integer(),
    %% Currently-applied table size limit. Starts at the value
    %% passed to `new_decoder/1` / `new_encoder/1` and changes via
    %% Dynamic Table Size Update reps (decoder side) or
    %% `set_max_table_size/2` + outbound update emission (encoder
    %% side).
    max_size :: non_neg_integer(),
    %% Cap on `max_size` — set by SETTINGS_HEADER_TABLE_SIZE from
    %% the peer. The runtime `max_size` cannot exceed it; any
    %% Dynamic Table Size Update for `N > limit` is a decode
    %% error.
    limit :: non_neg_integer(),
    %% Encoder-only: when the cap is lowered, the encoder MUST
    %% emit a Size Update before any other representation on the
    %% next `encode/2` call.
    pending_update = false :: boolean(),
    %% How many entries were inserted, for the encoder: the entry at table
    %% position `I` has sequence number `inserted - I + 1`, which stays put
    %% while newer entries push the entry's position up.
    inserted = 0 :: non_neg_integer(),
    %% Encoder-only lookup index, built once the table outgrows
    %% `?INDEX_MIN` entries and kept in step from then on:
    %% `{Name, Value}` and `Name` to the sequence number of their newest
    %% entry, which is what the linear scan from position 1 finds. The
    %% decoder never matches on content, so it never builds one.
    index = none :: none | {#{header() => pos_integer()}, #{binary() => pos_integer()}},
    %% Encoder-only: a block of each kind with the places of its headers, and how many
    %% there were since then that had others (`encode_kind/4`). The kinds are the
    %% responses with status 200, those with another one or requests, and trailers.
    ok = {0, []} :: remembered(),
    other = {0, []} :: remembered(),
    trailers = {0, []} :: remembered()
}).

-opaque context() :: #hpack_ctx{}.
-type header() :: {Name :: binary(), Value :: binary()}.
%% A header the encoder sent, and its place: the sequence number of its entry, or its
%% index in the static table as a negative number.
-type placed() :: {header(), Place :: integer()}.
-type remembered() :: {Others :: non_neg_integer(), [placed()]}.

-type decode_error() ::
    invalid_index
    | invalid_table_size
    | huffman_decode_error
    | bad_integer
    | bad_string
    | bad_header_name
    | bad_header_value
    | premature_end_of_block
    | table_size_update_after_block.

%% =============================================================================
%% Constructors
%% =============================================================================

-doc """
New decoder context with the given maximum dynamic-table size in
bytes (default per RFC 9113 §6.5.2 SETTINGS_HEADER_TABLE_SIZE is
4096).
""".
-spec new_decoder(non_neg_integer()) -> context().
new_decoder(MaxSize) ->
    #hpack_ctx{max_size = MaxSize, limit = MaxSize}.

-doc """
New encoder context with the given maximum dynamic-table size in
bytes.
""".
-spec new_encoder(non_neg_integer()) -> context().
new_encoder(MaxSize) ->
    #hpack_ctx{max_size = MaxSize, limit = MaxSize}.

-doc """
Update the maximum dynamic-table size cap. The peer's
SETTINGS_HEADER_TABLE_SIZE is the cap on `max_size`; the actual
runtime size adjusts via Dynamic Table Size Update reps.

For an encoder, this also flags `pending_update` so the next
`encode/2` call will emit a Size Update before any header
representations.
""".
-spec set_max_table_size(non_neg_integer(), context()) -> context().
set_max_table_size(NewLimit, #hpack_ctx{} = Ctx) ->
    Ctx1 =
        case NewLimit < Ctx#hpack_ctx.max_size of
            true ->
                Evicted = evict_to(NewLimit, Ctx),
                Evicted#hpack_ctx{
                    max_size = NewLimit, ok = {0, []}, other = {0, []}, trailers = {0, []}
                };
            false ->
                Ctx
        end,
    Ctx1#hpack_ctx{limit = NewLimit, pending_update = true}.

-doc """
The current maximum dynamic-table size cap (the value last set by
`set_max_table_size/2`, or the initial size). Lets a caller skip a
redundant `set_max_table_size/2` (and its Size Update) when the cap
is unchanged.
""".
-spec max_table_size(context()) -> non_neg_integer().
max_table_size(#hpack_ctx{limit = Limit}) ->
    Limit.

%% =============================================================================
%% decode/2 — parse a header block fragment
%% =============================================================================

-doc """
Decode a header block fragment, mutating the dynamic table per
the spec. Returns the decoded header list plus the new context.

`Bin` MUST be a complete header block — incremental decode
across CONTINUATION frames is the caller's responsibility (the
caller concatenates the HEADERS payload + each CONTINUATION
fragment before passing here).
""".
-spec decode(binary(), context()) ->
    {ok, [header()], context()} | {error, decode_error()}.
decode(Bin, Ctx) ->
    %% Third arg is the "updates still permitted" flag (RFC 7541
    %% §4.2): a Dynamic Table Size Update MUST appear at the very
    %% start of a header block. Once any header representation
    %% has been decoded, the flag flips to `false` and any
    %% subsequent update is COMPRESSION_ERROR.
    decode_loop(Bin, Ctx, true).

%% Byte-aligned dispatch on the representation's first byte (RFC 7541
%% §6): the type bits are a numeric range, so a `>=` guard picks the
%% clause and `band` takes the integer prefix, instead of matching
%% bitstring fields and decoding every prefix through the generic
%% N-bit `decode_integer/2`. About half the time on an indexed-heavy
%% block (a warm 11-header browser request: 515 ns -> 304 ns).
-spec decode_loop(binary(), context(), boolean()) ->
    {ok, [header()], context()} | {error, decode_error()}.
decode_loop(<<>>, Ctx, _) ->
    {ok, [], Ctx};
decode_loop(<<B, Rest/binary>>, Ctx, _UpdatesAllowed) when B >= 16#80 ->
    %% 1xxxxxxx — Indexed Header Field. 7-bit integer prefix.
    maybe
        {ok, Index, Rest1} ?= prefix_integer(B band 16#7F, 16#7F, Rest),
        {ok, Header} ?= lookup_indexed(Index, Ctx),
        {ok, Tail, Ctx2} ?= decode_loop(Rest1, Ctx, false),
        {ok, [Header | Tail], Ctx2}
    end;
decode_loop(<<B, H:1, Len:7, Body:Len/binary, Rest/binary>>, Ctx, _UpdatesAllowed) when
    B > 16#40, B < 16#7F, Len < 127
->
    %% 01xxxxxx — Literal w/ Incremental Indexing, indexed name, the
    %% name index and value length each within their prefix (almost
    %% every literal). Matched in the clause head, so the rest stays a
    %% match context instead of coming back through `{ok, X, Rest}`
    %% tuples from the generic clause below.
    maybe
        {ok, {Name, _}} ?= lookup(B band 16#3F, Ctx),
        {ok, Value} ?= string_value(H, Body),
        ok ?= validate_value(Value),
        Header = {Name, Value},
        {ok, Tail, Ctx2} ?= decode_loop(Rest, insert(decoded, Header, Ctx), false),
        {ok, [Header | Tail], Ctx2}
    end;
decode_loop(
    <<16#40, NH:1, NLen:7, NBody:NLen/binary, VH:1, VLen:7, VBody:VLen/binary, Rest/binary>>,
    Ctx,
    _UpdatesAllowed
) when NLen < 127, VLen < 127 ->
    %% Literal w/ Incremental Indexing, new name, both lengths within
    %% their prefix.
    maybe
        {ok, Header} ?= new_name_literal(NH, NBody, VH, VBody),
        {ok, Tail, Ctx2} ?= decode_loop(Rest, insert(decoded, Header, Ctx), false),
        {ok, [Header | Tail], Ctx2}
    end;
decode_loop(<<B, Rest/binary>>, Ctx, _UpdatesAllowed) when B >= 16#40 ->
    %% 01xxxxxx — Literal w/ Incremental Indexing. 6-bit name index.
    maybe
        {ok, Header, Rest1} ?= decode_literal(B band 16#3F, 16#3F, Rest, Ctx),
        Ctx2 = insert(decoded, Header, Ctx),
        {ok, Tail, Ctx3} ?= decode_loop(Rest1, Ctx2, false),
        {ok, [Header | Tail], Ctx3}
    end;
decode_loop(<<B, _/binary>>, _Ctx, false) when B >= 16#20 ->
    %% RFC 7541 §4.2: a Dynamic Table Size Update is only legal
    %% at the start of a header block.
    {error, table_size_update_after_block};
decode_loop(<<B, Rest/binary>>, Ctx, true) when B >= 16#20 ->
    %% 001xxxxx — Dynamic Table Size Update. 5-bit prefix.
    case prefix_integer(B band 16#1F, 16#1F, Rest) of
        {ok, NewSize, Rest1} when NewSize =< Ctx#hpack_ctx.limit ->
            Ctx1 = evict_to(NewSize, Ctx),
            Ctx2 = Ctx1#hpack_ctx{max_size = NewSize},
            decode_loop(Rest1, Ctx2, true);
        {ok, _, _} ->
            {error, invalid_table_size};
        {error, _} = E ->
            E
    end;
decode_loop(<<B, H:1, Len:7, Body:Len/binary, Rest/binary>>, Ctx, _UpdatesAllowed) when
    B band 16#0F =/= 0, B band 16#0F =/= 16#0F, Len < 127
->
    %% 0001xxxx / 0000xxxx with an indexed name, the inline shape of
    %% the first literal clause above; the table is left as it is.
    maybe
        {ok, {Name, _}} ?= lookup(B band 16#0F, Ctx),
        {ok, Value} ?= string_value(H, Body),
        ok ?= validate_value(Value),
        Header = {Name, Value},
        {ok, Tail, Ctx2} ?= decode_loop(Rest, Ctx, false),
        {ok, [Header | Tail], Ctx2}
    end;
decode_loop(
    <<B, NH:1, NLen:7, NBody:NLen/binary, VH:1, VLen:7, VBody:VLen/binary, Rest/binary>>,
    Ctx,
    _UpdatesAllowed
) when B band 16#0F =:= 0, NLen < 127, VLen < 127 ->
    %% 0001xxxx / 0000xxxx with a new name, both lengths within their
    %% prefix.
    maybe
        {ok, Header} ?= new_name_literal(NH, NBody, VH, VBody),
        {ok, Tail, Ctx2} ?= decode_loop(Rest, Ctx, false),
        {ok, [Header | Tail], Ctx2}
    end;
decode_loop(<<B, Rest/binary>>, Ctx, _UpdatesAllowed) ->
    %% 0001xxxx — Literal Never Indexed, or 0000xxxx — Literal w/o
    %% Indexing; both have a 4-bit name index. Never Indexed decodes
    %% identically: the difference only matters to intermediaries that
    %% re-encode (RFC 7541 §6.2.3 sensitive header field).
    maybe
        {ok, Header, Rest1} ?= decode_literal(B band 16#0F, 16#0F, Rest, Ctx),
        {ok, Tail, Ctx2} ?= decode_loop(Rest1, Ctx, false),
        {ok, [Header | Tail], Ctx2}
    end.

%% An integer whose N-bit prefix value is `Prefix` (RFC 7541 §5.1): a
%% prefix below its all-ones `Max` is the whole value, otherwise the
%% continuation bytes follow. Exported for QPACK, which shares the
%% integer encoding (RFC 9204 §4.1.1).
-doc false.
-spec prefix_integer(non_neg_integer(), pos_integer(), binary()) ->
    {ok, non_neg_integer(), binary()} | {error, bad_integer}.
prefix_integer(Max, Max, Rest) ->
    decode_integer_continuation(Rest, Max, 0);
prefix_integer(Prefix, _Max, Rest) ->
    {ok, Prefix, Rest}.

-spec decode_literal(non_neg_integer(), pos_integer(), binary(), context()) ->
    {ok, header(), binary()} | {error, decode_error()}.
decode_literal(Prefix, Max, Rest, Ctx) ->
    maybe
        {ok, NameIdx, AfterIdx} ?= prefix_integer(Prefix, Max, Rest),
        decode_literal_with_name(NameIdx, AfterIdx, Ctx)
    end.

-spec decode_literal_with_name(non_neg_integer(), binary(), context()) ->
    {ok, header(), binary()} | {error, decode_error()}.
decode_literal_with_name(0, AfterIdx, _Ctx) ->
    %% New name — name + value both follow inline.
    maybe
        {ok, Name, AfterName} ?= decode_string(AfterIdx),
        ok ?= validate_name(Name),
        {ok, Value, Rest} ?= decode_string(AfterName),
        ok ?= validate_value(Value),
        {ok, {Name, Value}, Rest}
    end;
decode_literal_with_name(NameIdx, AfterIdx, Ctx) ->
    %% Indexed name — value follows inline.
    maybe
        {ok, {Name, _}} ?= lookup(NameIdx, Ctx),
        {ok, Value, Rest} ?= decode_string(AfterIdx),
        ok ?= validate_value(Value),
        {ok, {Name, Value}, Rest}
    end.

%% =============================================================================
%% encode/2 — emit a header block
%% =============================================================================

-doc """
Encode a header list into a header block fragment, mutating the
dynamic table per the spec. Returns the wire bytes plus the new
context.

The encoder uses Indexed Header Field whenever the
{Name, Value} pair is already in the static or dynamic table;
otherwise emits Literal w/ Incremental Indexing with indexed
name (when the name alone is in the table) or new name. Field
values are NOT Huffman-encoded by this implementation — that's
a future optimization (the codec exists; the choice of when to
use it has subtle interop implications and is left for a later
phase).
""".
-spec encode([header()], context()) -> {iodata(), context()}.
encode(Headers, Ctx0) ->
    {SizeUpdate, Ctx1} = take_pending_update(ensure_index(Ctx0)),
    {Body, Ctx2} = encode_block(Headers, Ctx1),
    {[SizeUpdate, Body], Ctx2}.

-spec take_pending_update(context()) -> {iodata(), context()}.
take_pending_update(#hpack_ctx{pending_update = false} = Ctx) ->
    {[], Ctx};
take_pending_update(#hpack_ctx{pending_update = true, max_size = N} = Ctx) ->
    {encode_size_update(N), Ctx#hpack_ctx{pending_update = false}}.

%% By kind, so that a 404, a 100 Continue or the trailers of a gRPC response do not take
%% the place of what comes again after them. What a block begins with needs no place:
%% `:status 200`, by far the most common one, is number 8 of the static table, and the
%% others are found there at once.
-spec encode_block([header()], context()) -> {iodata(), context()}.
encode_block([{~":status", ~"200"} | Headers], Ctx) ->
    encode_kind(#hpack_ctx.ok, Headers, Ctx, [<<(16#80 bor 8)>>]);
encode_block([{<<$:, _/binary>>, _} = First | Headers], Ctx0) ->
    {Bytes, Ctx} = encode_each([First], Ctx0, []),
    encode_kind(#hpack_ctx.other, Headers, Ctx, Bytes);
encode_block(Trailers, Ctx) ->
    encode_kind(#hpack_ctx.trailers, Trailers, Ctx, []).

%% Most blocks have the headers of one before, but for a few. So the encoder remembers
%% where those of a block are, and only searches for a header that was not among them.
%% The search would find the same place: the table holds no header twice.
%%
%% A block with other headers is encoded with searches alone, which costs what it did
%% before, and the one that is remembered stays: where two kinds take turns, at least
%% one is found. If it does not come again for a while, the next one is remembered.
-spec encode_kind(pos_integer(), [header()], context(), [iodata()]) -> {iodata(), context()}.
encode_kind(_Kind, [], Ctx, Acc) ->
    {lists:reverse(Acc), Ctx};
encode_kind(Kind, Headers, Ctx0, Acc0) ->
    {Others, Last} = element(Kind, Ctx0),
    Known =
        case Others of
            ?OTHERS_MOST -> [];
            _Fewer -> Last
        end,
    case encode_like(Headers, Known, same, Ctx0, Acc0, []) of
        {Body, Ctx, same} when Others =:= 0 -> {Body, Ctx};
        {Body, Ctx, same} -> {Body, setelement(Kind, Ctx, {0, Known})};
        {Body, Ctx, others} -> {Body, setelement(Kind, Ctx, {Others + 1, Last})};
        {Body, Ctx, Placed} -> {Body, setelement(Kind, Ctx, {0, still_there(Placed, Ctx0, Ctx)})}
    end.

%% A block with more headers than the table holds pushed some of its own out again. They
%% would be found gone next time, and be kept alive for nothing until then.
-spec still_there([placed()], context(), context()) -> [placed()].
still_there(Placed, #hpack_ctx{inserted = Before}, #hpack_ctx{inserted = Now, count = Count}) ->
    case Now - Before =< Count of
        true -> Placed;
        false -> []
    end.

%% `Last` is what is left of the block that is remembered. It goes along by name, so a
%% header more or less costs only itself. Two in a row that do not fit say that this
%% block has other headers.
%%
%% Tail-recursive: the dynamic-table context threads forward as an
%% argument and the per-header iodata conses in reverse (flipped once
%% at the end), rather than unpacking and repacking the
%% `{iodata(), context()}` tuple on every frame as body recursion does.
%% So do the headers with their places, to be remembered instead, unless
%% all are the `same`. `more` says that the last one did not fit.
-spec encode_like(
    [header()], [placed()], same | changed | more, context(), [iodata()], [placed()]
) -> {iodata(), context(), same | others | [placed()]}.
encode_like(
    [{Name, Value} = Header | Rest], [{{Name, Known}, Place} = Placed | Last], Fit, Ctx, Acc, Now
) ->
    case Value =:= Known andalso index_at(Place, Ctx) of
        Idx when is_integer(Idx) ->
            NextFit =
                case Fit of
                    same -> same;
                    _ -> changed
                end,
            encode_like(Rest, Last, NextFit, Ctx, [encode_indexed(Idx) | Acc], [Placed | Now]);
        _OtherValueOrEvicted ->
            search(Header, Rest, Last, changed, Ctx, Acc, Now)
    end;
encode_like([Header | _] = Headers, [_Gone | [{Header, _} | _] = Last], _Fit, Ctx, Acc, Now) ->
    encode_like(Headers, Last, changed, Ctx, Acc, Now);
encode_like([Header | Rest], [], _Fit, Ctx, Acc, Now) ->
    search(Header, Rest, [], changed, Ctx, Acc, Now);
encode_like([_ | _] = Headers, _Last, more, Ctx0, Acc, _Now) ->
    {Body, Ctx} = encode_each(Headers, Ctx0, Acc),
    {Body, Ctx, others};
encode_like([Header | Rest], Last, _Fit, Ctx, Acc, Now) ->
    search(Header, Rest, Last, more, Ctx, Acc, Now);
encode_like([], [], same, Ctx, Acc, _Now) ->
    {lists:reverse(Acc), Ctx, same};
encode_like([], _Last, _Fit, Ctx, Acc, Now) ->
    {lists:reverse(Acc), Ctx, lists:reverse(Now)}.

%% A header whose place is not known goes the usual way, and is remembered with the
%% place it has then, unless it is too large for the table.
-spec search(
    header(), [header()], [placed()], changed | more, context(), [iodata()], [placed()]
) -> {iodata(), context(), same | others | [placed()]}.
search({Name, Value} = Header, Rest, Last, Fit, Ctx0, Acc, Now) ->
    case full_match(Name, Value, Ctx0) of
        none ->
            {Bytes, Ctx} = encode_literal(Header, Ctx0),
            Placed =
                case Ctx0 of
                    #hpack_ctx{inserted = Before} when Before =:= Ctx#hpack_ctx.inserted -> Now;
                    _ -> [placed(?STATIC_TABLE_LEN + 1, Ctx) | Now]
                end,
            encode_like(Rest, Last, Fit, Ctx, [Bytes | Acc], Placed);
        Idx ->
            Placed = [placed(Idx, Ctx0) | Now],
            encode_like(Rest, Last, Fit, Ctx0, [encode_indexed(Idx) | Acc], Placed)
    end.

%% What is at an index, with its place: the table's own, so that remembering it keeps
%% nothing more alive.
-spec placed(pos_integer(), context()) -> placed().
placed(Idx, _Ctx) when Idx =< ?STATIC_TABLE_LEN ->
    {lookup_static(Idx), -Idx};
placed(Idx, #hpack_ctx{table = Table, inserted = Inserted}) ->
    Position = Idx - ?STATIC_TABLE_LEN,
    {element(Position, Table), Inserted - Position + 1}.

%% The index of what has that place, `none` once its entry was evicted.
-spec index_at(integer(), context()) -> pos_integer() | none.
index_at(Place, _Ctx) when Place < 0 ->
    -Place;
index_at(Place, #hpack_ctx{inserted = Inserted, count = Count}) ->
    case Inserted - Place + 1 of
        Position when Position =< Count -> ?STATIC_TABLE_LEN + Position;
        _Evicted -> none
    end.

-spec encode_each([header()], context(), [iodata()]) -> {iodata(), context()}.
encode_each([], Ctx, Acc) ->
    {lists:reverse(Acc), Ctx};
encode_each([{Name, Value} = Header | Rest], Ctx, Acc) ->
    %% `full_match/3` and `name_match/2` return a bare
    %% `pos_integer() | none` — skipping the prior `{ok, _}` tuple
    %% wrapper avoids a per-lookup heap alloc on the dyn-table hit
    %% path (static-table hits are literal constants in the BEAM
    %% pool, so the saving is on dynamic lookups specifically).
    case full_match(Name, Value, Ctx) of
        none ->
            {Bytes, Ctx1} = encode_literal(Header, Ctx),
            encode_each(Rest, Ctx1, [Bytes | Acc]);
        Idx ->
            encode_each(Rest, Ctx, [encode_indexed(Idx) | Acc])
    end.

%% A header that is in neither table, and is in the encoder's own from now on.
-spec encode_literal(header(), context()) -> {iodata(), context()}.
encode_literal({Name, Value} = Header, Ctx) ->
    Bytes =
        case name_match(Name, Ctx) of
            none -> encode_literal_new_name(Name, Value);
            NameIdx -> encode_literal_indexed_name(NameIdx, Value)
        end,
    {Bytes, insert(encoded, Header, Ctx)}.

%% Build the encoder's lookup index on the first `encode/2` that finds
%% its table holding more than `?INDEX_MIN` entries.
-spec ensure_index(context()) -> context().
ensure_index(#hpack_ctx{index = none, count = Count} = Ctx) when Count > ?INDEX_MIN ->
    #hpack_ctx{table = Table, inserted = Inserted} = Ctx,
    Ctx#hpack_ctx{index = build_index(Table, Count, Inserted)};
ensure_index(Ctx) ->
    Ctx.

%% Index every entry from the eldest (position `I = Count`) to the
%% newest, so a newer duplicate overwrites an older one.
-spec build_index(tuple(), non_neg_integer(), non_neg_integer()) ->
    {#{header() => pos_integer()}, #{binary() => pos_integer()}}.
build_index(Table, Count, Inserted) ->
    lists:foldl(
        fun(I, Index) -> index_put(element(I, Table), Inserted - I + 1, Index) end,
        {#{}, #{}},
        lists:seq(Count, 1, -1)
    ).

-spec index_put(header(), pos_integer(), {map(), map()}) -> {map(), map()}.
index_put({Name, _} = Header, Seq, {Full, Names}) ->
    {Full#{Header => Seq}, Names#{Name => Seq}}.

%% Drop an evicted entry's keys. Its `{Name, Value}` key is always its
%% own: the encoder never inserts an entry it could have indexed, so the
%% table holds no duplicates. Its `Name` key may have been taken over by
%% a newer entry with the same name, which stays.
-spec index_drop(header(), pos_integer(), none | {map(), map()}) -> none | {map(), map()}.
index_drop(_Header, _Seq, none) ->
    none;
index_drop({Name, _} = Header, Seq, {Full, Names}) ->
    {
        maps:remove(Header, Full),
        case Names of
            #{Name := Seq} -> maps:remove(Name, Names);
            #{} -> Names
        end
    }.

-spec encode_indexed(pos_integer()) -> iodata().
encode_indexed(Idx) ->
    encode_integer(7, 16#80, Idx).

-spec encode_literal_indexed_name(pos_integer(), binary()) -> iodata().
encode_literal_indexed_name(NameIdx, Value) ->
    [encode_integer(6, 16#40, NameIdx), encode_string(Value)].

-spec encode_literal_new_name(binary(), binary()) -> iodata().
encode_literal_new_name(Name, Value) ->
    [<<16#40>>, encode_string(Name), encode_string(Value)].

-spec encode_size_update(non_neg_integer()) -> iodata().
encode_size_update(N) ->
    encode_integer(5, 16#20, N).

%% =============================================================================
%% Integer codec (RFC 7541 §5.1)
%% =============================================================================

%% The continuation bytes of a prefixed integer whose prefix was all
%% ones (`I` so far, `M` the next shift): 7 bits per byte, the high bit
%% set on every byte but the last. A ninth byte with the high bit set
%% (past 56 bits of value) is rejected as `bad_integer`.
-spec decode_integer_continuation(binary(), non_neg_integer(), non_neg_integer()) ->
    {ok, non_neg_integer(), binary()} | {error, bad_integer}.
decode_integer_continuation(<<0:1, Bits:7, Rest/bitstring>>, I, M) ->
    {ok, I + (Bits bsl M), Rest};
decode_integer_continuation(<<1:1, Bits:7, Rest/bitstring>>, I, M) when M < 56 ->
    decode_integer_continuation(Rest, I + (Bits bsl M), M + 7);
decode_integer_continuation(_, _, _) ->
    {error, bad_integer}.

%% Encode an integer with an N-bit prefix and a leading byte that
%% has the prefix-bit pattern set in its high bits (encoded by
%% caller via `Marker bor I` for the prefix byte).
-doc false.
-spec encode_integer(pos_integer(), 0..255, non_neg_integer()) -> iodata().
encode_integer(N, Marker, I) ->
    Max = (1 bsl N) - 1,
    case I < Max of
        true ->
            <<(Marker bor I):8>>;
        false ->
            [<<(Marker bor Max):8>>, encode_integer_continuation(I - Max)]
    end.

-spec encode_integer_continuation(non_neg_integer()) -> iodata().
encode_integer_continuation(I) when I < 128 ->
    <<I:8>>;
encode_integer_continuation(I) ->
    [<<1:1, (I band 16#7F):7>>, encode_integer_continuation(I bsr 7)].

%% =============================================================================
%% String codec (RFC 7541 §5.2)
%% =============================================================================

%% H bit + 7-bit length prefix, then the octets (RFC 7541 §5.2). A
%% length below 127, almost every header string, is the prefix itself.
-spec decode_string(binary()) ->
    {ok, binary(), binary()} | {error, decode_error()}.
decode_string(<<H:1, Len:7, Rest/binary>>) when Len < 127 ->
    string_body(H, Len, Rest);
decode_string(<<H:1, _:7, Rest/binary>>) ->
    maybe
        {ok, Len, AfterLen} ?= decode_integer_continuation(Rest, 127, 0),
        string_body(H, Len, AfterLen)
    end;
decode_string(<<>>) ->
    {error, bad_string}.

-spec string_body(0..1, non_neg_integer(), binary()) ->
    {ok, binary(), binary()} | {error, decode_error()}.
string_body(H, Len, Rest) ->
    case Rest of
        <<Body:Len/binary, Tail/binary>> -> decode_string_body(H, Body, Tail);
        _ -> {error, premature_end_of_block}
    end.

-spec decode_string_body(0..1, binary(), binary()) ->
    {ok, binary(), binary()} | {error, huffman_decode_error}.
decode_string_body(H, Body, Tail) ->
    maybe
        {ok, Value} ?= string_value(H, Body),
        {ok, Value, Tail}
    end.

%% A string's octets as sent (H = 0) or Huffman-decoded (H = 1).
-spec string_value(0..1, binary()) -> {ok, binary()} | {error, huffman_decode_error}.
string_value(0, Body) ->
    {ok, Body};
string_value(1, Body) ->
    case roadrunner_http2_hpack_huffman:decode(Body) of
        {ok, _} = Ok -> Ok;
        {error, _} -> {error, huffman_decode_error}
    end.

%% A literal's new name and its value, checked in the order the generic
%% path checks them.
-spec new_name_literal(0..1, binary(), 0..1, binary()) ->
    {ok, header()} | {error, decode_error()}.
new_name_literal(NH, NBody, VH, VBody) ->
    maybe
        {ok, Name} ?= string_value(NH, NBody),
        ok ?= validate_name(Name),
        {ok, Value} ?= string_value(VH, VBody),
        ok ?= validate_value(Value),
        {ok, {Name, Value}}
    end.

%% Plain (non-Huffman) string emission. The encoder picks Huffman
%% only when it shortens the output; for now we emit raw to keep
%% encode deterministic. Future optimization: add a Huffman-when-
%% shorter path.
-spec encode_string(binary()) -> iodata().
encode_string(Bin) ->
    [encode_integer(7, 0, byte_size(Bin)), Bin].

%% =============================================================================
%% Header name validation (RFC 9113 §8.2)
%% =============================================================================

-spec validate_name(binary()) -> ok | {error, bad_header_name}.
validate_name(Name) ->
    case roadrunner_http:valid_field_name(Name) of
        true -> ok;
        false -> {error, bad_header_name}
    end.

-spec validate_value(binary()) -> ok | {error, bad_header_value}.
validate_value(Value) ->
    case roadrunner_http:valid_field_value(Value) of
        true -> ok;
        false -> {error, bad_header_value}
    end.

%% =============================================================================
%% Index lookup + table mutation
%% =============================================================================

%% Callers (decode_loop on indexed-header rep, decode_literal on
%% indexed-name lookups) always pass a positive `Idx` — index 0 is
%% caught upstream as a protocol error. The only failure mode is
%% Idx > 61 + |dynamic table|.
-spec lookup(pos_integer(), context()) -> {ok, header()} | {error, invalid_index}.
lookup(Idx, _Ctx) when Idx =< ?STATIC_TABLE_LEN ->
    {ok, lookup_static(Idx)};
lookup(Idx, #hpack_ctx{table = Table, count = Count}) ->
    DynIdx = Idx - ?STATIC_TABLE_LEN,
    case DynIdx =< Count of
        true -> {ok, element(DynIdx, Table)};
        false -> {error, invalid_index}
    end.

%% Like `lookup/2` but rejects index 0 — RFC 7541 §6.1 disallows
%% Indexed Header Field with index 0. Used from the `decode_loop`
%% Indexed Header Field clause where `maybe`'s `?=` can't easily
%% guard the `Index =:= 0` early-exit.
-spec lookup_indexed(non_neg_integer(), context()) ->
    {ok, header()} | {error, invalid_index}.
lookup_indexed(0, _Ctx) -> {error, invalid_index};
lookup_indexed(Idx, Ctx) -> lookup(Idx, Ctx).

%% An entry outlives the block it came in, and a view would keep everything it is a part
%% of alive. So the decoder's entries are copies.
%%
%% The encoder's are mostly what an application has as constants, and stay what they are:
%% the same term again is found equal at once. One that is a part of something larger is
%% copied, such as a value taken from a request's body. A small binary can be one as
%% well, when others were appended to it. For small ones OTP 27 tells eight times their
%% size, so up to that much counts as their own. (One that is appended to afterwards, in
%% this same process, would keep that too. What a handler gives comes in a message.)
-spec entry(decoded | encoded, header()) -> header().
entry(decoded, {Name, Value}) ->
    {binary:copy(Name), binary:copy(Value)};
entry(encoded, {Name, Value} = Header) ->
    Kept = binary:referenced_byte_size(Name) + binary:referenced_byte_size(Value),
    case Kept > 8 * (byte_size(Name) + byte_size(Value)) of
        true -> entry(decoded, Header);
        false -> Header
    end.

-spec insert(decoded | encoded, header(), context()) -> context().
insert(From, {Name, Value} = Header, #hpack_ctx{max_size = Max} = Ctx) ->
    EntrySize = byte_size(Name) + byte_size(Value) + 32,
    case EntrySize > Max of
        true ->
            %% RFC 7541 §4.4: an entry larger than the table is
            %% silently dropped, evicting the entire current table
            %% in the process.
            Ctx#hpack_ctx{
                table = {}, size = 0, count = 0, index = empty_index(Ctx#hpack_ctx.index)
            };
        false ->
            Evicted = evict_to(Max - EntrySize, Ctx),
            Entry = entry(From, Header),
            Seq = Evicted#hpack_ctx.inserted + 1,
            Added = Evicted#hpack_ctx{
                table = erlang:insert_element(1, Evicted#hpack_ctx.table, Entry),
                size = Evicted#hpack_ctx.size + EntrySize,
                count = Evicted#hpack_ctx.count + 1,
                inserted = Seq
            },
            case Added of
                #hpack_ctx{index = none} -> Added;
                #hpack_ctx{index = Index} -> Added#hpack_ctx{index = index_put(Entry, Seq, Index)}
            end
    end.

-spec empty_index(none | {map(), map()}) -> none | {map(), map()}.
empty_index(none) -> none;
empty_index(_Index) -> {#{}, #{}}.

-spec evict_to(non_neg_integer(), context()) -> context().
evict_to(Target, #hpack_ctx{size = Size} = Ctx) when Size =< Target ->
    Ctx;
evict_to(
    Target,
    #hpack_ctx{table = Table, count = Count, size = Size, inserted = Inserted, index = Index} = Ctx
) ->
    {KeptTable, NewSize, NewIndex} = evict_eldest(Target, Table, Count, Size, Inserted, Index, 8),
    Ctx#hpack_ctx{
        table = KeptTable, size = NewSize, count = tuple_size(KeptTable), index = NewIndex
    }.

%% Eldest is at the END. An insert into a full table usually evicts one
%% or two entries, so drop them one at a time with `delete_element/2`
%% (one tuple copy each, 600 ns -> 40 ns for a single eviction on a
%% full 4 KB table). Past `Left` drops, a rebuild that walks only the
%% kept entries is cheaper, so hand the rest to `keep_within/2`, which
%% walks from the newest end with the remaining budget, and rebuild an
%% encoder's index from what is kept.
-spec evict_eldest(
    non_neg_integer(),
    tuple(),
    non_neg_integer(),
    non_neg_integer(),
    non_neg_integer(),
    none | {map(), map()},
    non_neg_integer()
) ->
    {tuple(), non_neg_integer(), none | {map(), map()}}.
evict_eldest(Target, Table, _Count, Size, _Inserted, Index, _Left) when Size =< Target ->
    {Table, Size, Index};
evict_eldest(Target, Table, _Count, _Size, Inserted, Index, 0) ->
    {Kept, NewSize} = keep_within(tuple_to_list(Table), Target),
    KeptTable = list_to_tuple(Kept),
    NewIndex =
        case Index of
            none -> none;
            _ -> build_index(KeptTable, tuple_size(KeptTable), Inserted)
        end,
    {KeptTable, NewSize, NewIndex};
evict_eldest(Target, Table, Count, Size, Inserted, Index, Left) ->
    Eldest = element(Count, Table),
    evict_eldest(
        Target,
        erlang:delete_element(Count, Table),
        Count - 1,
        Size - entry_size(Eldest),
        Inserted,
        index_drop(Eldest, Inserted - Count + 1, Index),
        Left - 1
    ).

%% `evict_eldest/7` only calls this while the current size exceeds the
%% target, so this never sees an empty table — the trim point is
%% always reached strictly before the list runs out. A bare
%% function-clause crash on `[]` is the desired "trust the invariant"
%% failure mode.
-spec keep_within([header()], non_neg_integer()) ->
    {[header()], non_neg_integer()}.
keep_within(Headers, Budget) ->
    keep_within(Headers, Budget, [], 0).

%% Tail-recursive: the kept entries and their running size thread forward
%% as arguments (entries flipped once when an entry first fails to fit),
%% rather than rebuilding the `{[header()], size}` tuple on every frame.
%% The first entry that doesn't fit drops H and every older entry.
-spec keep_within([header()], non_neg_integer(), [header()], non_neg_integer()) ->
    {[header()], non_neg_integer()}.
keep_within([H | T], Budget, Kept, Size) ->
    HSize = entry_size(H),
    case HSize =< Budget of
        true -> keep_within(T, Budget - HSize, [H | Kept], Size + HSize);
        false -> {lists:reverse(Kept), Size}
    end.

-spec entry_size(header()) -> non_neg_integer().
entry_size({Name, Value}) ->
    byte_size(Name) + byte_size(Value) + 32.

%% =============================================================================
%% Lookup helpers — name + name+value match against static then dynamic table
%% =============================================================================

-spec full_match(binary(), binary(), context()) -> pos_integer() | none.
full_match(Name, Value, Ctx) ->
    %% Static lookup is a function-clause dispatch (BEAM JIT turns
    %% the 60-clause `static_full_match/2` into a hash/select jump
    %% table); we still indirect through the wrapper so a hit
    %% returns directly without scanning the dynamic table.
    case static_full_match(Name, Value) of
        none -> dyn_full_match(Name, Value, Ctx);
        Idx -> Idx
    end.

-spec name_match(binary(), context()) -> pos_integer() | none.
name_match(Name, Ctx) ->
    case static_name_match(Name) of
        none -> dyn_name_match(Name, Ctx);
        Idx -> Idx
    end.

%% The newest dynamic entry matching, through the index when the
%% encoder has built one, else by scanning.
-spec dyn_full_match(binary(), binary(), context()) -> pos_integer() | none.
dyn_full_match(Name, Value, #hpack_ctx{index = none, table = Dyn, count = Count}) ->
    dyn_full_match(Name, Value, Dyn, 1, Count);
dyn_full_match(Name, Value, #hpack_ctx{index = {Full, _}, inserted = Inserted}) ->
    case Full of
        #{{Name, Value} := Seq} -> ?STATIC_TABLE_LEN + Inserted - Seq + 1;
        #{} -> none
    end.

-spec dyn_name_match(binary(), context()) -> pos_integer() | none.
dyn_name_match(Name, #hpack_ctx{index = none, table = Dyn, count = Count}) ->
    dyn_name_match(Name, Dyn, 1, Count);
dyn_name_match(Name, #hpack_ctx{index = {_, Names}, inserted = Inserted}) ->
    case Names of
        #{Name := Seq} -> ?STATIC_TABLE_LEN + Inserted - Seq + 1;
        #{} -> none
    end.

%% Scan the dynamic-table tuple (newest at index 1) with `element/2`
%% instead of `tuple_to_list/1` + list scan — same O(n) walk, no
%% per-lookup list allocation.
dyn_full_match(_Name, _Value, _Dyn, I, Count) when I > Count -> none;
dyn_full_match(Name, Value, Dyn, I, Count) ->
    case element(I, Dyn) of
        {Name, Value} -> ?STATIC_TABLE_LEN + I;
        _ -> dyn_full_match(Name, Value, Dyn, I + 1, Count)
    end.

dyn_name_match(_Name, _Dyn, I, Count) when I > Count -> none;
dyn_name_match(Name, Dyn, I, Count) ->
    case element(I, Dyn) of
        {Name, _} -> ?STATIC_TABLE_LEN + I;
        _ -> dyn_name_match(Name, Dyn, I + 1, Count)
    end.

%% =============================================================================
%% RFC 7541 Appendix A — static table (61 entries)
%% =============================================================================

%% =============================================================================
%% RFC 7541 Appendix A — static table as function-clause dispatch
%% =============================================================================
%%
%% These three functions encode the 61-entry static table directly
%% as Erlang clauses. The BEAM's pattern compiler turns each into a
%% jump/select tree that lookups complete in a few instructions —
%% no persistent_term, no map hash, no tuple element. Cowboy's
%% `cow_hpack:table_find_field/_name` uses the same trick; the
%% earlier persistent_term-backed maps measured at ~3 % of profile
%% on the h2 hello bench, all of which goes away here.
%%
%% Match priority follows RFC 7541 Appendix A: when the same name
%% appears with multiple values (`:method GET` / `:method POST`,
%% `:path /` / `:path /index.html`, all eight `:status N` rows),
%% earlier indices win for indexed-name lookups via
%% `static_name_match/1`.

-spec static_full_match(binary(), binary()) -> pos_integer() | none.
static_full_match(~":authority", ~"") -> 1;
static_full_match(~":method", ~"GET") -> 2;
static_full_match(~":method", ~"POST") -> 3;
static_full_match(~":path", ~"/") -> 4;
static_full_match(~":path", ~"/index.html") -> 5;
static_full_match(~":scheme", ~"http") -> 6;
static_full_match(~":scheme", ~"https") -> 7;
static_full_match(~":status", ~"200") -> 8;
static_full_match(~":status", ~"204") -> 9;
static_full_match(~":status", ~"206") -> 10;
static_full_match(~":status", ~"304") -> 11;
static_full_match(~":status", ~"400") -> 12;
static_full_match(~":status", ~"404") -> 13;
static_full_match(~":status", ~"500") -> 14;
static_full_match(~"accept-charset", ~"") -> 15;
static_full_match(~"accept-encoding", ~"gzip, deflate") -> 16;
static_full_match(~"accept-language", ~"") -> 17;
static_full_match(~"accept-ranges", ~"") -> 18;
static_full_match(~"accept", ~"") -> 19;
static_full_match(~"access-control-allow-origin", ~"") -> 20;
static_full_match(~"age", ~"") -> 21;
static_full_match(~"allow", ~"") -> 22;
static_full_match(~"authorization", ~"") -> 23;
static_full_match(~"cache-control", ~"") -> 24;
static_full_match(~"content-disposition", ~"") -> 25;
static_full_match(~"content-encoding", ~"") -> 26;
static_full_match(~"content-language", ~"") -> 27;
static_full_match(~"content-length", ~"") -> 28;
static_full_match(~"content-location", ~"") -> 29;
static_full_match(~"content-range", ~"") -> 30;
static_full_match(~"content-type", ~"") -> 31;
static_full_match(~"cookie", ~"") -> 32;
static_full_match(~"date", ~"") -> 33;
static_full_match(~"etag", ~"") -> 34;
static_full_match(~"expect", ~"") -> 35;
static_full_match(~"expires", ~"") -> 36;
static_full_match(~"from", ~"") -> 37;
static_full_match(~"host", ~"") -> 38;
static_full_match(~"if-match", ~"") -> 39;
static_full_match(~"if-modified-since", ~"") -> 40;
static_full_match(~"if-none-match", ~"") -> 41;
static_full_match(~"if-range", ~"") -> 42;
static_full_match(~"if-unmodified-since", ~"") -> 43;
static_full_match(~"last-modified", ~"") -> 44;
static_full_match(~"link", ~"") -> 45;
static_full_match(~"location", ~"") -> 46;
static_full_match(~"max-forwards", ~"") -> 47;
static_full_match(~"proxy-authenticate", ~"") -> 48;
static_full_match(~"proxy-authorization", ~"") -> 49;
static_full_match(~"range", ~"") -> 50;
static_full_match(~"referer", ~"") -> 51;
static_full_match(~"refresh", ~"") -> 52;
static_full_match(~"retry-after", ~"") -> 53;
static_full_match(~"server", ~"") -> 54;
static_full_match(~"set-cookie", ~"") -> 55;
static_full_match(~"strict-transport-security", ~"") -> 56;
static_full_match(~"transfer-encoding", ~"") -> 57;
static_full_match(~"user-agent", ~"") -> 58;
static_full_match(~"vary", ~"") -> 59;
static_full_match(~"via", ~"") -> 60;
static_full_match(~"www-authenticate", ~"") -> 61;
static_full_match(_, _) -> none.

-spec static_name_match(binary()) -> pos_integer() | none.
static_name_match(~":authority") -> 1;
static_name_match(~":method") -> 2;
static_name_match(~":path") -> 4;
static_name_match(~":scheme") -> 6;
static_name_match(~":status") -> 8;
static_name_match(~"accept-charset") -> 15;
static_name_match(~"accept-encoding") -> 16;
static_name_match(~"accept-language") -> 17;
static_name_match(~"accept-ranges") -> 18;
static_name_match(~"accept") -> 19;
static_name_match(~"access-control-allow-origin") -> 20;
static_name_match(~"age") -> 21;
static_name_match(~"allow") -> 22;
static_name_match(~"authorization") -> 23;
static_name_match(~"cache-control") -> 24;
static_name_match(~"content-disposition") -> 25;
static_name_match(~"content-encoding") -> 26;
static_name_match(~"content-language") -> 27;
static_name_match(~"content-length") -> 28;
static_name_match(~"content-location") -> 29;
static_name_match(~"content-range") -> 30;
static_name_match(~"content-type") -> 31;
static_name_match(~"cookie") -> 32;
static_name_match(~"date") -> 33;
static_name_match(~"etag") -> 34;
static_name_match(~"expect") -> 35;
static_name_match(~"expires") -> 36;
static_name_match(~"from") -> 37;
static_name_match(~"host") -> 38;
static_name_match(~"if-match") -> 39;
static_name_match(~"if-modified-since") -> 40;
static_name_match(~"if-none-match") -> 41;
static_name_match(~"if-range") -> 42;
static_name_match(~"if-unmodified-since") -> 43;
static_name_match(~"last-modified") -> 44;
static_name_match(~"link") -> 45;
static_name_match(~"location") -> 46;
static_name_match(~"max-forwards") -> 47;
static_name_match(~"proxy-authenticate") -> 48;
static_name_match(~"proxy-authorization") -> 49;
static_name_match(~"range") -> 50;
static_name_match(~"referer") -> 51;
static_name_match(~"refresh") -> 52;
static_name_match(~"retry-after") -> 53;
static_name_match(~"server") -> 54;
static_name_match(~"set-cookie") -> 55;
static_name_match(~"strict-transport-security") -> 56;
static_name_match(~"transfer-encoding") -> 57;
static_name_match(~"user-agent") -> 58;
static_name_match(~"vary") -> 59;
static_name_match(~"via") -> 60;
static_name_match(~"www-authenticate") -> 61;
static_name_match(_) -> none.

-spec lookup_static(pos_integer()) -> header().
lookup_static(1) -> {~":authority", ~""};
lookup_static(2) -> {~":method", ~"GET"};
lookup_static(3) -> {~":method", ~"POST"};
lookup_static(4) -> {~":path", ~"/"};
lookup_static(5) -> {~":path", ~"/index.html"};
lookup_static(6) -> {~":scheme", ~"http"};
lookup_static(7) -> {~":scheme", ~"https"};
lookup_static(8) -> {~":status", ~"200"};
lookup_static(9) -> {~":status", ~"204"};
lookup_static(10) -> {~":status", ~"206"};
lookup_static(11) -> {~":status", ~"304"};
lookup_static(12) -> {~":status", ~"400"};
lookup_static(13) -> {~":status", ~"404"};
lookup_static(14) -> {~":status", ~"500"};
lookup_static(15) -> {~"accept-charset", ~""};
lookup_static(16) -> {~"accept-encoding", ~"gzip, deflate"};
lookup_static(17) -> {~"accept-language", ~""};
lookup_static(18) -> {~"accept-ranges", ~""};
lookup_static(19) -> {~"accept", ~""};
lookup_static(20) -> {~"access-control-allow-origin", ~""};
lookup_static(21) -> {~"age", ~""};
lookup_static(22) -> {~"allow", ~""};
lookup_static(23) -> {~"authorization", ~""};
lookup_static(24) -> {~"cache-control", ~""};
lookup_static(25) -> {~"content-disposition", ~""};
lookup_static(26) -> {~"content-encoding", ~""};
lookup_static(27) -> {~"content-language", ~""};
lookup_static(28) -> {~"content-length", ~""};
lookup_static(29) -> {~"content-location", ~""};
lookup_static(30) -> {~"content-range", ~""};
lookup_static(31) -> {~"content-type", ~""};
lookup_static(32) -> {~"cookie", ~""};
lookup_static(33) -> {~"date", ~""};
lookup_static(34) -> {~"etag", ~""};
lookup_static(35) -> {~"expect", ~""};
lookup_static(36) -> {~"expires", ~""};
lookup_static(37) -> {~"from", ~""};
lookup_static(38) -> {~"host", ~""};
lookup_static(39) -> {~"if-match", ~""};
lookup_static(40) -> {~"if-modified-since", ~""};
lookup_static(41) -> {~"if-none-match", ~""};
lookup_static(42) -> {~"if-range", ~""};
lookup_static(43) -> {~"if-unmodified-since", ~""};
lookup_static(44) -> {~"last-modified", ~""};
lookup_static(45) -> {~"link", ~""};
lookup_static(46) -> {~"location", ~""};
lookup_static(47) -> {~"max-forwards", ~""};
lookup_static(48) -> {~"proxy-authenticate", ~""};
lookup_static(49) -> {~"proxy-authorization", ~""};
lookup_static(50) -> {~"range", ~""};
lookup_static(51) -> {~"referer", ~""};
lookup_static(52) -> {~"refresh", ~""};
lookup_static(53) -> {~"retry-after", ~""};
lookup_static(54) -> {~"server", ~""};
lookup_static(55) -> {~"set-cookie", ~""};
lookup_static(56) -> {~"strict-transport-security", ~""};
lookup_static(57) -> {~"transfer-encoding", ~""};
lookup_static(58) -> {~"user-agent", ~""};
lookup_static(59) -> {~"vary", ~""};
lookup_static(60) -> {~"via", ~""};
lookup_static(61) -> {~"www-authenticate", ~""}.
