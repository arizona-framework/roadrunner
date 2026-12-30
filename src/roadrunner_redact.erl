-module(roadrunner_redact).
-moduledoc false.

%% Errors and crashes from places where secrets are near. They end in logs, in
%% the user's event handler and in what a failed start returns, so they say
%% what went wrong and where, and show nothing of what was held there: a term
%% keeps its shape, its atoms and small numbers, and `redacted` stands for the
%% rest.
%%
%% It goes by the shape and by the names of options, and never looks for what
%% could be a secret: what is new or unexpected is left out too.

-export([term/1, data/1, path/1, reason/1, handler_reason/1, raise/3, crash/3, with_secret/2]).

%% What stands for all that is left out.
-define(HIDDEN, redacted).
%% The options that name a file, the socket of `ip => {local, Path}`, and `cert`,
%% where a path is a common mistake.
-define(IS_FILE_OPT(Name),
    (Name =:= certfile orelse Name =:= keyfile orelse Name =:= cacertfile orelse
        Name =:= dhfile orelse Name =:= local orelse Name =:= cert)
).
%% Those whose value is not shown whatever it is, an atom too.
-define(IS_SECRET_OPT(Name),
    (Name =:= password orelse Name =:= passphrase orelse Name =:= secret)
).
%% What stands where nothing was set, as from a variable that is missing.
-define(IS_UNSET(Value),
    (Value =:= undefined orelse Value =:= false orelse Value =:= nil orelse Value =:= <<>> orelse
        Value =:= [])
).
%% The longest path that Linux takes.
-define(MAX_PATH, 4096).
%% A number up to here is a limit, a size, a time or a line. A key has many more
%% digits.
-define(MAX_NUMBER, 16#1FFFFFFFFFFFFF).
%% The same for what the user's code had at hand: the number of a card or a phone
%% has more digits.
-define(MAX_DATA_NUMBER, 999_999_999).
%% The longest name that PostgreSQL has for a constraint or a table.
-define(MAX_DB_NAME, 63).
%% The longest key of a map that a crash shows, in bytes. A token of 128 random
%% bits, as a map of sessions may have for its keys, takes at least 22.
-define(MAX_KEY, 20).
%% How many elements of lists, tuples and maps are looked at, in one term.
-define(MAX_ELEMENTS, 1000).
%% How deep a term is shown. An error of `ssl` has its options ten levels deep.
-define(MAX_DEPTH, 20).
%% The largest map that is shown with its names.
-define(MAX_NAMES, 32).
%% The longest message of an exception, in bytes.
-define(MAX_WORDS, 500).
%% The longest text that a wrong option shows, in characters. The shortest key
%% has 64 of them in base64.
-define(MAX_TEXT, 63).

-define(IS_SMALL(Char), (Char >= $a andalso Char =< $z)).
-define(IS_CAPITAL(Char), (Char >= $A andalso Char =< $Z)).
%% What a callback of `gen_statem` returned, in the reason that its caller gets.
-define(IS_STATEM_KIND(Kind),
    (Kind =:= bad_return_from_state_function orelse Kind =:= bad_action_from_state_function orelse
        Kind =:= bad_reply_action_from_state_function orelse
        Kind =:= bad_state_enter_return_from_state_function orelse
        Kind =:= bad_state_enter_action_from_state_function orelse
        Kind =:= bad_return_from_callback_mode orelse Kind =:= bad_return_from_init)
).
%% The errors in which the runtime puts a value, and those of our own that hold
%% what a handler returned or gave a cookie.
-define(IS_VALUE_KIND(Kind),
    (Kind =:= badmatch orelse Kind =:= case_clause orelse Kind =:= try_clause orelse
        Kind =:= else_clause orelse Kind =:= badarg orelse Kind =:= badrecord orelse
        Kind =:= badmap orelse Kind =:= badkey orelse Kind =:= badfun orelse
        Kind =:= badarity orelse Kind =:= bad_generator orelse Kind =:= bad_generators orelse
        Kind =:= bad_filter orelse Kind =:= nocatch orelse Kind =:= bad_return orelse
        Kind =:= bad_return_value orelse Kind =:= unsupported_type orelse
        Kind =:= unexpected_sequence orelse Kind =:= duplicate_key orelse
        Kind =:= key_exists orelse ?IS_STATEM_KIND(Kind) orelse
        Kind =:= invalid_cookie_name orelse Kind =:= invalid_cookie_value)
).
%% Those of our own that name what is wrong and show what it was given, which
%% often is a part of the request.
-define(IS_RESPONSE_KIND(Kind),
    (Kind =:= header_injection orelse Kind =:= invalid_cookie_attr orelse
        Kind =:= invalid_close_payload orelse Kind =:= sse_line_break)
).

%% `Term` without its content.
%%
%% All is done in one walk that stops after `?MAX_ELEMENTS` elements: `Left` is
%% how many it may still look at, and what comes later is hidden. So is what is
%% deeper than `?MAX_DEPTH`, as each level is printed with more space in front.
%%
%% `From` is `options` for what a start or a call of our own was given, where the
%% name of an option says what its value is, and `data` for what the user's code
%% had at hand, where the same name can stand for anything.
-spec term(term()) -> term().
term(Term) ->
    {Shown, _Left} = term(options, Term, ?MAX_DEPTH, ?MAX_ELEMENTS),
    Shown.

-type source() :: options | data.

-spec term(source(), term(), non_neg_integer(), non_neg_integer()) -> {term(), non_neg_integer()}.
term(_From, Empty, _Depth, Left) when Empty =:= []; Empty =:= <<>> ->
    {Empty, Left};
term(From, [_ | _] = List, Depth, Left) ->
    {Shown, _IsText, Left1} = list(From, List, Depth, Left),
    {Shown, Left1};
term(_From, Term, Depth, Left) when
    is_tuple(Term) orelse is_map(Term), Depth =:= 0 orelse Left =:= 0
->
    {?HIDDEN, Left};
term(From, Tuple, Depth, Left) when tuple_size(Tuple) >= 2 ->
    {Name, Left1} = term(From, element(1, Tuple), Depth - 1, Left - 1),
    {Value, Left2} = value(From, element(1, Tuple), element(2, Tuple), Depth - 1, Left1),
    {Rest, Left3} = rest(From, 3, Tuple, Depth - 1, Left2),
    {list_to_tuple([Name, Value | Rest]), Left3};
term(From, {Element}, Depth, Left) ->
    {Shown, Left1} = term(From, Element, Depth - 1, Left - 1),
    {{Shown}, Left1};
term(_From, Map, _Depth, Left) when map_size(Map) > ?MAX_NAMES ->
    %% So many names are data, such as those of all users.
    {#{?HIDDEN => ?HIDDEN}, Left - 1};
term(From, Map, Depth, Left) when is_map(Map) ->
    {Pairs, Left1} = lists:mapfoldl(
        fun(Pair, LeftNow) -> pair(From, Pair, Depth - 1, LeftNow) end, Left - 1, maps:to_list(Map)
    ),
    {maps:from_list(Pairs), Left1};
term(options, Number, _Depth, Left) when is_number(Number), abs(Number) =< ?MAX_NUMBER ->
    {Number, Left};
term(data, Number, _Depth, Left) when is_number(Number), abs(Number) =< ?MAX_DATA_NUMBER ->
    {Number, Left};
term(_From, Term, _Depth, Left) when is_number(Term); is_bitstring(Term) ->
    {?HIDDEN, Left};
term(_From, Term, _Depth, Left) ->
    %% An atom, or what prints without its content: a fun, a pid, a port, a
    %% reference.
    {Term, Left}.

-spec pair(source(), {term(), term()}, non_neg_integer(), non_neg_integer()) ->
    {{term(), term()}, non_neg_integer()}.
pair(_From, _Pair, _Depth, 0) ->
    {{?HIDDEN, ?HIDDEN}, 0};
pair(From, {Name, Value}, Depth, Left) ->
    {Name1, Left1} = term(From, Name, Depth, Left - 1),
    {Value1, Left2} = value(From, Name, Value, Depth, Left1),
    {{Name1, Value1}, Left2}.

%% The elements of a tuple from the third on. A last `redacted` stands for all
%% that there was no room for.
-spec rest(source(), pos_integer(), tuple(), non_neg_integer(), non_neg_integer()) ->
    {[term()], non_neg_integer()}.
rest(_From, Nth, Tuple, _Depth, Left) when Nth > tuple_size(Tuple) ->
    {[], Left};
rest(_From, _Nth, _Tuple, _Depth, 0) ->
    {[?HIDDEN], 0};
rest(From, Nth, Tuple, Depth, Left) ->
    {Element, Left1} = term(From, element(Nth, Tuple), Depth, Left - 1),
    {Rest, Left2} = rest(From, Nth + 1, Tuple, Depth, Left1),
    {[Element | Rest], Left2}.

%% A list, and whether all that was looked at of it is text or bytes, in pieces
%% too: then nothing of it is shown, or its numbers would stay one by one.
-spec list(source(), nonempty_maybe_improper_list(), non_neg_integer(), non_neg_integer()) ->
    {term(), boolean(), non_neg_integer()}.
list(_From, _List, 0, Left) ->
    {?HIDDEN, true, Left};
list(From, [Head | _] = List, Depth, Left) ->
    case elements(From, List, Depth - 1, Left) of
        {_Shown, true, Left1} -> {?HIDDEN, true, Left1};
        {_Shown, false, Left1} when is_integer(Head) -> {?HIDDEN, false, Left1};
        Mixed -> Mixed
    end.

%% From two numbers in a row on it can be text.
-spec elements(source(), term(), non_neg_integer(), non_neg_integer()) ->
    {term(), boolean(), non_neg_integer()}.
elements(_From, [_ | _], _Depth, 0) ->
    {?HIDDEN, true, 0};
elements(From, [Head | Tail], Depth, Left) ->
    {Head1, HeadIsText, Left1} = element_of(From, Head, Depth, Left - 1),
    {Tail1, TailIsText, Left2} = elements(From, Tail, Depth, Left1),
    Shown =
        case Tail of
            [Next | _] when is_integer(Head), is_integer(Next) -> ?HIDDEN;
            _ -> [Head1 | Tail1]
        end,
    {Shown, HeadIsText andalso TailIsText, Left2};
elements(From, End, Depth, Left) ->
    {End1, Left1} = term(From, End, Depth, Left),
    {End1, End =:= [] orelse is_binary(End), Left1}.

-spec element_of(source(), term(), non_neg_integer(), non_neg_integer()) ->
    {term(), boolean(), non_neg_integer()}.
element_of(From, [_ | _] = List, Depth, Left) ->
    list(From, List, Depth, Left);
element_of(From, Element, Depth, Left) ->
    {Shown, Left1} = term(From, Element, Depth, Left),
    {Shown, is_piece(Element), Left1}.

-spec is_piece(term()) -> boolean().
is_piece(Byte) when is_integer(Byte) -> Byte >= 0 andalso Byte =< 255;
is_piece(Element) -> Element =:= [] orelse is_binary(Element).

%% What an option is set to. `ssl` puts what is wrong with a file beside its
%% path or behind it. A name that is text is none that we know, and can stand for
%% any of them.
-spec value(term(), term()) -> term().
value(Name, Value) ->
    {Shown, _Left} = value(options, Name, Value, ?MAX_DEPTH, ?MAX_ELEMENTS),
    Shown.

-spec value(source(), term(), term(), non_neg_integer(), non_neg_integer()) ->
    {term(), non_neg_integer()}.
value(_From, _Name, Value, _Depth, Left) when ?IS_UNSET(Value) ->
    {Value, Left};
value(_From, Name, _Value, _Depth, Left) when ?IS_SECRET_OPT(Name) ->
    {?HIDDEN, Left};
value(_From, Name, Value, _Depth, Left) when
    is_binary(Name) orelse is_list(Name), is_atom(Value) orelse is_number(Value)
->
    {?HIDDEN, Left};
value(options, Name, {File, Fault}, Depth, Left) when ?IS_FILE_OPT(Name) ->
    {File1, Left1} = path(File, Depth, Left),
    {Fault1, Left2} = term(options, Fault, Depth, Left1),
    {{File1, Fault1}, Left2};
value(options, Name, File, Depth, Left) when ?IS_FILE_OPT(Name) ->
    path(File, Depth, Left);
value(options, trusted_proxies, Networks, Depth, Left) when length(Networks) > 0 ->
    %% One of them is wrong, and a network is no secret.
    case lists:all(fun is_short_text/1, Networks) of
        true -> {Networks, Left};
        false -> term(options, Networks, Depth, Left)
    end;
value(data, Name, Text, _Depth, Left) when
    Name =:= constraint orelse Name =:= table orelse Name =:= column,
    is_binary(Text),
    byte_size(Text) =< ?MAX_DB_NAME
->
    %% Of an error of a database.
    case is_name(Text) of
        true -> {Text, Left};
        false -> {?HIDDEN, Left}
    end;
value(From, _Name, Value, Depth, Left) ->
    term(From, Value, Depth, Left).

%% The path of a file, as it was given. What belongs into the file is a common
%% mistake there, and is not shown: PEM has line breaks, or at least the dashes
%% of its first line, DER has control characters, and DER in base64 has no dot
%% and does not begin with a slash.
-spec path(term()) -> term().
path(File) ->
    {Shown, _Left} = path(File, ?MAX_DEPTH, ?MAX_ELEMENTS),
    Shown.

-spec path(term(), non_neg_integer(), non_neg_integer()) -> {term(), non_neg_integer()}.
path(File, Depth, Left) ->
    case is_path(File) of
        true -> {File, Left};
        false -> term(options, File, Depth, Left)
    end.

%% A character has up to four bytes in UTF-8.
-spec is_path(term()) -> boolean().
is_path(File) when is_binary(File), byte_size(File) =< 4 * ?MAX_PATH ->
    is_path(unicode:characters_to_list(File));
is_path([First | _] = File) when length(File) =< ?MAX_PATH ->
    lists:all(fun is_path_char/1, without_line_end(File)) andalso
        (First =:= $/ orelse lists:member($., File)) andalso
        string:find(File, "-----") =:= nomatch;
is_path(_) ->
    false.

%% A path from a file or a variable can end with a line break, which is then what
%% is wrong with it.
-spec without_line_end([term()]) -> [term()].
without_line_end(File) ->
    lists:reverse(
        lists:dropwhile(fun(Char) -> Char =:= $\n orelse Char =:= $\r end, lists:reverse(File))
    ).

%% `ssl` gives a path with other than ASCII letters as the bytes of its UTF-8.
-spec is_path_char(term()) -> boolean().
is_path_char(Char) ->
    is_integer(Char) andalso Char >= $\s andalso Char =/= 127.

%% Raise again what a process or a call ended with where secrets are at hand:
%% with the function and the line, and without the arguments of a call that
%% matched no clause and the content of a value that matched nothing.
%%
%% Called from a `catch` of the process itself, so this module is on nobody's
%% stack while all goes well, and can be loaded again at any time.
-spec raise(error | exit | throw, term(), erlang:stacktrace()) -> no_return().
raise(Class, Reason, Stack) ->
    erlang:raise(Class, reason(Reason), roadrunner_event:without_args(Stack)).

%% What `Fun` returns for a secret. If the call that needs the secret fails, it has
%% it among its arguments or in its reason, and the report of the process would
%% show it. So this is where a secret is opened (`roadrunner_secret:reveal/1`).
%% No text of the reason is shown, unlike by `raise/3`: a short one can be the secret.
-spec with_secret(roadrunner_secret:t(Secret), fun((Secret) -> Result)) -> Result.
with_secret(Secret, Fun) ->
    try
        Fun(roadrunner_secret:reveal(Secret))
    catch
        Class:Reason:Stack ->
            erlang:raise(Class, data(Reason), roadrunner_event:without_args(Stack))
    end.

%% The same as the last thing that a process does, for one that serves requests.
%% The report of its end shows its mailbox and its dictionary too, which a
%% sensitive process does not give. `reason/1` shows a short text, as it can be
%% a wrong option. Here it can be a part of a request.
%%
%% Only for a crash: the callers let a normal end pass (`?IS_CRASH`).
-spec crash(error | exit | throw, term(), erlang:stacktrace()) -> no_return().
crash(Class, Reason, Stack) ->
    _ = process_flag(sensitive, true),
    erlang:raise(
        Class,
        roadrunner_shorten:term(data(reason(Reason))),
        roadrunner_shorten:stack(roadrunner_event:without_args(Stack))
    ).

%% What the user's own code met, for the log: without the values that it did not
%% put there itself, as they often are the request. An error of the user's own
%% is logged as it is, or nobody could find what went wrong.
-spec handler_reason(term()) -> term().
handler_reason({badkey, Key}) ->
    {badkey, key(Key)};
handler_reason({badkey, Key, _Map}) ->
    %% `map.key` in Elixir.
    {badkey, key(Key)};
handler_reason({badbool, Operator, Value}) ->
    %% `Value and ...` in Elixir.
    {badbool, Operator, held(Value)};
handler_reason({badstruct, Struct, Value}) ->
    %% `%Struct{Value | ...}` in Elixir before 1.20.
    {badstruct, Struct, held(Value)};
handler_reason({badarg, Met}) ->
    {badarg, beside_badarg(Met, fun held/1)};
handler_reason({Kind, Value}) when ?IS_VALUE_KIND(Kind) ->
    {Kind, held(Value)};
handler_reason({Kind, What, Value}) when ?IS_RESPONSE_KIND(Kind) ->
    {Kind, What, data(Value)};
%% From a function that `erpc` called.
handler_reason({exception, Reason, Stack}) ->
    {Reason1, Stack1} = with_stack(Reason, Stack),
    {exception, Reason1, Stack1};
%% The same when it ended with an exit, or by a signal.
handler_reason({Ended, Reason}) when Ended =:= exception; Ended =:= signal ->
    {Ended, handler_reason(Reason)};
%% From Mnesia: what a call was asked, and what the function of an activity met.
handler_reason({aborted, Asked}) when
    element(1, Asked) =:= no_exists;
    element(1, Asked) =:= bad_type;
    element(1, Asked) =:= badarg
->
    {aborted, data(Asked)};
handler_reason({aborted, Met}) ->
    {aborted, handler_reason(Met)};
%% From a call to a process that is gone, or that died of it.
handler_reason({Reason, {Module, Function, Args}}) when
    is_atom(Module), is_atom(Function), length(Args) >= 0
->
    {handler_reason(Reason), {Module, Function, [data(Arg) || Arg <- Args]}};
handler_reason({Reason, Stack}) when length(Stack) > 0 ->
    with_stack(Reason, Stack);
%% Plug puts the connection around what a route raised.
handler_reason(#{'__struct__' := 'Elixir.Plug.Conn.WrapperError', reason := Reason}) ->
    handler_reason(Reason);
handler_reason(#{'__exception__' := true} = Exception) ->
    maps:map(fun handler_field/2, Exception);
handler_reason(#{gleam_error := _} = Error) ->
    maps:map(fun gleam_field/2, Error);
handler_reason(Reason) ->
    Reason.

%% An error of Gleam shows its message and where it was raised. All else, such
%% as the `value` that did not match or the operands of an `assert`, shows what a
%% value may show.
-spec gleam_field(term(), term()) -> term().
gleam_field(Field, Text) when
    is_binary(Text),
    Field =:= message orelse Field =:= file orelse Field =:= module orelse Field =:= function
->
    Text;
gleam_field(Field, Value) ->
    data(Field, Value).

%% An Elixir exception shows its message, which is the text of who raised it,
%% and of the rest only what a value may show: `KeyError` holds the map, and an
%% error of a JSON library the body.
-spec handler_field(term(), term()) -> term().
handler_field(message, Message) when is_binary(Message) -> Message;
handler_field(key, Key) ->
    key(Key);
handler_field(_Field, #{'__exception__' := true} = Cause) ->
    handler_reason(Cause);
handler_field(Field, Value) when Field =:= path; Field =:= env; Field =:= action ->
    exception_field(Field, Value);
handler_field(Field, Value) ->
    data(Field, Value).

%% `term/1` and `value/2` for what the user's code had at hand.
-spec data(term()) -> term().
data(Term) ->
    {Shown, _Left} = term(data, Term, ?MAX_DEPTH, ?MAX_ELEMENTS),
    Shown.

-spec data(term(), term()) -> term().
data(Name, Value) ->
    {Shown, _Left} = value(data, Name, Value, ?MAX_DEPTH, ?MAX_ELEMENTS),
    Shown.

%% A value that an error holds. Of a small map, such as a decoded body that did
%% not match, the names say what is missing in it.
-spec held(term()) -> term().
held({Tag, Value}) when is_atom(Tag), is_map(Value) ->
    {Tag, held(Value)};
held(Map) when is_map(Map), map_size(Map) =< ?MAX_NAMES ->
    #{key(Name) => data(Name, Value) || Name := Value <- Map};
held(Value) ->
    data(Value).

-spec key(term()) -> term().
key(Key) when is_binary(Key), byte_size(Key) =< ?MAX_KEY ->
    case is_name(Key) of
        true -> Key;
        false -> ?HIDDEN
    end;
key(Key) ->
    data(Key).

%% Whether a key reads like a name, as `user_id`, `userId` and `Content-Type`
%% do: words of letters, each with a capital at most at its start, joined by
%% nothing else than that capital or one of `_`, `-` and `.`. Digits are not
%% taken, as short random keys nearly always have some. A short key that is a
%% word, such as the name of a user, does show.
-spec is_name(binary()) -> boolean().
is_name(<<Capital, Small, Rest/binary>>) when ?IS_CAPITAL(Capital), ?IS_SMALL(Small) ->
    is_name_end(Rest);
is_name(<<Small, Rest/binary>>) when ?IS_SMALL(Small) ->
    is_name_end(Rest);
is_name(_) ->
    false.

-spec is_name_end(binary()) -> boolean().
is_name_end(<<>>) ->
    true;
is_name_end(<<Small, Rest/binary>>) when ?IS_SMALL(Small) ->
    is_name_end(Rest);
is_name_end(<<Join, Rest/binary>>) when Join =:= $_; Join =:= $-; Join =:= $. ->
    is_name(Rest);
is_name_end(<<Capital, _/binary>> = Word) when ?IS_CAPITAL(Capital) ->
    is_name(Word);
is_name_end(_) ->
    false.

-spec with_stack(term(), term()) -> {term(), term()}.
with_stack(Reason, Stack) when length(Stack) >= 0 ->
    case lists:all(fun is_frame/1, Stack) of
        true -> {handler_reason(Reason), without_args(Stack)};
        false -> {Reason, Stack}
    end;
with_stack(Reason, NoStack) ->
    {Reason, NoStack}.

%% A process that ends with `badarg` has its stack there. Otherwise it is a value,
%% as of `Value andalso true`.
-spec beside_badarg(term(), fun((term()) -> term())) -> term().
beside_badarg(Met, Show) when length(Met) > 0 ->
    case lists:all(fun is_frame/1, Met) of
        true -> without_args(Met);
        false -> Show(Met)
    end;
beside_badarg(Value, Show) ->
    Show(Value).

%% `roadrunner_event:without_args/1` takes them from the first call only, the
%% only one that has them in a stack of its own process.
-spec without_args([tuple()]) -> [tuple()].
without_args(Stack) ->
    [hd(roadrunner_event:without_args([Frame])) || Frame <- Stack].

%% The runtime puts a value behind some names. A call to a process that is
%% gone, or that died of it, has what it was asked in its reason, and the stack
%% it ended with. What the user's own `init_route/1` or `init/1` met is shown as
%% it is, and so is the path of a route that is refused for its place in the
%% table or for the path itself. All the rest shows what is wrong, a name, a
%% number or a short text, and nothing of what is inside a value: the options of
%% `ssl` can stand under the name of any other option, in any shape.
-spec reason(term()) -> term().
reason({badarg, Met}) ->
    {badarg, beside_badarg(Met, fun term/1)};
reason({Kind, Value}) when ?IS_VALUE_KIND(Kind) ->
    {Kind, term(Value)};
reason({Kind, What, Value}) when ?IS_RESPONSE_KIND(Kind) ->
    {Kind, What, term(Value)};
%% Of Elixir, as in `handler_reason/1`. A function for the options may well trip over
%% a password: `System.get_env("PASSWORD") and ...`.
reason({badkey, Key, _Map}) ->
    {badkey, term(Key)};
reason({Kind, What, Value}) when Kind =:= badbool; Kind =:= badstruct ->
    {Kind, What, term(Value)};
reason({init_route_failed, _Path, _Handler, _Met} = Reason) ->
    Reason;
reason({init_middleware_failed, _Module, _Met} = Reason) ->
    Reason;
reason({cannot_start_ssl, {App, Met}}) when is_atom(App) ->
    {cannot_start_ssl, {App, start_fault(Met)}};
reason({unreachable_route, _Position, _Path, _ShadowedBy} = Reason) ->
    Reason;
reason({invalid_route_path, _Path, _Fault} = Reason) ->
    Reason;
reason({unknown_listener_opts, _Count, _Unknown} = Reason) ->
    %% Names and our own words, no values.
    Reason;
reason({listener_opts_failed, Met}) ->
    {listener_opts_failed, met(Met)};
reason({invalid_route, Route}) ->
    {invalid_route, route(Route)};
reason({invalid_route_methods, [First | _] = Methods}) when
    not is_integer(First), length(Methods) > 0
->
    %% Each for itself: only they say which route it is.
    {invalid_route_methods, [given(methods, Method) || Method <- Methods]};
reason({Reason, {Module, Function, Args}}) when
    is_atom(Module), not ?IS_SECRET_OPT(Module), is_atom(Function), length(Args) >= 0
->
    {reason(Reason), {Module, Function, asked(Args)}};
reason({Reason, Stack} = Pair) when length(Stack) > 0 ->
    case lists:all(fun is_frame/1, Stack) of
        true -> {reason(Reason), without_args(Stack)};
        false -> parts(Pair)
    end;
reason(Reason) when is_tuple(Reason) ->
    parts(Reason);
reason(Reason) ->
    given(undefined, Reason).

%% What the user's own function for the options met. It reads keys, so one can be
%% in what did not match. The name of what is missing says what is wrong, and an
%% exception of Elixir says it in the words of who raised it.
-spec met(term()) -> term().
met({badkey, Key}) ->
    {badkey, given(badkey, Key)};
met(#{'__exception__' := true} = Exception) ->
    maps:map(fun exception_field/2, Exception);
met(Reason) ->
    reason(Reason).

-spec exception_field(term(), term()) -> term().
exception_field(Name, Text) when Name =:= message; Name =:= env; Name =:= action ->
    words(Text);
exception_field(path, File) ->
    path(File);
exception_field(Name, Value) ->
    value(Name, Value).

-spec words(term()) -> term().
words(Text) when is_binary(Text), byte_size(Text) =< ?MAX_WORDS ->
    case binary:match(Text, ~"-----") of
        nomatch -> Text;
        _ -> ?HIDDEN
    end;
words(Text) ->
    term(Text).

%% Why an application did not start: mostly two texts, that a file is not there and
%% its name. Without them nobody knows what the release lacks.
-spec start_fault(term()) -> term().
start_fault({What, File} = Fault) ->
    case is_short_text(What) andalso is_short_text(File) of
        true -> Fault;
        false -> reason(Fault)
    end;
start_fault(Fault) ->
    reason(Fault).

%% Of what a call was given only the first, which says what process was asked.
-spec asked([term()]) -> [term()].
asked([Process | Rest]) -> [term(Process) | [?HIDDEN || _ <- Rest]];
asked([]) -> [].

%% One call in a stack, with the number of its arguments or with the arguments,
%% and where it stands.
-spec is_frame(term()) -> boolean().
is_frame({Module, Function, Arity, Location}) when
    is_atom(Module),
    is_atom(Function),
    is_integer(Arity) orelse length(Arity) >= 0,
    length(Location) >= 0
->
    lists:all(fun is_place/1, Location);
is_frame(_) ->
    false.

-spec is_place(term()) -> boolean().
is_place({Item, _}) -> lists:member(Item, [file, line, error_info]);
is_place(_) -> false.

%% Each by what stands before it, which names it: `password` in
%% `{invalid_listener_opt, password, Value}`.
-spec parts(tuple()) -> tuple().
parts(Reason) ->
    list_to_tuple(named(undefined, tuple_to_list(Reason))).

-spec named(term(), [term()]) -> [term()].
named(_Name, []) ->
    [];
named(Name, [Value | Rest]) ->
    [given(Name, Value) | named(Value, Rest)].

%% A wrong route shows its path and its handler, by which it can be found.
-spec route(term()) -> term().
route(Route) when is_map(Route) ->
    maps:merge(term(Route), maps:map(fun route_part/2, maps:with([path, handler], Route)));
route(Route) when tuple_size(Route) >= 2, not is_atom(element(1, Route)) ->
    [Path, Handler | Rest] = tuple_to_list(Route),
    list_to_tuple([
        route_part(path, Path),
        route_part(handler, Handler)
        | [term(Part) || Part <- Rest]
    ]);
route({<<"/", _/binary>> = Path}) ->
    %% The handler is missing.
    {route_part(path, Path)};
route({[$/ | _] = Path}) ->
    {route_part(path, Path)};
route(Route) ->
    given(route, Route).

%% A path can be longer than what else is shown.
-spec route_part(path | handler, term()) -> term().
route_part(path, Path) ->
    case is_path(Path) of
        true -> Path;
        false -> given(path, Path)
    end;
route_part(handler, Handler) ->
    given(handler, Handler).

%% An option's value. A number or a short text that stands alone, such as
%% `"80"` for a port, is what is wrong. Under these names it can be a secret:
%% a `password` or a `key` may stand beside `tls` instead of in it. A map as
%% `tls` is wrong as such, whatever is in it.
-spec given(term(), term()) -> term().
given(tls, Map) when is_map(Map) ->
    #{term(Name) => ?HIDDEN || Name := _ <- Map};
given(Name, Value) when
    ?IS_SECRET_OPT(Name); Name =:= key; Name =:= tls; Name =:= protocols
->
    value(Name, Value);
given(_Name, Value) ->
    case is_number(Value) orelse is_short_text(Value) of
        true -> Value;
        false -> term(Value)
    end.

-spec is_short_text(term()) -> boolean().
is_short_text(Text) when is_binary(Text), byte_size(Text) =< 4 * ?MAX_TEXT ->
    is_short_text(unicode:characters_to_list(Text));
is_short_text([_ | _] = Text) when length(Text) =< ?MAX_TEXT ->
    io_lib:printable_unicode_list(Text);
is_short_text(_) ->
    false.
