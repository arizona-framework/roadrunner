-module(roadrunner_json).
-moduledoc false.

%% `json:encode/1` for responses: the same bytes for every term, and the same errors,
%% in fewer steps. How strings and floats are written stays with `json`.
%%
%% Most of a response is often a list of objects with the same keys, such as the rows
%% of a query. Their keys are made ready once for the list, each as one piece with what
%% stands around it (`,"name":`), and each object with these keys takes the pieces as
%% they are instead of checking and quoting every key again. An object in there that
%% has other keys is encoded by itself.

-export([encode/1]).

%% From how many elements on a list's keys are made ready: with fewer that costs more
%% than it saves.
-define(LIST_LEAST, 4).
%% Up to how many keys an object is compared with the first one, and has its keys and
%% values in one order. A larger map is another kind of term.
-define(KEYS_MOST, 32).

%% The keys of an object in the order the map has them, and the piece of text for each,
%% with the shape of its value if that is an object as well.
-type shape() :: {Keys :: [term()], [{Text :: binary(), shape() | none}]}.

-spec encode(term()) -> iodata().
encode(Value) when is_binary(Value) ->
    json:encode_binary(Value);
encode(Value) when is_integer(Value) ->
    integer_to_binary(Value);
encode(Value) when is_map(Value) ->
    object(Value);
encode([First | Rest] = Values) ->
    case is_shaped(First) andalso has_least(Values, ?LIST_LEAST) andalso shape_of(First) of
        {_Keys, _Texts} = Shape -> [$[, shaped(First, Shape) | objects(Rest, Shape)];
        _None -> [$[, encode(First) | elements(Rest)]
    end;
encode([]) ->
    ~"[]";
encode(true) ->
    ~"true";
encode(false) ->
    ~"false";
encode(null) ->
    ~"null";
encode(Value) when is_atom(Value) ->
    json:encode_binary(atom_to_binary(Value));
encode(Value) when is_float(Value) ->
    json:encode_float(Value);
encode(Value) ->
    error({unsupported_type, Value}).

-spec elements([term()]) -> iodata().
elements([Value | Rest]) -> [$,, encode(Value) | elements(Rest)];
elements([]) -> "]".

%% An object by itself, as `json` has it.
-spec object(map()) -> iodata().
object(Map) ->
    case [[$,, key(Key), $: | encode(Value)] || Key := Value <- Map] of
        [] -> ~"{}";
        [[_Comma | First] | Rest] -> [${, First, Rest, $}]
    end.

%% A key of another type fails as it does in `json`, which has no clause for it either.
-spec key(term()) -> iodata().
key(Key) when is_binary(Key) -> json:encode_binary(Key);
key(Key) when is_atom(Key) -> json:encode_binary(atom_to_binary(Key));
key(Key) when is_integer(Key) -> [$", integer_to_binary(Key), $"];
key(Key) when is_float(Key) -> [$", json:encode_float(Key), $"].

%% =============================================================================
%% Lists of objects with the same keys
%% =============================================================================

%% The objects of a list after the first, which have its shape as a rule.
-spec objects([term()], shape()) -> iodata().
objects([Value | Rest], Shape) when is_map(Value) ->
    [$,, shaped(Value, Shape) | objects(Rest, Shape)];
objects([Value | Rest], Shape) ->
    [$,, encode(Value) | objects(Rest, Shape)];
objects([], _Shape) ->
    "]".

-spec shaped(map(), shape()) -> iodata().
shaped(Map, {Keys, Texts}) ->
    case maps:keys(Map) of
        Keys -> values(maps:values(Map), Texts);
        _Others -> object(Map)
    end.

-spec values([term()], [{binary(), shape() | none}]) -> iodata().
values([Value | Values], [{Text, {_, _} = Shape} | Texts]) when is_map(Value) ->
    [Text, shaped(Value, Shape) | values(Values, Texts)];
values([Value | Values], [{Text, _Shape} | Texts]) ->
    [Text, encode(Value) | values(Values, Texts)];
values([], []) ->
    "}".

%% `none` if a key cannot be written. Then each object is encoded by itself, and what is
%% wrong comes up where `json` finds it, which may be an earlier value.
-spec shape_of(map()) -> shape() | none.
shape_of(Map) ->
    try
        shape(Map)
    catch
        error:_ -> none
    end.

-spec shape(map()) -> shape().
shape(Map) ->
    [First | Rest] = Keys = maps:keys(Map),
    [Value | Values] = maps:values(Map),
    Texts = lists:zipwith(fun(Key, V) -> text($,, Key, V) end, Rest, Values),
    {Keys, [text(${, First, Value) | Texts]}.

-spec text($, | ${, term(), term()) -> {binary(), shape() | none}.
text(Before, Key, Value) ->
    Shape =
        case is_shaped(Value) of
            true -> shape(Value);
            false -> none
        end,
    {iolist_to_binary([Before, key(Key), $:]), Shape}.

-spec is_shaped(term()) -> boolean().
is_shaped(Value) ->
    is_map(Value) andalso map_size(Value) > 0 andalso map_size(Value) =< ?KEYS_MOST.

%% Whether a list has so many elements, however long it is or how it ends.
-spec has_least(term(), non_neg_integer()) -> boolean().
has_least(_List, 0) -> true;
has_least([_ | Rest], N) -> has_least(Rest, N - 1);
has_least(_End, _N) -> false.
