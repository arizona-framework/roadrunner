-module(roadrunner_hpack_props).
-moduledoc """
Property-based tests for the HPACK encoder (`roadrunner_http2_hpack`).

The encoder takes a header's place from an earlier block of the same kind where
that had the same one, and finds others through indexes that it keeps in step with
inserts and evictions. The property holds it against a plain encoder that searches
the whole table each time, as RFC 7541 describes it: the same bytes for any run of
header blocks, of one kind or of several in turn, whatever the size of the table and
however often that changes, and the decoder reads the headers back.
""".

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct_property_test.hrl").

prop_encoder_finds_what_a_full_search_finds() ->
    ?FORALL(
        {MaxSize, First, Steps},
        {oneof([0, 33, 45, 100, 300, 1200, 4096]), head(), list(step())},
        same(
            [{block, First} | Steps],
            {First, []},
            roadrunner_http2_hpack:new_encoder(MaxSize),
            roadrunner_http2_hpack:new_decoder(MaxSize),
            {[], MaxSize, settled}
        )
    ).

%% The next block: as the last one, or as the one before it, or with one header changed,
%% dropped or more, or all of them in another order, a new one, or trailers, which come
%% between two of them. Or the client allows the table another size.
step() ->
    frequency([
        {4, again},
        {4, before},
        {1, turned},
        {4, {change, nat(), header()}},
        {1, {drop, nat()}},
        {1, {add, nat(), header()}},
        {2, {block, head()}},
        {2, {trailers, list(trailer())}},
        {1, {resize, oneof([0, 40, 90, 250, 4096])}}
    ]).

same([], _Last, _Enc, _Dec, _Plain) ->
    true;
same([{resize, Allowed} | Steps], Last, Enc0, Dec, {Entries, Size0, _}) ->
    %% The encoder does not use more than it had before.
    Size = min(Allowed, Size0),
    Enc = roadrunner_http2_hpack:set_max_table_size(Allowed, Enc0),
    same(Steps, Last, Enc, Dec, {evict(Entries, Size), Size, resized});
same([Step | Steps], {Last, Before}, Enc0, Dec0, Plain0) ->
    Block = block(Step, Last, Before),
    {Iodata, Enc} = roadrunner_http2_hpack:encode(Block, Enc0),
    Bytes = iolist_to_binary(Iodata),
    {ok, Read, Dec} = roadrunner_http2_hpack:decode(Bytes, Dec0),
    {Expected, Plain} = plain_encode(Block, Plain0),
    Read =:= Block andalso Bytes =:= iolist_to_binary(Expected) andalso
        same(Steps, next(Step, Block, Last, Before), Enc, Dec, Plain).

block(again, Last, _Before) -> Last;
block(before, _Last, Before) -> Before;
block(turned, [First | Rest], _Before) -> [First | lists:reverse(Rest)];
block(turned, [], _Before) -> [];
block({change, N, Header}, Last, _Before) -> edit(N, Last, fun(_) -> [Header] end);
block({drop, N}, Last, _Before) -> edit(N, Last, fun(_) -> [] end);
block({add, N, Header}, Last, _Before) -> edit(N, Last, fun(Here) -> [Header, Here] end);
block({_New, Headers}, _Last, _Before) -> Headers.

%% The last block and the one before it, so that two can take turns.
next({trailers, _}, _Trailers, Last, Before) -> {Last, Before};
next(_Step, Block, Last, _Before) -> {Block, Last}.

%% With what `Edit` makes of the `N`th header, counted round and round.
edit(_N, [], _Edit) ->
    [];
edit(N, Headers, Edit) ->
    {Before, [Here | After]} = lists:split(N rem length(Headers), Headers),
    Before ++ Edit(Here) ++ After.

%% Mostly with a status first, as a response has it.
head() ->
    frequency([
        {6, ?LET(Headers, list(header()), [{~":status", ~"200"} | Headers])},
        {2, ?LET(Headers, list(header()), [{~":status", ~"404"} | Headers])},
        {1, list(header())}
    ]).

%% Few names, so they come again with other values, and few values, so whole
%% headers come again: in the static table by name (`content-length`, `date`), by
%% name and value (`:status`), or not at all.
header() ->
    oneof([
        {~":status", oneof([~"200", ~"404", ~"201"])},
        {~"date", ?LET(N, choose(1, 60), <<"Mon, 28 Dec 2026 12:00:", (integer_to_binary(N))/binary>>)},
        {~"content-length", ?LET(N, choose(0, 6), integer_to_binary(N * N * N * 100))},
        {~"content-type", oneof([~"text/plain", ~"application/json"])},
        {~"x-one", oneof([~"", ~"a", ~"b"])},
        ?LET(N, choose(1, 50), {<<"x-", (integer_to_binary(N))/binary>>, ~"v"}),
        {~"x-long", ?LET(N, choose(100, 140), binary:copy(~"l", N))}
    ]).

trailer() ->
    oneof([
        {~"grpc-status", oneof([~"0", ~"13"])},
        {~"grpc-message", oneof([~"", ~"too late"])},
        {~"x-one", oneof([~"a", ~"b"])}
    ]).

%% =============================================================================
%% The plain encoder: its entries, newest first, the size they may have, and
%% whether that was changed since the last block, which the next one has to say
%% =============================================================================

plain_encode(Block, {Entries0, Size, State}) ->
    {Fields, {Entries, Size}} = lists:mapfoldl(fun plain_header/2, {Entries0, Size}, Block),
    Update =
        case State of
            resized -> integer(5, 16#20, Size);
            settled -> []
        end,
    {[Update, Fields], {Entries, Size, settled}}.

plain_header({Name, Value} = Header, {Entries, Max} = Plain) ->
    case index(Header, Entries) of
        false ->
            Literal =
                case name_index(Name, Entries) of
                    false -> [16#40, string(Name), string(Value)];
                    NameIndex -> [integer(6, 16#40, NameIndex), string(Value)]
                end,
            {Literal, {evict([Header | Entries], Max), Max}};
        Index ->
            {integer(7, 16#80, Index), Plain}
    end.

index(Header, Entries) ->
    case static(Header) of
        false -> position(Header, Entries);
        Index -> Index
    end.

name_index(Name, Entries) ->
    case static_name(Name) of
        false -> position_of_name(Name, Entries);
        Index -> Index
    end.

static({~":status", ~"200"}) -> 8;
static({~":status", ~"404"}) -> 13;
static(_Header) -> false.

static_name(~":status") -> 8;
static_name(~"content-length") -> 28;
static_name(~"content-type") -> 31;
static_name(~"date") -> 33;
static_name(_Name) -> false.

position(Header, Entries) ->
    first([N || {N, H} <- lists:enumerate(62, Entries), H =:= Header]).

position_of_name(Name, Entries) ->
    first([N || {N, {Other, _}} <- lists:enumerate(62, Entries), Other =:= Name]).

first([]) -> false;
first([N | _]) -> N.

%% The newest entries that fit, 32 bytes more than its strings for each.
evict([{Name, Value} = Header | Older], Left) ->
    case byte_size(Name) + byte_size(Value) + 32 of
        Size when Size =< Left -> [Header | evict(Older, Left - Size)];
        _TooLarge -> []
    end;
evict([], _Left) ->
    [].

string(Bin) ->
    [integer(7, 0, byte_size(Bin)), Bin].

integer(Bits, Marker, N) when N < (1 bsl Bits) - 1 -> [Marker bor N];
integer(Bits, Marker, N) -> [Marker bor ((1 bsl Bits) - 1) | rest(N - (1 bsl Bits) + 1)].

rest(N) when N < 128 -> [N];
rest(N) -> [N rem 128 + 128 | rest(N div 128)].
