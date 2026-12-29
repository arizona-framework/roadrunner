-module(roadrunner_shorten).
-moduledoc false.

%% What goes into a report of a crash, cut to a size that is good to read.
%%
%% An error can hold any term that the user's code had at hand. A report takes so
%% many levels and elements of it, and so much of a text; `'...'`, or `...` at the
%% end of a text, stands where it is cut. What is within these limits is reported
%% as it is.

-export([term/1, stack/1]).

-define(MAX_DEPTH, 20).
%% Of lists, tuples and maps, all together.
-define(MAX_ELEMENTS, 1000).
%% The longest text or binary. So many bytes of it count as one element.
-define(MAX_BYTES, 4096).
-define(BYTES_OF_ELEMENT, 32).
%% A longer number says nothing to a reader.
-define(MAX_NUMBER, (1 bsl 1024)).

-define(IS_CHAR(Char), (is_integer(Char) andalso Char >= 0 andalso Char =< 16#10FFFF)).

%% `Term` as far as it fits.
-spec term(term()) -> term().
term(Term) ->
    {Shown, _Left} = term(Term, ?MAX_DEPTH, ?MAX_ELEMENTS),
    Shown.

%% A stack trace. Its first call can have its arguments, and beside the line
%% what was wrong with them.
-spec stack(erlang:stacktrace()) -> erlang:stacktrace().
stack([{Module, Function, Args, Location} | Rest]) ->
    [{Module, Function, term(Args), term(Location)} | Rest];
stack(Stack) ->
    Stack.

%% `Depth` is how many levels, and `Left` how many elements, there is room for.
-spec term(term(), non_neg_integer(), non_neg_integer()) -> {term(), non_neg_integer()}.
term(Bits, _Depth, Left) when is_bitstring(Bits) ->
    case room_for_bytes(Left) of
        Room when byte_size(Bits) =< Room ->
            {Bits, Left - byte_size(Bits) div ?BYTES_OF_ELEMENT};
        Room ->
            <<Begin:Room/binary, _/bitstring>> = Bits,
            {<<Begin/binary, "...">>, Left - Room div ?BYTES_OF_ELEMENT}
    end;
term(Number, _Depth, Left) when is_integer(Number), abs(Number) >= ?MAX_NUMBER ->
    {'...', Left};
term(Empty, _Depth, Left) when Empty =:= []; Empty =:= {}; Empty =:= #{} ->
    {Empty, Left};
term(Term, Depth, Left) when
    is_list(Term) orelse is_tuple(Term) orelse is_map(Term), Depth =:= 0 orelse Left =:= 0
->
    {'...', Left};
term([Char | _] = List, Depth, Left) when ?IS_CHAR(Char) ->
    Room = room_for_bytes(Left),
    case chars(List, Room) of
        {all, Unused} -> {List, Left - (Room - Unused) div ?BYTES_OF_ELEMENT};
        {some, Begin} -> {Begin ++ "...", Left - Room div ?BYTES_OF_ELEMENT};
        mixed -> list(List, Depth - 1, Left)
    end;
term(List, Depth, Left) when is_list(List) ->
    list(List, Depth - 1, Left);
term(Tuple, Depth, Left) when is_tuple(Tuple) ->
    {Elements, Left1} = tuple(1, Tuple, Depth - 1, Left),
    {list_to_tuple(Elements), Left1};
term(Map, Depth, Left) when is_map(Map) ->
    {Pairs, Left1} = map(maps:next(maps:iterator(Map)), Depth - 1, Left),
    {maps:from_list(Pairs), Left1};
term(Term, _Depth, Left) ->
    {Term, Left}.

-spec room_for_bytes(non_neg_integer()) -> non_neg_integer().
room_for_bytes(Left) ->
    min(?MAX_BYTES, Left * ?BYTES_OF_ELEMENT).

%% Whether a list is a text: all of it, or its begin when there is no room for
%% the rest.
-spec chars(term(), non_neg_integer()) -> {all, non_neg_integer()} | {some, [char()]} | mixed.
chars([], Room) ->
    {all, Room};
chars([Char | _], 0) when ?IS_CHAR(Char) ->
    {some, []};
chars([Char | Rest], Room) when ?IS_CHAR(Char) ->
    case chars(Rest, Room - 1) of
        {some, Begin} -> {some, [Char | Begin]};
        Other -> Other
    end;
chars(_, _Room) ->
    mixed.

-spec list(term(), non_neg_integer(), non_neg_integer()) -> {term(), non_neg_integer()}.
list([_ | _], _Depth, 0) ->
    {'...', 0};
list([Head | Tail], Depth, Left) ->
    {Head1, Left1} = term(Head, Depth, Left - 1),
    {Tail1, Left2} = list(Tail, Depth, Left1),
    {[Head1 | Tail1], Left2};
list(End, Depth, Left) ->
    term(End, Depth, Left).

-spec tuple(pos_integer(), tuple(), non_neg_integer(), non_neg_integer()) ->
    {[term()], non_neg_integer()}.
tuple(Nth, Tuple, _Depth, Left) when Nth > tuple_size(Tuple) ->
    {[], Left};
tuple(_Nth, _Tuple, _Depth, 0) ->
    {['...'], 0};
tuple(Nth, Tuple, Depth, Left) ->
    {Element, Left1} = term(element(Nth, Tuple), Depth, Left - 1),
    {Rest, Left2} = tuple(Nth + 1, Tuple, Depth, Left1),
    {[Element | Rest], Left2}.

-spec map(none | {term(), term(), maps:iterator()}, non_neg_integer(), non_neg_integer()) ->
    {[{term(), term()}], non_neg_integer()}.
map(none, _Depth, Left) ->
    {[], Left};
map(_Next, _Depth, 0) ->
    {[{'...', '...'}], 0};
map({Key, Value, Iterator}, Depth, Left) ->
    {Key1, Left1} = term(Key, Depth, Left - 1),
    {Value1, Left2} = term(Value, Depth, Left1),
    {Rest, Left3} = map(maps:next(Iterator), Depth, Left2),
    {[{Key1, Value1} | Rest], Left3}.
