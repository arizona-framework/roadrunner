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

-export([term/1, path/1, reason/1, raise/3]).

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

%% `Term` without its content.
%%
%% The term can be a body that a client sent, as large, as wide and as deep as
%% it likes. So all is done in one walk that stops after `?MAX_ELEMENTS` of
%% them: `Left` is how many it may still look at, and what comes later is
%% hidden. So is what is deeper than `?MAX_DEPTH`, as each level is printed with
%% more space in front.
-spec term(term()) -> term().
term(Term) ->
    {Shown, _Left} = term(Term, ?MAX_DEPTH, ?MAX_ELEMENTS),
    Shown.

-spec term(term(), non_neg_integer(), non_neg_integer()) -> {term(), non_neg_integer()}.
term(Empty, _Depth, Left) when Empty =:= []; Empty =:= <<>> ->
    {Empty, Left};
term([_ | _] = List, Depth, Left) ->
    {Shown, _IsText, Left1} = list(List, Depth, Left),
    {Shown, Left1};
term(Term, Depth, Left) when
    is_tuple(Term) orelse is_map(Term), Depth =:= 0 orelse Left =:= 0
->
    {?HIDDEN, Left};
term(Tuple, Depth, Left) when tuple_size(Tuple) >= 2 ->
    {Name, Left1} = term(element(1, Tuple), Depth - 1, Left - 1),
    {Value, Left2} = value(element(1, Tuple), element(2, Tuple), Depth - 1, Left1),
    {Rest, Left3} = rest(3, Tuple, Depth - 1, Left2),
    {list_to_tuple([Name, Value | Rest]), Left3};
term({Element}, Depth, Left) ->
    {Shown, Left1} = term(Element, Depth - 1, Left - 1),
    {{Shown}, Left1};
term(Map, _Depth, Left) when map_size(Map) > ?MAX_NAMES ->
    %% So many names are data, such as those of all users.
    {#{?HIDDEN => ?HIDDEN}, Left - 1};
term(Map, Depth, Left) when is_map(Map) ->
    {Pairs, Left1} = lists:mapfoldl(
        fun(Pair, LeftNow) -> pair(Pair, Depth - 1, LeftNow) end, Left - 1, maps:to_list(Map)
    ),
    {maps:from_list(Pairs), Left1};
term(Number, _Depth, Left) when is_number(Number), abs(Number) =< ?MAX_NUMBER ->
    {Number, Left};
term(Term, _Depth, Left) when is_number(Term); is_bitstring(Term) ->
    {?HIDDEN, Left};
term(Term, _Depth, Left) ->
    %% An atom, or what prints without its content: a fun, a pid, a port, a
    %% reference.
    {Term, Left}.

-spec pair({term(), term()}, non_neg_integer(), non_neg_integer()) ->
    {{term(), term()}, non_neg_integer()}.
pair(_Pair, _Depth, 0) ->
    {{?HIDDEN, ?HIDDEN}, 0};
pair({Name, Value}, Depth, Left) ->
    {Name1, Left1} = term(Name, Depth, Left - 1),
    {Value1, Left2} = value(Name, Value, Depth, Left1),
    {{Name1, Value1}, Left2}.

%% The elements of a tuple from the third on. A last `redacted` stands for all
%% that there was no room for.
-spec rest(pos_integer(), tuple(), non_neg_integer(), non_neg_integer()) ->
    {[term()], non_neg_integer()}.
rest(Nth, Tuple, _Depth, Left) when Nth > tuple_size(Tuple) ->
    {[], Left};
rest(_Nth, _Tuple, _Depth, 0) ->
    {[?HIDDEN], 0};
rest(Nth, Tuple, Depth, Left) ->
    {Element, Left1} = term(element(Nth, Tuple), Depth, Left - 1),
    {Rest, Left2} = rest(Nth + 1, Tuple, Depth, Left1),
    {[Element | Rest], Left2}.

%% A list, and whether all that was looked at of it is text or bytes, in pieces
%% too: then nothing of it is shown, or its numbers would stay one by one.
-spec list(nonempty_maybe_improper_list(), non_neg_integer(), non_neg_integer()) ->
    {term(), boolean(), non_neg_integer()}.
list(_List, 0, Left) ->
    {?HIDDEN, true, Left};
list([Head | _] = List, Depth, Left) ->
    case elements(List, Depth - 1, Left) of
        {_Shown, true, Left1} -> {?HIDDEN, true, Left1};
        {_Shown, false, Left1} when is_integer(Head) -> {?HIDDEN, false, Left1};
        Mixed -> Mixed
    end.

%% From two numbers in a row on it can be text.
-spec elements(term(), non_neg_integer(), non_neg_integer()) ->
    {term(), boolean(), non_neg_integer()}.
elements([_ | _], _Depth, 0) ->
    {?HIDDEN, true, 0};
elements([Head | Tail], Depth, Left) ->
    {Head1, HeadIsText, Left1} = element_of(Head, Depth, Left - 1),
    {Tail1, TailIsText, Left2} = elements(Tail, Depth, Left1),
    Shown =
        case Tail of
            [Next | _] when is_integer(Head), is_integer(Next) -> ?HIDDEN;
            _ -> [Head1 | Tail1]
        end,
    {Shown, HeadIsText andalso TailIsText, Left2};
elements(End, Depth, Left) ->
    {End1, Left1} = term(End, Depth, Left),
    {End1, End =:= [] orelse is_binary(End), Left1}.

-spec element_of(term(), non_neg_integer(), non_neg_integer()) ->
    {term(), boolean(), non_neg_integer()}.
element_of([_ | _] = List, Depth, Left) ->
    list(List, Depth, Left);
element_of(Element, Depth, Left) ->
    {Shown, Left1} = term(Element, Depth, Left),
    {Shown, is_piece(Element), Left1}.

-spec is_piece(term()) -> boolean().
is_piece(Byte) when is_integer(Byte) -> Byte >= 0 andalso Byte =< 255;
is_piece(Element) -> Element =:= [] orelse is_binary(Element).

%% What an option is set to. `ssl` puts what is wrong with a file beside its
%% path or behind it. A name that is text is none that we know, and can stand for
%% any of them.
-spec value(term(), term()) -> term().
value(Name, Value) ->
    {Shown, _Left} = value(Name, Value, ?MAX_DEPTH, ?MAX_ELEMENTS),
    Shown.

-spec value(term(), term(), non_neg_integer(), non_neg_integer()) ->
    {term(), non_neg_integer()}.
value(_Name, Value, _Depth, Left) when ?IS_UNSET(Value) ->
    {Value, Left};
value(Name, _Value, _Depth, Left) when ?IS_SECRET_OPT(Name) ->
    {?HIDDEN, Left};
value(Name, Value, _Depth, Left) when
    is_binary(Name) orelse is_list(Name), is_atom(Value) orelse is_number(Value)
->
    {?HIDDEN, Left};
value(Name, {File, Fault}, Depth, Left) when ?IS_FILE_OPT(Name) ->
    {File1, Left1} = path(File, Depth, Left),
    {Fault1, Left2} = term(Fault, Depth, Left1),
    {{File1, Fault1}, Left2};
value(Name, File, Depth, Left) when ?IS_FILE_OPT(Name) ->
    path(File, Depth, Left);
value(trusted_proxies, Networks, Depth, Left) when length(Networks) > 0 ->
    %% One of them is wrong, and a network is no secret.
    case lists:all(fun is_short_text/1, Networks) of
        true -> {Networks, Left};
        false -> term(Networks, Depth, Left)
    end;
value(_Name, Value, Depth, Left) ->
    term(Value, Depth, Left).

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
        false -> term(File, Depth, Left)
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

%% The runtime puts a value behind some names. A call to a process that is
%% gone, or that died of it, has what it was asked in its reason, and the stack
%% it ended with. What the user's own `init_route/1` or `init/1` met is shown as
%% it is, and so is the path of a route that is refused for its place in the
%% table or for the path itself. All the rest shows what is wrong, a name, a
%% number or a short text, and nothing of what is inside a value: the options of
%% `ssl` can stand under the name of any other option, in any shape.
-spec reason(term()) -> term().
reason({Kind, Value}) when
    Kind =:= badmatch;
    Kind =:= case_clause;
    Kind =:= try_clause;
    Kind =:= else_clause;
    Kind =:= badarg;
    Kind =:= badrecord;
    Kind =:= badmap;
    Kind =:= badkey;
    Kind =:= badfun;
    Kind =:= badarity;
    Kind =:= bad_generator;
    Kind =:= bad_generators;
    Kind =:= bad_filter;
    Kind =:= nocatch
->
    {Kind, term(Value)};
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
        true -> {reason(Reason), [hd(roadrunner_event:without_args([Frame])) || Frame <- Stack]};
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
