-module(roadrunner_shorten).
-moduledoc false.

%% What the log of a crash shows of an error, cut to the listener's
%% `max_crash_size`.
%%
%% Each element of an error is counted
%% with the bytes that it takes to print, at most: its indentation, which grows
%% with the level, and the length of a text or a number. When there is no room
%% left, `'...'` stands for the rest, or `...` at the end of a text. An error that
%% fits is logged as it is.

-export([term/1, term/2, stack/1, stack/2]).
-export([default_size/0]).

-export_type([size/0]).

-type size() :: pos_integer() | infinity.

-define(DEFAULT_SIZE, 50_000).

%% What an element takes on its line, before the text or number that it is, and
%% what each level adds to it.
-define(ELEMENT, 14).
-define(INDENTATION, 6).
%% From this level on the indentation leaves less than half of a line of 80.
-define(DEEP, 7).
%% What a character of a text can take, `\\n` say, or a byte that is none, `255,`.
-define(CHAR, 4).
%% A number up to here is within `?ELEMENT`, and as many characters of an atom.
-define(SHORT_NUMBER, 16#FFFFFFFF).
-define(SHORT_NAME, 10).

%% A list of these prints as a text.
-define(IS_CHAR(Char),
    (is_integer(Char) andalso
        ((Char >= $\s andalso Char =< $~) orelse (Char >= 16#A0 andalso Char =< 255) orelse
            Char =:= $\n orelse Char =:= $\r orelse Char =:= $\t))
).

-spec default_size() -> pos_integer().
default_size() ->
    ?DEFAULT_SIZE.

%% `Term` as far as it fits. A tenth of the size is for the stack trace.
-spec term(term()) -> term().
term(Term) ->
    term(Term, ?DEFAULT_SIZE).

-spec term(term(), size()) -> term().
term(Term, infinity) ->
    Term;
term(Term, Size) ->
    {Shown, _Left} = term(Term, 0, Size - Size div 10),
    Shown.

%% A stack trace. Its first call can have its arguments, and beside the line
%% what was wrong with them.
-spec stack(erlang:stacktrace()) -> erlang:stacktrace().
stack(Stack) ->
    stack(Stack, ?DEFAULT_SIZE).

-spec stack(erlang:stacktrace(), size()) -> erlang:stacktrace().
stack([{Module, Function, Args, Location} | Rest], Size) when is_integer(Size) ->
    {Args1, Left} = term(Args, 0, Size div 10),
    {Location1, _Left} = term(Location, 0, Left),
    [{Module, Function, Args1, Location1} | Rest];
stack(Stack, _Size) ->
    Stack.

%% `Level` is how deep `Term` stands, and `Left` how many bytes there is room for.
-spec term(term(), non_neg_integer(), non_neg_integer()) -> {term(), non_neg_integer()}.
term(Bits, Level, Left) when is_bitstring(Bits) ->
    Cost = byte_cost(is_text(Bits, Left div ?CHAR), Level),
    case Left div Cost of
        Room when byte_size(Bits) =< Room ->
            {Bits, Left - byte_size(Bits) * Cost};
        Room ->
            <<Begin:Room/binary, _/bitstring>> = Bits,
            {<<Begin/binary, "...">>, 0}
    end;
term(Number, _Level, Left) when is_integer(Number), abs(Number) > ?SHORT_NUMBER ->
    %% Up to three digits for a byte.
    case 3 * byte_size(binary:encode_unsigned(abs(Number))) of
        Digits when Digits =< Left -> {Number, Left - Digits};
        _ -> {'...', Left}
    end;
term(Empty, _Level, Left) when Empty =:= []; Empty =:= {}; Empty =:= #{} ->
    {Empty, Left};
term(Term, _Level, 0) when is_list(Term); is_tuple(Term); is_map(Term) ->
    {'...', 0};
term([Char | _] = List, Level, Left) when ?IS_CHAR(Char) ->
    Cost = byte_cost(true, Level),
    case chars(List, Left div Cost) of
        {all, Unused} -> {List, Unused * Cost};
        {some, Begin} -> {Begin ++ "...", 0};
        mixed -> list(List, Level + 1, Left)
    end;
term(List, Level, Left) when is_list(List) ->
    list(List, Level + 1, Left);
term(Tuple, Level, Left) when is_tuple(Tuple) ->
    {Elements, Left1} = tuple(1, Tuple, Level + 1, Left),
    {list_to_tuple(Elements), Left1};
term(Map, Level, Left) when is_map(Map) ->
    {Pairs, Left1} = map(maps:next(maps:iterator(Map)), Level + 1, Left),
    {maps:from_list(Pairs), Left1};
term(Number, _Level, Left) when is_integer(Number) ->
    {Number, Left};
term(Term, _Level, Left) ->
    %% An atom, a float, a fun, a process.
    case byte_size(unicode:characters_to_binary(io_lib:write(Term))) - ?SHORT_NAME of
        More when More =< 0 -> {Term, Left};
        More when More =< Left -> {Term, Left - More};
        _ -> {'...', Left}
    end.

%% What is left after one more element, without what is in it.
-spec element_at(non_neg_integer(), non_neg_integer()) -> non_neg_integer().
element_at(Level, Left) ->
    max(0, Left - ?ELEMENT - ?INDENTATION * Level).

%% Deep down the value of a pair stands on a line of its own. Further up most
%% pairs fit on one line, and the few that do not take a little more than counted.
-spec value_line(non_neg_integer()) -> non_neg_integer().
value_line(Level) when Level >= ?DEEP -> ?INDENTATION * Level;
value_line(_Level) -> 0.

%% The room for the lines of `'...'`, kept while an element is cut that has more
%% behind it: once there is none left, each level above says `'...'` as well.
-spec rest_at(boolean(), pos_integer(), non_neg_integer()) -> non_neg_integer().
rest_at(true, Lines, Level) -> Lines * (?ELEMENT + ?INDENTATION * Level);
rest_at(false, _Lines, _Level) -> 0.

-spec unused(non_neg_integer(), non_neg_integer()) -> non_neg_integer().
unused(0, _Rest) -> 0;
unused(Left, Rest) -> Left + Rest.

%% A long text is broken into lines, each with the indentation. Other bytes can
%% stand on a line of their own.
-spec byte_cost(boolean(), non_neg_integer()) -> pos_integer().
byte_cost(true, Level) -> ?CHAR + Level div 4;
byte_cost(false, Level) -> ?CHAR + 1 + ?INDENTATION * (Level + 1).

%% Whether the bytes print as a text, by as many as there can be room for. By
%% default Erlang prints one with other than Latin-1 characters as bytes.
-spec is_text(bitstring(), non_neg_integer()) -> boolean().
is_text(Bits, Room) when is_binary(Bits) ->
    case unicode:characters_to_list(binary:part(Bits, 0, min(byte_size(Bits), Room))) of
        {incomplete, Text, _Cut} -> io_lib:printable_latin1_list(Text);
        {error, _Text, _Rest} -> false;
        Text -> io_lib:printable_latin1_list(Text)
    end;
is_text(_Bits, _Room) ->
    false.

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
list([_ | _], _Level, 0) ->
    {'...', 0};
list([Head | Tail], Level, Left) ->
    Rest = rest_at(Tail =/= [], 1, Level),
    {Head1, Left1} = term(Head, Level, max(0, element_at(Level, Left) - Rest)),
    {Tail1, Left2} = list(Tail, Level, unused(Left1, Rest)),
    {[Head1 | Tail1], Left2};
list(End, Level, Left) ->
    term(End, Level, Left).

-spec tuple(pos_integer(), tuple(), non_neg_integer(), non_neg_integer()) ->
    {[term()], non_neg_integer()}.
tuple(Nth, Tuple, _Level, Left) when Nth > tuple_size(Tuple) ->
    {[], Left};
tuple(_Nth, _Tuple, _Level, 0) ->
    {['...'], 0};
tuple(Nth, Tuple, Level, Left) ->
    Rest = rest_at(Nth < tuple_size(Tuple), 1, Level),
    {Element, Left1} = term(element(Nth, Tuple), Level, max(0, element_at(Level, Left) - Rest)),
    {Elements, Left2} = tuple(Nth + 1, Tuple, Level, unused(Left1, Rest)),
    {[Element | Elements], Left2}.

-spec map(none | {term(), term(), maps:iterator()}, non_neg_integer(), non_neg_integer()) ->
    {[{term(), term()}], non_neg_integer()}.
map(none, _Level, Left) ->
    {[], Left};
map(_Next, _Level, 0) ->
    {[{'...', '...'}], 0};
map({Key, Value, Iterator}, Level, Left) ->
    Next = maps:next(Iterator),
    Rest = rest_at(Next =/= none, 2, Level),
    {Key1, Left1} = term(Key, Level, max(0, element_at(Level, Left) - Rest)),
    {Value1, Left2} = term(Value, Level, max(0, Left1 - value_line(Level))),
    {Pairs, Left3} = map(Next, Level, unused(Left2, Rest)),
    {[{Key1, Value1} | Pairs], Left3}.
