-module(roadrunner_redact_tests).
-include_lib("eunit/include/eunit.hrl").
-include("roadrunner_crash.hrl").

%% A term keeps its shape, its atoms and what prints without its content.
term_test_() ->
    Ref = make_ref(),
    Fun = fun() -> secret end,
    [
        ?_assertEqual(Expected, roadrunner_redact:term(Term))
     || {Expected, Term} <- [
            {eaddrinuse, eaddrinuse},
            {[], []},
            {redacted, ~"bytes"},
            {redacted, <<1:3>>},
            {redacted, "text"},
            {redacted, [1, atom]},
            {17, 17},
            {-1.5, -1.5},
            {5_000_000_000, 5_000_000_000},
            {redacted, 1 bsl 53},
            {redacted, -1 bsl 255},
            {{}, {}},
            {{redacted}, {~"bytes"}},
            {{redacted, redacted}, {~"bytes", ~"more"}},
            {[atom, 1, redacted], [atom, 1, ~"bytes"]},
            {[a | redacted], [a | ~"tail"]},
            {[{a, 1} | redacted], [{a, 1} | "text"]},
            %% Text in pieces.
            {redacted, [~"by", $t, ["es"]]},
            {{key, redacted}, {key, [~"by", $t]}},
            {[groups, {versions, ['tlsv1.2']}], [groups, {versions, ['tlsv1.2']}]},
            {#{nested => #{key => {'ECPrivateKey', redacted}}}, #{
                nested => #{key => {'ECPrivateKey', ~"k"}}
            }},
            {{Ref, self(), Fun}, {Ref, self(), Fun}},
            %% These by their name, whatever the value looks like.
            {{password, redacted}, {password, an_atom}},
            {{passphrase, redacted}, {passphrase, 730194}},
            {#{password => redacted, secret => redacted}, #{password => an_atom, secret => Fun}},
            %% A name that is text can be one of these.
            {{redacted, redacted}, {~"password", 730194}},
            {[{redacted, redacted}], [{"password", an_atom}]},
            {#{redacted => redacted}, #{~"password" => 730194}},
            {{redacted, #{a => 1}}, {~"tls", #{a => 1}}}
        ]
    ].

%% What was never set is no secret, and is what is wrong.
unset_test_() ->
    [
        ?_assertEqual(Term, roadrunner_redact:term(Term))
     || Unset <- [undefined, false, nil, <<>>, ""],
        Term <- [Unset, {password, Unset}, #{secret => Unset}, {~"", Unset}, [{keyfile, Unset}]]
    ].

%% A file's path is what the user looks for in an error.
path_test_() ->
    [
        ?_assertEqual(File, roadrunner_redact:path(File))
     || File <- [
            "key.pem",
            ~"key.pem",
            ~"/run/secrets/key",
            "priv/key.pem",
            "/with a space/key",
            [$s, $c, $h, $l, 252, $s, $s, $e, $l, $., $p, $e, $m],
            <<"schl", 252/utf8, "ssel.pem">>,
            %% As `ssl` gives it: the bytes of its UTF-8 as a list.
            binary_to_list(<<"gr", 223/utf8, "e.pem">>),
            %% As a file or a variable had it, which is what is wrong.
            "/run/secrets/cert.pem\n",
            ~"certs/cert.pem\r\n"
        ]
    ].

%% What belongs into the file, given in its place, is not shown.
no_path_test_() ->
    Der = public_key:der_encode(
        'PrivateKeyInfo', public_key:generate_key({namedCurve, secp256r1})
    ),
    Pem = public_key:pem_encode([{'PrivateKeyInfo', Der, not_encrypted}]),
    [
        ?_assertEqual(roadrunner_redact:term(File), roadrunner_redact:path(File))
     || File <- [
            "neither a dot nor a slash in front",
            "",
            ~"",
            Pem,
            binary_to_list(Pem),
            binary:replace(Pem, ~"\n", ~"\\n", [global]),
            Der,
            binary_to_list(Der),
            base64:encode(Der),
            <<(base64:encode(Der))/binary, "\n">>,
            "a password\n",
            binary:encode_hex(Der),
            %% As `openssl pkcs12` writes it, with the line breaks lost on the way.
            binary:replace(<<"friendlyName: www.example.com ", Pem/binary>>, ~"\n", ~" ", [global]),
            [$/ | lists:duplicate(5000, $a)],
            ["deep.", "list"],
            [$/, $a | improper],
            42
        ]
    ].

%% Where the errors of `ssl` and of the options have such a file.
file_options_test_() ->
    Text = ~"-----BEGIN PRIVATE KEY-----\nMIG",
    [
        ?_assertEqual(Expected, roadrunner_redact:term(Term))
     || {Expected, Term} <- [
            {
                {options, {keyfile, "a.pem", [{'PrivateKeyInfo', redacted, not_encrypted}]}},
                {options, {keyfile, "a.pem", [{'PrivateKeyInfo', ~"der", not_encrypted}]}}
            },
            {
                {options, {cacertfile, {"a.pem", {error, enoent}}}},
                {options, {cacertfile, {"a.pem", {error, enoent}}}}
            },
            {{dhfile, redacted}, {dhfile, Text}},
            {{options, {cert, "cert.pem"}}, {options, {cert, "cert.pem"}}},
            {{options, {cert, [redacted, a]}}, {options, {cert, [~"der", a]}}},
            {#{certfile => "a.pem", keyfile => redacted}, #{certfile => "a.pem", keyfile => Text}},
            {#{trusted_proxies => [~"::1", "10/8"]}, #{trusted_proxies => [~"::1", "10/8"]}},
            {#{trusted_proxies => [redacted, a]}, #{trusted_proxies => [~"::1", a]}},
            {{other, redacted}, {other, "a.pem"}}
        ]
    ].

%% The `protocols` of a listener, whose names and numbers stay.
protocols_test_() ->
    [
        ?_assertEqual(Expected, roadrunner_redact:term(Protocols))
     || {Expected, Protocols} <- [
            {[http1, {http3, #{secret => redacted, listeners => 2}}], [
                http1, {http3, #{secret => 17, listeners => 2}}
            ]},
            {[{http3, [{secret, redacted}, {listeners, 2}]}], [
                {http3, [{secret, ~"s"}, {listeners, 2}]}
            ]},
            {
                {http3, #{misspelled => redacted, listeners => 2}},
                {http3, #{misspelled => ~"s", listeners => 2}}
            },
            {{http3, #{misspelled => redacted}}, {http3, #{misspelled => "a text"}}},
            {{http3, #{misspelled => redacted}}, {http3, #{misspelled => 1 bsl 255}}},
            {{http3, secret, redacted}, {http3, secret, ~"s"}},
            {[http1, 2 | improper], [http1, 2 | improper]}
        ]
    ].

%% How large and how deep a term is can be a client's choice, and the work is
%% the same for all of these.
large_terms_test_() ->
    Levels = lists:seq(1, 300_000),
    Nested = fun(Add) -> fun() -> lists:foldl(fun(_, Term) -> Add(Term) end, null, Levels) end end,
    Wide = fun(Element) -> fun() -> [Element(N) || N <- Levels] end end,
    [
        {timeout, 60, fun() ->
            Shown = roadrunner_redact:reason({badmatch, Make()}),
            ?assert(iolist_size(io_lib:format("~p", [Shown])) < 200_000)
        end}
     || Make <- [
            Nested(fun(T) -> [T] end),
            Nested(fun(T) -> [a, T] end),
            Nested(fun(T) -> [T, a] end),
            Nested(fun(T) -> [~"a" | T] end),
            Nested(fun(T) -> #{~"a" => T} end),
            Nested(fun(T) -> #{[T] => a} end),
            Nested(fun(T) -> [#{~"a" => [T]}] end),
            Nested(fun(T) -> {T} end),
            Nested(fun(T) -> {a, [T]} end),
            Nested(fun(T) -> {a, b, T} end),
            Nested(fun(T) -> #{cert => T} end),
            Nested(fun(T) -> {keyfile, T} end),
            Nested(fun(T) -> #{local => {T, a}} end),
            Wide(fun(_) -> null end),
            Wide(fun(_) -> ~"a" end),
            Wide(fun(_) -> [~"a", null] end),
            Wide(fun(_) -> [~"a", [~"b", [null]]] end),
            Wide(fun(_) -> #{~"a" => [null]} end),
            Wide(fun(N) -> {a, N, #{b => N}} end),
            fun() -> #{N => [null] || N <- Levels} end,
            fun() -> list_to_tuple(Levels) end,
            fun() -> tree(3) end,
            fun() -> names(3) end
        ]
    ].

%% The names that say what their value is do not start the count again.
large_terms_under_a_name_test_() ->
    Levels = lists:seq(1, 100_000),
    [
        {
            lists:concat([Name, " ", Shape]),
            {timeout, 60, fun() ->
                Term = lists:foldl(fun(_, T) -> Under(Name, T) end, null, Levels),
                [
                    ?assert(iolist_size(io_lib:format("~p", [Shown])) < 200_000)
                 || Shown <- [
                        roadrunner_redact:term(Term),
                        roadrunner_redact:reason({invalid_listener_opt, Name, Term}),
                        roadrunner_redact:reason({invalid_route, Term}),
                        roadrunner_redact:data(Term),
                        roadrunner_redact:handler_reason({badmatch, Term})
                    ]
                ]
            end}
        }
     || Name <- [
            cert,
            certfile,
            keyfile,
            cacertfile,
            dhfile,
            local,
            trusted_proxies,
            key,
            password,
            tls,
            protocols,
            path,
            handler,
            methods
        ],
        {Shape, Under} <- [
            {map, fun(N, T) -> #{N => T} end},
            {pair, fun(N, T) -> {N, T} end},
            {fault, fun(N, T) -> {N, {T, enoent}} end},
            {list, fun(N, T) -> [{N, [T, a]}] end}
        ]
    ].

names(0) -> null;
names(Depth) -> #{N => names(Depth - 1) || N <- lists:seq(1, 32)}.

tree(0) -> [~"a", null];
tree(Depth) -> [tree(Depth - 1) || _ <- lists:seq(1, 64)].

shortened_terms_test_() ->
    [
        ?_assertEqual(Shown, roadrunner_redact:term(Term))
     || {Shown, Term} <- [
            {[a || _ <- lists:seq(1, 1000)], [a || _ <- lists:seq(1, 1000)]},
            {[a || _ <- lists:seq(1, 1000)] ++ redacted, [a || _ <- lists:seq(1, 1001)]},
            {#{redacted => redacted}, #{N => N || N <- lists:seq(1, 33)}},
            {redacted, [~"text" || _ <- lists:seq(1, 1001)]},
            {[[redacted, null], [redacted, null]], [[~"a", null], [~"a", null]]},
            {{a, {b}, [[c]]}, {a, {b}, [[c]]}},
            {
                [a || _ <- lists:seq(1, 998)] ++ [#{redacted => redacted} | redacted],
                [a || _ <- lists:seq(1, 998)] ++ [#{b => c}, d]
            },
            {nested(20, a), nested(20, a)},
            {nested(20, redacted), nested(20, [a])},
            {nested(20, redacted), nested(20, {a, b})},
            {nested(20, redacted), nested(20, #{a => b})}
        ]
    ].

nested(Levels, Innermost) ->
    lists:foldl(
        fun
            (N, Term) when N rem 3 =:= 0 -> [Term];
            (N, Term) when N rem 3 =:= 1 -> {a, Term};
            (_, Term) -> #{a => Term}
        end,
        Innermost,
        lists:seq(1, Levels)
    ).

%% The missing key, which most often is the whole mistake, but can be a token.
missing_key_test_() ->
    Shown = [
        user_id,
        7,
        ~"id",
        ~"x",
        ~"user_id",
        ~"userId",
        ~"Content-Type",
        ~"x-api-key",
        ~"session.id",
        ~"abcdefghijklmnopqrst"
    ],
    Hidden = [
        ~"",
        ~"abcdefghijklmnopqrstu",
        ~"address2",
        ~"userID",
        ~"ID",
        ~"A",
        ~"_csrf",
        ~"user_",
        ~"user__id",
        ~"alice@x.org",
        ~"two words",
        ~"q8Zt-3xYv_Lm0PwK",
        <<255>>,
        <<1:1>>,
        "user_id"
    ],
    [?_assertEqual({badkey, K}, roadrunner_redact:handler_reason({badkey, K})) || K <- Shown] ++
        [
            ?_assertEqual({badkey, K}, roadrunner_redact:handler_reason({badkey, K, #{K => a}}))
         || K <- Shown
        ] ++
        [
            ?_assertEqual({badkey, redacted}, roadrunner_redact:handler_reason({badkey, K}))
         || K <- Hidden
        ].

%% Errors in which Erlang, its libraries or Elixir put a value by themselves. The title is
%% the code that raises it, for some only in an older version.
runtime_error_test_() ->
    V = ~"a secret",
    Stack = [{m, f, [V], [{file, "m.erl"}, {line, 1}]}],
    StackWithout = [{m, f, 1, [{file, "m.erl"}, {line, 1}]}],
    Fun = fun erlang:is_map/1,
    [
        {Raised, ?_assertEqual(Expected, roadrunner_redact:handler_reason(Reason))}
     || {Raised, Expected, Reason} <- [
            %% Of Erlang.
            {"{ok, _} = V", {badmatch, redacted}, {badmatch, V}},
            {"case V of a -> b end", {case_clause, redacted}, {case_clause, V}},
            {"try V of a -> b after c end", {try_clause, redacted}, {try_clause, V}},
            {"maybe a ?= V else b -> c end", {else_clause, redacted}, {else_clause, V}},
            {"V andalso true", {badarg, redacted}, {badarg, V}},
            {"V#{a => b}", {badmap, redacted}, {badmap, V}},
            {"Map#{V := a}", {badkey, redacted}, {badkey, V}},
            {"V#user.name", {badrecord, redacted}, {badrecord, V}},
            {"V()", {badfun, redacted}, {badfun, V}},
            {"Fun(V, a)", {badarity, {Fun, [redacted, a]}}, {badarity, {Fun, [V, a]}}},
            {"[a || _ <- V]", {bad_generator, redacted}, {bad_generator, V}},
            {
                "[a || _ <- V && _ <- []]",
                {bad_generators, {redacted, []}},
                {bad_generators, {V, []}}
            },
            {"[a || V]", {bad_filter, redacted}, {bad_filter, V}},
            {"json:encode({V})", {unsupported_type, {redacted}}, {unsupported_type, {V}}},
            {
                "gen_server:call(gone, {login, V})",
                {noproc, {gen_server, call, [gone, {login, redacted}]}},
                {noproc, {gen_server, call, [gone, {login, V}]}}
            },
            {
                "gen_server:call(Pid, a), which fails on V",
                {{{badmatch, redacted}, StackWithout}, {gen_server, call, [pid, a]}},
                {{{badmatch, V}, Stack}, {gen_server, call, [pid, a]}}
            },
            {
                "gen_server:call(Pid, a), which throws V",
                {{{nocatch, redacted}, StackWithout}, {gen_server, call, [pid, a]}},
                {{{nocatch, V}, Stack}, {gen_server, call, [pid, a]}}
            },
            {
                "gen_server:call(Pid, a), whose callback returns V",
                {{bad_return_value, redacted}, {gen_server, call, [pid, a]}},
                {{bad_return_value, V}, {gen_server, call, [pid, a]}}
            },
            {
                "erpc:call(Node, fun() -> a = V end)",
                {exception, {badmatch, redacted}, StackWithout},
                {exception, {badmatch, V}, Stack}
            },
            {
                "erpc:call(Node, fun() -> gen_server:call(gone, V) end)",
                {exception, {noproc, {gen_server, call, [gone, redacted]}}},
                {exception, {noproc, {gen_server, call, [gone, V]}}}
            },
            {
                "erpc:call(Node, Fun), whose process gets exit(Pid, {{badmatch, V}, Stack})",
                {signal, {{badmatch, redacted}, StackWithout}},
                {signal, {{badmatch, V}, Stack}}
            },
            {
                "gen_statem:call(Pid, a), whose callback returns {oops, V}",
                {
                    {{bad_return_from_state_function, {oops, redacted}}, StackWithout},
                    {gen_statem, call, [pid, a]}
                },
                {{{bad_return_from_state_function, {oops, V}}, Stack}, {gen_statem, call, [pid, a]}}
            },
            {
                "gen_statem:call(Pid, a), whose callback has the action {oops, V}",
                {
                    {{bad_action_from_state_function, {oops, redacted}}, StackWithout},
                    {gen_statem, call, [pid, a]}
                },
                {{{bad_action_from_state_function, {oops, V}}, Stack}, {gen_statem, call, [pid, a]}}
            },
            {"gb_trees:insert(V, a, Tree)", {key_exists, redacted}, {key_exists, V}},
            {
                "mnesia:dirty_read(gone, V)",
                {aborted, {no_exists, [gone, redacted]}},
                {aborted, {no_exists, [gone, V]}}
            },
            {
                "mnesia:dirty_write(tab, {wrong, V})",
                {aborted, {bad_type, {wrong, redacted}}},
                {aborted, {bad_type, {wrong, V}}}
            },
            {
                "mnesia:activity(transaction, fun() -> mnesia:write({tab, V}) end)",
                {aborted, {bad_type, tab, {tab, redacted}}},
                {aborted, {bad_type, tab, {tab, V}}}
            },
            {
                "mnesia:activity(transaction, fun() -> gen_server:call(gone, V) end)",
                {aborted, {noproc, {gen_server, call, [gone, redacted]}}},
                {aborted, {noproc, {gen_server, call, [gone, V]}}}
            },
            {
                "mnesia:activity(transaction, fun() -> a = V end)",
                {aborted, {{badmatch, redacted}, StackWithout}},
                {aborted, {{badmatch, V}, Stack}}
            },
            {
                "mnesia:activity(transaction, fun() -> a = 1 end)",
                {aborted, {{badmatch, 1}, StackWithout}},
                {aborted, {{badmatch, 1}, StackWithout}}
            },
            %% Of Elixir.
            {"V and true", {badbool, 'and', redacted}, {badbool, 'and', V}},
            {"V or true", {badbool, 'or', redacted}, {badbool, 'or', V}},
            {
                "%User{V | name: a}",
                {badstruct, 'Elixir.User', redacted},
                {badstruct, 'Elixir.User', V}
            },
            {"map.name", {badkey, name}, {badkey, name, #{~"name" => V}}},
            {"V.name", {badkey, name}, {badkey, name, V}},
            {
                "Task.await(task), which fails on V",
                {{{badmatch, redacted}, StackWithout}, {'Elixir.Task', await, [task, 5000]}},
                {{{badmatch, V}, Stack}, {'Elixir.Task', await, [task, 5000]}}
            },
            {
                "Keyword.fetch!(list, :name)",
                elixir_error('KeyError', key, name, redacted),
                elixir_error('KeyError', key, name, V)
            },
            {
                "reraise of {:ok, _} = V",
                elixir_error('MatchError', message, nil, redacted),
                elixir_error('MatchError', message, nil, V)
            }
        ]
    ].

%% What a function for a listener's options met. A password is at hand there.
listener_opts_failed_with_a_value_test_() ->
    V = ~"a secret",
    [
        {Raised,
            ?_assertEqual(
                {listener_opts_failed, Expected},
                roadrunner_redact:reason({listener_opts_failed, Reason})
            )}
     || {Raised, Expected, Reason} <- [
            {"V and true", {badbool, 'and', redacted}, {badbool, 'and', V}},
            {"%User{V | a: 1}", {badstruct, 'Elixir.User', redacted},
                {badstruct, 'Elixir.User', V}},
            {"V.port", {badkey, port}, {badkey, port, V}},
            {"map.port", {badkey, port}, {badkey, port, #{token => V}}},
            {
                "gen_server:call(vault, get), which fails with badarg",
                {{badarg, [{m, f, 1, [{line, 1}]}]}, {gen_server, call, [vault, redacted]}},
                {{badarg, [{m, f, [V], [{line, 1}]}]}, {gen_server, call, [vault, get]}}
            },
            {
                "Task.await(task), which fails on V and true",
                {{{badbool, 'and', redacted}, []}, {'Elixir.Task', await, [redacted, redacted]}},
                {{{badbool, 'and', V}, []}, {'Elixir.Task', await, [~"task", 5000]}}
            }
        ]
    ].

elixir_error(Name, Field, Value, Term) ->
    #{'__struct__' => Name, '__exception__' => true, Field => Value, term => Term}.

%% A call that fails with a secret among its arguments, or in its reason.
with_secret_test_() ->
    Secret = roadrunner_secret:new(~"a secret"),
    Met = fun(Fun) ->
        try roadrunner_redact:with_secret(Secret, Fun) of
            Result -> Result
        catch
            Class:Reason:Stack ->
                [{_, _, Args, _} | _] = Stack,
                {Class, Reason, Args}
        end
    end,
    [
        ?_assertEqual(8, roadrunner_redact:with_secret(Secret, fun byte_size/1)),
        ?_assertEqual({error, badarg, 1}, Met(fun(S) -> list_to_integer(id(S)) end)),
        ?_assertMatch({error, {badmatch, redacted}, _}, Met(fun(S) -> a = id(S) end)),
        ?_assertMatch({error, {bad_key, redacted}, _}, Met(fun(S) -> error({bad_key, S}) end)),
        ?_assertMatch({throw, redacted, _}, Met(fun(S) -> throw(S) end)),
        %% What its callers wait for stays.
        ?_assertMatch({error, system_limit, _}, Met(fun(_) -> error(system_limit) end)),
        ?_assertMatch(
            {error, {badmatch, {error, eaddrinuse}}, _},
            Met(fun(_) -> ok = id({error, eaddrinuse}) end)
        ),
        ?_assertMatch(
            {exit, {noproc, {gen_server, call, _}}, _}, Met(fun(S) -> gen_server:call(gone, S) end)
        ),
        ?_assertError(not_a_secret, roadrunner_redact:with_secret(~"a secret", fun id/1))
    ].

id(Term) -> Term.

%% What the user's own code met: the values it did not put there are left out,
%% and its own errors are as they were.
handler_reason_test_() ->
    Held = {state, ~"a key", [~"another"]},
    Without = {state, redacted, redacted},
    Stack = [{m, f, [Held], [{file, "m.erl"}, {line, 1}]}, {m, g, 0, []}],
    StackWithout = [{m, f, 1, [{file, "m.erl"}, {line, 1}]}, {m, g, 0, []}],
    [
        ?_assertEqual(Expected, roadrunner_redact:handler_reason(Reason))
     || {Expected, Reason} <- [
            {{badmatch, Without}, {badmatch, Held}},
            {{bad_return, Without}, {bad_return, Held}},
            {{invalid_cookie_value, redacted}, {invalid_cookie_value, ~"a value"}},
            {{header_injection, value, redacted}, {header_injection, value, ~"a value"}},
            %% From a function that `erpc` called.
            {{exception, {badmatch, Without}, StackWithout}, {exception, {badmatch, Held}, Stack}},
            {{exception, Held, no_stack}, {exception, Held, no_stack}},
            {{exception, Held}, {exception, Held}},
            {{aborted, Held}, {aborted, Held}},
            %% `badarg` has a value beside it, or the stack of a process that ended so.
            {{badarg, StackWithout}, {badarg, Stack}},
            {{badarg, redacted}, {badarg, [~"a key"]}},
            {{badarg, Without}, {badarg, Held}},
            %% From a call to a process that is gone, or that died of it.
            {
                {{badarg, StackWithout}, {gen_server, call, [a_name]}},
                {{badarg, Stack}, {gen_server, call, [a_name]}}
            },
            {
                {timeout, {gen_server, call, [a_name, {get_user, 42, redacted}, 5000]}},
                {timeout, {gen_server, call, [a_name, {get_user, 42, ~"alice"}, 5000]}}
            },
            {
                {{bad_return_value, Without}, {gen_server, call, [a_name]}},
                {{bad_return_value, Held}, {gen_server, call, [a_name]}}
            },
            %% The names in a small map say what it does not have.
            {
                {badmatch, #{~"name" => redacted, redacted => redacted}},
                {badmatch, #{~"name" => ~"A", ~"a1" => 1}}
            },
            {
                {badmatch, {ok, #{~"name" => redacted}}},
                {badmatch, {ok, #{~"name" => ~"A"}}}
            },
            {
                {badmatch, #{redacted => redacted}},
                {badmatch,
                    #{<<$a, ($a + N div 26), ($a + N rem 26)>> => ~"A" || N <- lists:seq(0, 32)}}
            },
            {{badmatch, {error, enoent}}, {badmatch, {error, enoent}}},
            {{badmatch, {error, redacted}}, {badmatch, {error, ~"no such user"}}},
            %% Errors of Elixir.
            {{badbool, 'and', redacted}, {badbool, 'and', ~"a value"}},
            {
                #{
                    '__struct__' => a,
                    '__exception__' => true,
                    message => ~"a text",
                    term => Without
                },
                #{'__struct__' => a, '__exception__' => true, message => ~"a text", term => Held}
            },
            {
                #{'__struct__' => a, '__exception__' => true, message => redacted, key => redacted},
                #{'__struct__' => a, '__exception__' => true, message => "a text", key => ~"a key"}
            },
            %% The names of options mean nothing in the user's data.
            {
                {badmatch, #{local => redacted, domain => redacted, n => 999_999_999}},
                {badmatch, #{local => ~"john.doe", domain => ~"example.com", n => 999_999_999}}
            },
            {{badmatch, [{cert, redacted}]}, {badmatch, [{cert, ~"/reset/a"}]}},
            {{badmatch, {redacted, redacted}}, {badmatch, {1_000_000_000, [~"10.0.0.0/8"]}}},
            {
                {badmatch, #{trusted_proxies => redacted}},
                {badmatch, #{trusted_proxies => [~"a b"]}}
            },
            %% Of a database.
            {
                {badmatch,
                    {error, #{
                        code => unique, constraint => ~"users_email_index", table => redacted
                    }}},
                {badmatch,
                    {error, #{code => unique, constraint => ~"users_email_index", table => ~"a b"}}}
            },
            %% Of Gleam.
            {
                #{
                    gleam_error => let_assert,
                    message => ~"no match",
                    file => ~"src/app/web.gleam",
                    module => ~"app/web",
                    function => ~"main",
                    line => 7,
                    value => {ok, redacted}
                },
                #{
                    gleam_error => let_assert,
                    message => ~"no match",
                    file => ~"src/app/web.gleam",
                    module => ~"app/web",
                    function => ~"main",
                    line => 7,
                    value => {ok, ~"a value"}
                }
            },
            {
                #{
                    gleam_error => assert,
                    kind => binary_operator,
                    operator => '==',
                    left => #{kind => expression, value => redacted, start => 1, 'end' => 2},
                    right => #{kind => expression, value => redacted, start => 1, 'end' => 2}
                },
                #{
                    gleam_error => assert,
                    kind => binary_operator,
                    operator => '==',
                    left => #{kind => expression, value => ~"a value", start => 1, 'end' => 2},
                    right => #{kind => expression, value => ~"a value", start => 1, 'end' => 2}
                }
            },
            {
                #{
                    gleam_error => assert,
                    kind => function_call,
                    arguments => [
                        #{kind => expression, value => redacted, start => 1, 'end' => 2},
                        #{kind => unevaluated, start => 3, 'end' => 4}
                    ]
                },
                #{
                    gleam_error => assert,
                    kind => function_call,
                    arguments => [
                        #{kind => expression, value => ~"a value", start => 1, 'end' => 2},
                        #{kind => unevaluated, start => 3, 'end' => 4}
                    ]
                }
            },
            {
                #{
                    gleam_error => assert,
                    kind => expression,
                    expression => #{kind => expression, value => redacted, start => 1, 'end' => 2}
                },
                #{
                    gleam_error => assert,
                    kind => expression,
                    expression => #{kind => expression, value => ~"a value", start => 1, 'end' => 2}
                }
            },
            {
                #{gleam_error => new_form, new_key => redacted},
                #{gleam_error => new_form, new_key => ~"a value"}
            },
            {
                #{
                    '__exception__' => true,
                    action => ~"read file",
                    path => ~"/srv/app/a.html",
                    reason => enoent
                },
                #{
                    '__exception__' => true,
                    action => ~"read file",
                    path => ~"/srv/app/a.html",
                    reason => enoent
                }
            },
            {
                #{'__exception__' => true, cause => #{'__exception__' => true, term => Without}},
                #{'__exception__' => true, cause => #{'__exception__' => true, term => Held}}
            },
            {
                {badmatch, Without},
                #{
                    '__struct__' => 'Elixir.Plug.Conn.WrapperError',
                    conn => Held,
                    reason => {badmatch, Held}
                }
            },
            {
                {{{badmatch, Without}, StackWithout}, {gen_server, call, [a_name]}},
                {{{badmatch, Held}, Stack}, {gen_server, call, [a_name]}}
            }
            | [
                {Own, Own}
             || Own <- [
                    boom,
                    ~"a text",
                    {my_error, Held},
                    {db_failed, #{message => ~"no such table"}},
                    {my_errors, [Held, Held]}
                ]
            ]
        ]
    ].

%% A crash keeps its class, its reason's kind and where it was.
raise_test_() ->
    Held = {state, ~"a key", [~"another"]},
    Without = {state, redacted, redacted},
    ValueKinds = [
        badmatch,
        case_clause,
        try_clause,
        else_clause,
        badarg,
        badrecord,
        badmap,
        badkey,
        badfun,
        badarity,
        bad_generator,
        bad_generators,
        bad_filter,
        bad_return,
        invalid_cookie_name,
        invalid_cookie_value,
        nocatch
    ],
    ResponseKinds = [header_injection, invalid_cookie_attr, invalid_close_payload, sse_line_break],
    Kept = [
        {error, {invalid_listener_opt, port, "80"}},
        {error, {invalid_listener_opt, ip, ~"127.0.0.1"}},
        {error, {invalid_listener_opt, request_timeout, 1 bsl 32}},
        {error, {listener_opt_conflict, ip, {local, "/run/a.sock"}, why}},
        {error, {invalid_listener_opt, tls, {certfile, "cert.pem", enoent}}},
        {error, {invalid_route, {~"/a", ~"a handler"}}},
        {error, {invalid_route, {"/api", a_handler}}},
        {error, {invalid_route, {binary:copy(~"/segment", 12), "a_handler"}}},
        {error, {invalid_route, #{path => "/" ++ lists:duplicate(90, $a), handler => a}}},
        {error, {invalid_route, {~"/api"}}},
        {error, {invalid_route, {"/api"}}},
        {error, {invalid_route_path, ~"/a/*b/c", wildcard_not_last}},
        {error, {invalid_route_methods, ["GET", ~"HEAD"]}},
        {error, {unreachable_route, 2, ~"/a/:b", [{1, ~"/:a/:b"}]}},
        {error, {invalid_route_path, binary:copy(~"/a", 50), wildcard_not_last}},
        {error, {invalid_listener_opt, port, <<>>}},
        {error, {invalid_listener_opt, password, undefined}},
        {error, {init_route_failed, ~"/a", a_handler, {badmatch, [~"what", {it, ~"met"}]}}},
        {error, {init_middleware_failed, a_middleware, {badmatch, #{line => "3 of the config"}}}},
        {error, {cannot_start_ssl, {ssl, {"no such file or directory", "ssl.app"}}}},
        {error, {cannot_start_ssl, {public_key, {not_running, crypto}}}},
        {error, {cannot_start_ssl, {ssl, a_reason}}},
        {error, {listener_opts_failed, {badkey, ~"tls_cert"}}},
        {error, {listener_opts_failed, {badmatch, {error, enoent}}}},
        {error, {listener_opts_failed, #{'__exception__' => true, env => ~"TLS_KEY"}}},
        {error,
            {listener_opts_failed, #{
                '__exception__' => true,
                action => ~"read file",
                path => ~"priv/key.pem",
                reason => enoent
            }}},
        {error,
            {listener_opts_failed, #{
                '__exception__' => true,
                message =>
                    ~"environment variable TLS_KEY is missing.\nSet it to the path of the key"
            }}},
        {error, badarith},
        {exit, normal},
        {exit, {shutdown, "told so"}},
        {throw, {a, ~"b"}}
    ],
    [
        [?_assertEqual({error, {K, Without}}, raised(error, {K, Held})) || K <- ValueKinds],
        [?_assertEqual({Class, Reason}, raised(Class, Reason)) || {Class, Reason} <- Kept],
        %% Another fault than a file that is not there goes the way of all others.
        ?_assertEqual(
            {error, {cannot_start_ssl, {ssl, {bad_return, Without}}}},
            raised(error, {cannot_start_ssl, {ssl, {bad_return, Held}}})
        ),
        [
            ?_assertEqual({error, {K, value, redacted}}, raised(error, {K, value, ~"a value"}))
         || K <- ResponseKinds
        ],
        %% A call to a process that is gone, and to one that died of it.
        ?_assertEqual(
            {exit, {noproc, {gen_server, call, [a_name, redacted, redacted]}}},
            raised(exit, {noproc, {gen_server, call, [a_name, Held, infinity]}})
        ),
        ?_assertEqual(
            {exit, {noproc, {gen_statem, call, [{via, a_registry, {web, redacted}}, redacted]}}},
            raised(exit, {noproc, {gen_statem, call, [{via, a_registry, {web, "a key"}}, Held]}})
        ),
        ?_assertEqual({exit, {gone, {m, f, []}}}, raised(exit, {gone, {m, f, []}})),
        ?_assertEqual(
            {exit, {{{badmatch, Without}, [{m, f, 1, []}]}, {gen_server, call, [p, redacted]}}},
            raised(exit, {{{badmatch, Held}, [{m, f, [Held], []}]}, {gen_server, call, [p, Held]}})
        ),
        %% Options of `ssl` under another name.
        [
            ?_assertEqual({error, Expected}, raised(error, Reason))
         || {Expected, Reason} <- [
                {
                    {invalid_listener_opt, send_timeout, [{password, redacted}]},
                    {invalid_listener_opt, send_timeout, [{password, "p"}]}
                },
                {
                    {invalid_listener_opt, port, redacted},
                    {invalid_listener_opt, port, lists:duplicate(64, $a)}
                },
                {{invalid_listener_opt, port, redacted}, {invalid_listener_opt, port, <<0, 200>>}},
                {{invalid_listener_opt, tls, redacted}, {invalid_listener_opt, tls, "a password"}},
                {
                    {invalid_listener_opt, tls, #{
                        certfile => redacted, pass => redacted, redacted => redacted
                    }},
                    {invalid_listener_opt, tls, #{certfile => "a.pem", pass => 7301, ~"key" => 1}}
                },
                {
                    {invalid_listener_opt, password, redacted},
                    {invalid_listener_opt, password, "a password"}
                },
                {{invalid_listener_opt, secret, redacted}, {invalid_listener_opt, secret, 42}},
                {{invalid_listener_opt, key, redacted}, {invalid_listener_opt, key, "a key"}},
                {
                    {invalid_listener_opt, key, {ec, redacted}},
                    {invalid_listener_opt, key, {ec, ~"a key"}}
                },
                {
                    {invalid_listener_opt, protocols, [http1, redacted]},
                    {invalid_listener_opt, protocols, [http1, ~"a secret"]}
                },
                {
                    {listener_opt_conflict, protocols, [{http3, #{secret => redacted}}], why},
                    {listener_opt_conflict, protocols, [{http3, #{secret => ~"s"}}], why}
                },
                {
                    {invalid_middleware, {a_module, #{key => redacted}}, no_call_3},
                    {invalid_middleware, {a_module, #{key => ~"k"}}, no_call_3}
                },
                {{invalid_route, {password, redacted}}, {invalid_route, {password, "p"}}},
                {
                    {invalid_route, {"/api", a_handler, #{token => redacted}}},
                    {invalid_route, {"/api", a_handler, #{token => ~"t"}}}
                },
                {
                    {invalid_route, #{path => "/api", handler => a_handler, state => redacted}},
                    {invalid_route, #{path => "/api", handler => a_handler, state => ~"t"}}
                },
                {
                    {invalid_route, #{keyfile => "key.pem", password => redacted}},
                    {invalid_route, #{keyfile => "key.pem", password => "p"}}
                },
                {
                    {invalid_route_methods, [~"GET", post, #{a => redacted}]},
                    {invalid_route_methods, [~"GET", post, #{a => ~"a key"}]}
                },
                {{invalid_route, {redacted}}, {invalid_route, {~"a key"}}},
                %% The user's function reads keys.
                {
                    {listener_opts_failed, {badmatch, {ok, redacted}}},
                    {listener_opts_failed, {badmatch, {ok, ~"a key"}}}
                },
                {
                    {listener_opts_failed, #{
                        '__exception__' => true, message => redacted, term => {ok, redacted}
                    }},
                    {listener_opts_failed, #{
                        '__exception__' => true,
                        message => ~"not a key: -----BEGIN PRIVATE KEY-----",
                        term => {ok, ~"a key"}
                    }}
                },
                {
                    {listener_opts_failed, #{'__exception__' => true, message => redacted}},
                    {listener_opts_failed, #{'__exception__' => true, message => "a charlist"}}
                },
                %% A list of arguments that is none.
                {{gone, {m, f, [a | redacted]}}, {gone, {m, f, [a | ~"a key"]}}},
                %% What looks like a call or like a stack at first sight.
                {{gone, {password, redacted, []}}, {gone, {password, an_atom, []}}},
                {
                    {gone, [{raw, 6, 18, redacted}, {password, redacted}]},
                    {gone, [{raw, 6, 18, <<1>>}, {password, "p"}]}
                },
                {{gone, [{a, b, [redacted | tail], c}]}, {gone, [{a, b, ["p" | tail], c}]}},
                {
                    {gone, [{m, f, 1, [{line, 1}]}, {m, g, 1, []}]},
                    {gone, [{m, f, 1, [{line, 1}]}, {m, g, [~"a key"], []}]}
                },
                {
                    {gone, [{error, db, redacted, redacted}]},
                    {gone, [{error, db, "08006", "refused"}]}
                },
                {
                    {gone, [{error, db, 1, [{password, redacted}]}]},
                    {gone, [{error, db, 1, [{password, "p"}]}]}
                }
            ]
        ],
        %% The arguments of a call that matches no clause.
        ?_assertMatch(
            {error, function_clause, [{?MODULE, only_one, 1, _} | _]},
            raised(fun() -> only_one(~"a key") end)
        )
    ].

%% Whatever shape a wrong option has and whatever the error is called, nothing
%% of what is inside a value shows.
nothing_inside_a_value_shows_test_() ->
    Text = ~"a key",
    Values = [
        Text,
        #{password => Text},
        {password, Text},
        [{key, {'PrivateKeyInfo', Text}}],
        #{deep => [{in, #{it => binary_to_list(Text)}}]}
    ],
    Shapes = [
        fun(Value) -> [Value] end,
        fun(Value) -> [[a, Value] | tail] end,
        fun(Value) -> [a | Value] end,
        fun(Value) -> {Value} end,
        fun(Value) -> {a, Value} end,
        fun(Value) -> {"/a", a_handler, Value} end,
        fun(Value) -> {~"/a", [Value]} end,
        fun(Value) -> {[Value], a_handler} end,
        fun(Value) -> #{a => Value} end,
        fun(Value) -> #{path => [Value], handler => [Value], state => Value} end
    ],
    Faults = [
        fun(Value) -> {invalid_listener_opt, port, Value} end,
        fun(Value) -> {listener_opt_conflict, port, Value, why} end,
        fun(Value) -> {invalid_grpc_opt, codec, Value} end,
        fun(Value) -> {invalid_middleware, Value, no_call_3} end,
        fun(Value) -> {invalid_route, Value} end,
        fun(Value) -> {invalid_route_methods, Value} end,
        fun(Value) -> {a_new_one, 1, Value, 2} end,
        fun(Value) -> {Value, why} end
    ],
    [
        ?_assertEqual({Reason, nomatch}, {Reason, binary:match(term_to_binary(Raised), Text)})
     || Value <- Values,
        Shape <- Shapes,
        Fault <- Faults,
        Reason <- [Fault(Shape(Value))],
        %% This one shows a list of texts, to say which route it is.
        Reason =/= {invalid_route_methods, [Text]},
        Raised <- [raised(error, Reason)]
    ].

raised(Class, Reason) ->
    {RaisedClass, RaisedReason, _Stack} = raised(fun() -> erlang:Class(Reason) end),
    {RaisedClass, RaisedReason}.

raised(Fun) ->
    try
        try
            Fun()
        catch
            Class0:Reason0:Stack0 -> roadrunner_redact:raise(Class0, Reason0, Stack0)
        end
    catch
        Class:Reason:Stack -> {Class, Reason, Stack}
    end.

only_one(1) -> ok.

secret_test() ->
    Secret = roadrunner_secret:new({key, ~"a key"}),
    ?assertEqual({key, ~"a key"}, roadrunner_secret:reveal(Secret)),
    ?assertMatch("#Fun<roadrunner_secret." ++ _, lists:flatten(io_lib:format("~p", [Secret]))).

%% One that was never wrapped is a mistake, and the error does not show it.
bare_secret_test() ->
    {Class, Reason, Stack} = raised(fun() -> roadrunner_secret:reveal(~"a key") end),
    ?assertEqual({error, not_a_secret}, {Class, Reason}),
    ?assertEqual(nomatch, binary:match(term_to_binary(Stack), ~"a key")).

%% A process that serves requests cleans what it crashes with, also where it
%% goes on after it slept. Here each is given a state that it cannot take, with
%% a text in it.
the_ends_of_processes_test_() ->
    Bad = #{state => ~"a key"},
    Timer = fun() -> erlang:start_timer(60_000, self(), unused) end,
    Starts = #{
        sniff => fun() -> roadrunner_conn_loop:sniff_recv_hib(Bad, 0, Timer()) end,
        http2 => fun() -> roadrunner_conn_loop_http2:recv_more_hib(Bad, Timer()) end,
        http3 => fun() -> roadrunner_conn_loop_http3:awake(Bad) end,
        quic => fun() -> roadrunner_quic_connection:run(Bad) end,
        websocket => fun() -> roadrunner_ws_session:resume(Bad) end,
        worker => fun() ->
            roadrunner_stream_worker:run(no_worker, h2, self(), 1, Bad, Bad, undefined)
        end
    },
    [{atom_to_list(Name), fun() -> cleaned(Start) end} || Name := Start <- Starts].

cleaned(Start) ->
    {Pid, Mon} = spawn_monitor(Start),
    receive
        {'DOWN', Mon, process, Pid, {Reason, [_ | _] = Stack}} ->
            ?assertEqual(roadrunner_event:without_args(Stack), Stack),
            ?assertEqual(nomatch, binary:match(term_to_binary({Reason, Stack}), ~"a key"))
    after 5_000 -> error(not_ended)
    end.

%% An exit on purpose is no crash. The same reason as an error or a throw is one.
is_crash_test_() ->
    Ends = [normal, shutdown, {shutdown, why}],
    [
        [?_assertNot(is_crash(exit, Reason)) || Reason <- Ends],
        [?_assert(is_crash(Class, Reason)) || Class <- [error, throw], Reason <- Ends],
        [
            ?_assert(is_crash(exit, Reason))
         || Reason <- [killed, {}, {normal}, {shutdown, a, b}, {why, shutdown}, "shutdown"]
        ]
    ].

is_crash(Class, Reason) when ?IS_CRASH(Class, Reason) -> true;
is_crash(_Class, _Reason) -> false.
