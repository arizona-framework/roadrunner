-module(roadrunner_shorten_tests).
-moduledoc "Unit tests for what `roadrunner_shorten` leaves of a term in a report.".

-include_lib("eunit/include/eunit.hrl").

%% What fits is reported as it is.
as_it_is_test_() ->
    [
        ?_assertEqual(Term, roadrunner_shorten:term(Term))
     || Term <- [
            boom,
            1.5,
            -7,
            1 bsl 1000,
            [],
            {},
            #{},
            <<>>,
            ~"a text",
            "a text",
            <<1:3>>,
            [a | b],
            [1, 2 | c],
            [$a, "b", ~"c"],
            {badmatch, {error, {pgsql, #{code => ~"23505", detail => [a, {b, "c"}]}}}},
            binary:copy(~"a", 11_000),
            binary:copy(<<"\xC3\xB6">>, 5_000),
            lists:duplicate(11_000, $a),
            lists:duplicate(2_000, a),
            nested(100, fun(T) -> [T] end),
            self(),
            fun as_it_is_test_/0
        ]
    ].

%% Each is larger than the size: it is cut, and says so.
cut_test_() ->
    Deep = nested(1_000, fun(T) -> [T] end),
    [
        ?_assertMatch(<<"aaaa", _:200/binary, _/binary>>, cut(binary:copy(~"a", 20_000))),
        ?_assertEqual(
            ~"...",
            binary:part(cut(binary:copy(~"a", 20_000)), {
                byte_size(cut(binary:copy(~"a", 20_000))), -3
            })
        ),
        ?_assertMatch(<<0, 0, _/binary>>, cut(binary:copy(<<0>>, 20_000))),
        %% Cut in the middle of a character, and bytes that are no text.
        ?_assertMatch(
            <<16#C3, _/binary>>, cut(<<"\xC3\xB6", (binary:copy(<<"\xC3\xB6">>, 20_000))/binary>>)
        ),
        ?_assertMatch(<<255, _/binary>>, cut(binary:copy(<<255>>, 20_000))),
        ?_assertMatch(<<1, _/binary>>, cut(<<(binary:copy(<<1>>, 20_000))/binary, 1:3>>)),
        ?_assertEqual(
            "...",
            lists:nthtail(
                length(cut(lists:duplicate(20_000, $a))) - 3, cut(lists:duplicate(20_000, $a))
            )
        ),
        ?_assertEqual(
            '...',
            element(tuple_size(cut(erlang:make_tuple(5_000, a))), cut(erlang:make_tuple(5_000, a)))
        ),
        ?_assertMatch(#{'...' := '...'}, cut(#{N => a || N <- lists:seq(1, 5_000)})),
        ?_assertEqual('...', last(cut(lists:duplicate(5_000, a)))),
        ?_assertEqual('...', innermost(cut(Deep))),
        ?_assertEqual('...', cut(1 bsl 200_000)),
        ?_assertEqual('...', cut(-(1 bsl 200_000))),
        ?_assertEqual('...', roadrunner_shorten:term(a_name_that_does_not_fit, 10))
    ].

cut(Term) ->
    Shown = roadrunner_shorten:term(Term),
    ?assertNotEqual(Term, Shown),
    Shown.

last([_ | Tail]) -> last(Tail);
last(End) -> End.

innermost([Term]) -> innermost(Term);
innermost(Term) -> Term.

%% What is printed with the format that Erlang has by default is about as large as
%% the size at most. `{badmatch, '...'}` is the least there is.
size_test_() ->
    Shapes = #{
        text => binary:copy(~"word ", 40_000),
        utf8 => binary:copy(<<"w\xC3\xB6rd \xE2\x9C\x93">>, 40_000),
        bytes => binary:copy(<<0, 7, 200>>, 40_000),
        chars => lists:duplicate(100_000, 200),
        numbers => lists:seq(1, 100_000),
        long_numbers => [(1 bsl 1023) + N || N <- lists:seq(1, 2_000)],
        records => [{rec, N, ~"name", undefined} || N <- lists:seq(1, 10_000)],
        maps => [#{~"a" => #{~"b" => N}} || N <- lists:seq(1, 10_000)],
        side_by_side => [nested(16, fun(T) -> #{~"a" => T} end) || _ <- lists:seq(1, 1_000)],
        long_atoms => lists:duplicate(5_000, binary_to_atom(binary:copy(~"a", 255))),
        unicode_atoms => lists:duplicate(5_000, binary_to_atom(binary:copy(<<"\xC3\xB6">>, 100))),
        floats => lists:duplicate(5_000, -1.234567890123e-101),
        references => lists:duplicate(5_000, make_ref()),
        funs => lists:duplicate(5_000, fun size_test_/0),
        long_pairs => [
            #{binary:copy(~"n", 30) => binary:copy(~"v", 30)}
         || _ <- lists:seq(1, 5_000)
        ],
        deep => nested(100_000, fun(T) -> #{~"a" => T} end),
        deep_with_more_after => nested(5_000, fun(T) -> #{~"a" => T, ~"b" => 1} end),
        deep_with_more_before => nested(5_000, fun(T) -> #{n => 1, z => T} end),
        deep_in_a_list => nested(5_000, fun(T) -> #{~"a" => [T, 1], ~"b" => 1} end),
        deep_in_a_tuple => nested(5_000, fun(T) -> {#{z => T, n => 1}, a} end),
        deep_key => nested(5_000, fun(T) -> #{T => 1, ~"b" => 1} end),
        deep_text => nested(40, fun(T) -> #{~"a" => T} end, binary:copy(~"word ", 40_000)),
        deep_bytes => nested(40, fun(T) -> #{~"a" => T} end, binary:copy(<<0>>, 40_000)),
        deep_numbers => nested(40, fun(T) -> #{~"a" => T} end, lists:seq(1, 10_000)),
        wide_in_deep => nested(18, fun(T) ->
            #{~"a" => T, ~"b" => [#{~"c" => N} || N <- lists:seq(1, 50)]}
        end)
    },
    [
        {
            lists:concat([Name, " in ", Size]),
            ?_assertEqual(
                true,
                printed(roadrunner_shorten:term({badmatch, Term}, Size)) =< max(Size * 5 div 4, 20)
            )
        }
     || Name := Term <- Shapes, Size <- [1, 1_000, 50_000, 500_000]
    ].

printed(Term) ->
    iolist_size(io_lib:format("~tp", [Term])).

no_limit_test_() ->
    Terms = [nested(1_000, fun(T) -> [T] end), binary:copy(~"a", 100_000), 1 bsl 200_000],
    Stack = [{m, f, Terms, []}],
    [
        [?_assertEqual(Term, roadrunner_shorten:term(Term, infinity)) || Term <- Terms],
        ?_assertEqual(Stack, roadrunner_shorten:stack(Stack, infinity))
    ].

stack_test_() ->
    Long = lists:duplicate(20_000, a),
    Rest = [{m, g, 0, []}],
    [
        ?_assertEqual([], roadrunner_shorten:stack([])),
        ?_assertEqual(
            [{m, f, [a, ~"b"], [{line, 1}]} | Rest],
            roadrunner_shorten:stack([{m, f, [a, ~"b"], [{line, 1}]} | Rest])
        ),
        ?_assert(small(roadrunner_shorten:stack([{m, f, [Long], [{line, 1}]} | Rest]))),
        ?_assert(
            small(roadrunner_shorten:stack([{m, f, 1, [{error_info, #{cause => Long}}]} | Rest]))
        )
    ].

%% A tenth of the size is for the stack trace.
small([{m, f, _, _}, {m, g, 0, []}] = Stack) -> printed(Stack) < 5_100.

%% However large a term is.
large_test_() ->
    Levels = lists:seq(1, 1_000_000),
    Terms =
        [
            nested(1_000_000, Around)
         || Around <- [
                fun(T) -> [T] end,
                fun(T) -> [a, T] end,
                fun(T) -> [~"a" | T] end,
                fun(T) -> {a, T} end,
                fun(T) -> #{~"a" => T} end,
                fun(T) -> #{T => a} end
            ]
        ] ++
            [
                [[~"a", null] || _ <- Levels],
                [#{~"a" => [null]} || _ <- Levels],
                Levels,
                list_to_tuple(Levels),
                #{N => N || N <- Levels},
                binary:copy(~"a", 10_000_000)
            ],
    [
        {timeout, 60, fun() ->
            {reductions, Before} = process_info(self(), reductions),
            Shown = roadrunner_shorten:term({badmatch, Term}),
            {reductions, After} = process_info(self(), reductions),
            ?assert(After - Before < 400_000),
            ?assert(printed(Shown) < 60_000)
        end}
     || Term <- Terms
    ].

nested(Levels, Around) -> nested(Levels, Around, null).

nested(Levels, Around, Term) ->
    lists:foldl(fun(_, T) -> Around(T) end, Term, lists:seq(1, Levels)).
