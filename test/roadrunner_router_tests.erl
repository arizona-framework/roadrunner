-module(roadrunner_router_tests).

-include_lib("eunit/include/eunit.hrl").

%% =============================================================================
%% compile/1 + match/3 — literal paths
%% =============================================================================

compile_empty_test() ->
    Compiled = roadrunner_router:compile([], []),
    ?assertEqual(not_found, match_no_pipeline(~"/", Compiled)).

match_root_path_test() ->
    Compiled = roadrunner_router:compile([{~"/", home_handler}], []),
    ?assertEqual({ok, home_handler, #{}, #{}}, match_no_pipeline(~"/", Compiled)).

match_literal_paths_test() ->
    Compiled = roadrunner_router:compile(
        [
            {~"/", home_handler},
            {~"/about", about_handler},
            {~"/users", users_handler}
        ],
        []
    ),
    ?assertEqual({ok, home_handler, #{}, #{}}, match_no_pipeline(~"/", Compiled)),
    ?assertEqual({ok, about_handler, #{}, #{}}, match_no_pipeline(~"/about", Compiled)),
    ?assertEqual({ok, users_handler, #{}, #{}}, match_no_pipeline(~"/users", Compiled)).

match_missing_path_returns_not_found_test() ->
    Compiled = roadrunner_router:compile([{~"/", home_handler}], []),
    ?assertEqual(not_found, match_no_pipeline(~"/nope", Compiled)).

match_is_case_sensitive_test() ->
    %% Paths are case-sensitive per RFC 3986 — `/About` is not `/about`.
    Compiled = roadrunner_router:compile([{~"/about", about_handler}], []),
    ?assertEqual(not_found, match_no_pipeline(~"/About", Compiled)).

%% =============================================================================
%% Parameterized segments
%% =============================================================================

match_single_param_test() ->
    Compiled = roadrunner_router:compile([{~"/users/:id", users_handler}], []),
    ?assertEqual(
        {ok, users_handler, #{~"id" => ~"42"}, #{}},
        match_no_pipeline(~"/users/42", Compiled)
    ).

match_multiple_params_test() ->
    Compiled = roadrunner_router:compile([{~"/users/:id/posts/:post_id", post_handler}], []),
    ?assertEqual(
        {ok, post_handler, #{~"id" => ~"42", ~"post_id" => ~"7"}, #{}},
        match_no_pipeline(~"/users/42/posts/7", Compiled)
    ).

match_too_few_segments_test() ->
    Compiled = roadrunner_router:compile([{~"/users/:id", users_handler}], []),
    ?assertEqual(not_found, match_no_pipeline(~"/users", Compiled)).

match_too_many_segments_test() ->
    Compiled = roadrunner_router:compile([{~"/users/:id", users_handler}], []),
    ?assertEqual(not_found, match_no_pipeline(~"/users/42/extra", Compiled)).

match_wrong_literal_segment_test() ->
    Compiled = roadrunner_router:compile([{~"/users/:id", users_handler}], []),
    ?assertEqual(not_found, match_no_pipeline(~"/posts/42", Compiled)).

match_first_route_wins_test() ->
    %% Earlier routes are tried first — a literal entry shadows a wildcard
    %% one written below it.
    Compiled = roadrunner_router:compile(
        [
            {~"/users/me", me_handler},
            {~"/users/:id", users_handler}
        ],
        []
    ),
    ?assertEqual(
        {ok, me_handler, #{}, #{}},
        match_no_pipeline(~"/users/me", Compiled)
    ),
    ?assertEqual(
        {ok, users_handler, #{~"id" => ~"42"}, #{}},
        match_no_pipeline(~"/users/42", Compiled)
    ).

%% =============================================================================
%% Wildcard segments (*name)
%% =============================================================================

match_wildcard_captures_remainder_test() ->
    Compiled = roadrunner_router:compile([{~"/static/*path", static_handler}], []),
    ?assertEqual(
        {ok, static_handler, #{~"path" => [~"css", ~"main.css"]}, #{}},
        match_no_pipeline(~"/static/css/main.css", Compiled)
    ).

match_wildcard_captures_single_segment_test() ->
    Compiled = roadrunner_router:compile([{~"/static/*path", static_handler}], []),
    ?assertEqual(
        {ok, static_handler, #{~"path" => [~"file.txt"]}, #{}},
        match_no_pipeline(~"/static/file.txt", Compiled)
    ).

match_wildcard_captures_empty_remainder_test() ->
    %% Pattern has prefix + wildcard; URL stops at the prefix — wildcard
    %% binds to an empty list.
    Compiled = roadrunner_router:compile([{~"/static/*path", static_handler}], []),
    ?assertEqual(
        {ok, static_handler, #{~"path" => []}, #{}},
        match_no_pipeline(~"/static", Compiled)
    ).

match_root_wildcard_test() ->
    Compiled = roadrunner_router:compile([{~"/*all", catchall_handler}], []),
    ?assertEqual(
        {ok, catchall_handler, #{~"all" => [~"a", ~"b", ~"c"]}, #{}},
        match_no_pipeline(~"/a/b/c", Compiled)
    ),
    ?assertEqual(
        {ok, catchall_handler, #{~"all" => []}, #{}},
        match_no_pipeline(~"/", Compiled)
    ).

%% =============================================================================
%% Percent-decoded captures
%% =============================================================================

every_spelling_of_a_path_matches_the_same_route_test_() ->
    %% The guarded route comes first; the wildcard below it would answer any
    %% spelling the guarded one missed. Each path is tried short and past
    %% the length the byte walk takes.
    Routes = fun(Prefix) ->
        roadrunner_router:compile(
            [
                {<<Prefix/binary, "/a+b/my%20docs/*rest">>, guarded, undefined},
                {<<Prefix/binary, "/*rest">>, open, undefined}
            ],
            []
        )
    end,
    Long = <<"/", (binary:copy(~"x", 40))/binary>>,
    [
        ?_assertMatch(
            {ok, guarded, #{~"rest" := [~"f.txt"]}, _},
            match_no_pipeline(<<Prefix/binary, Path/binary>>, Routes(Prefix))
        )
     || Prefix <- [~"", Long],
        Path <- [
            ~"/a+b/my%20docs/f.txt",
            ~"/a%2Bb/my%20docs/f.txt",
            ~"/a%2bb/m%79%20docs/f.txt",
            ~"//a+b/./my%20docs/f.txt",
            ~"/./a+b//my%20docs/%2e/f.txt/.",
            ~"/a+b/my%20docs/f%2Etxt/%2E"
        ]
    ].

a_route_may_spell_its_literals_either_way_test_() ->
    [
        ?_assertMatch(
            {ok, h, #{}, _},
            match_no_pipeline(~"/my%20docs", roadrunner_router:compile([{Path, h, undefined}], []))
        )
     || Path <- [~"/my docs", ~"/my%20docs", ~"/./m%79%20docs", ~"/%2E/my docs"]
    ].

dots_in_a_segment_are_kept_test() ->
    Compiled = roadrunner_router:compile([{~"/*rest", h, undefined}], []),
    ?assertMatch(
        {ok, h, #{~"rest" := [~".well-known", ~"a.", ~"..", ~"...", ~"b.c"]}, _},
        match_no_pipeline(~"/.well-known/a./../.../b.c", Compiled)
    ),
    ?assertMatch({ok, h, #{~"rest" := []}, _}, match_no_pipeline(~"/.", Compiled)).

an_escaped_marker_is_a_literal_test() ->
    %% `%3A` is a `:` in the path, not the start of a parameter.
    Compiled = roadrunner_router:compile([{~"/%3Aid", h, undefined}], []),
    ?assertMatch({ok, h, #{}, _}, match_no_pipeline(~"/:id", Compiled)),
    ?assertEqual(not_found, match_no_pipeline(~"/42", Compiled)).

match_param_is_percent_decoded_test() ->
    Compiled = roadrunner_router:compile([{~"/users/:name", users_handler}], []),
    ?assertEqual(
        {ok, users_handler, #{~"name" => <<"café"/utf8>>}, #{}},
        match_no_pipeline(~"/users/caf%C3%A9", Compiled)
    ).

match_param_decodes_encoded_slash_within_segment_test() ->
    %% `%2F` is not a raw `/`, so the router does not split on it — it stays one
    %% captured segment that decodes to a literal `/` in the value.
    Compiled = roadrunner_router:compile([{~"/files/:name", files_handler}], []),
    ?assertEqual(
        {ok, files_handler, #{~"name" => ~"a/b"}, #{}},
        match_no_pipeline(~"/files/a%2Fb", Compiled)
    ).

match_param_malformed_escape_kept_raw_test() ->
    %% A bad %-escape (non-hex) is left as the raw segment rather than failing
    %% the match on attacker-controllable input.
    Compiled = roadrunner_router:compile([{~"/users/:name", users_handler}], []),
    ?assertEqual(
        {ok, users_handler, #{~"name" => ~"a%ZZ"}, #{}},
        match_no_pipeline(~"/users/a%ZZ", Compiled)
    ).

match_param_literal_plus_preserved_test() ->
    %% No `+` -> space: that is a query-string convention. A `+` in a path
    %% segment is literal data.
    Compiled = roadrunner_router:compile([{~"/tags/:tag", tags_handler}], []),
    ?assertEqual(
        {ok, tags_handler, #{~"tag" => ~"a+b"}, #{}},
        match_no_pipeline(~"/tags/a+b", Compiled)
    ).

match_wildcard_segments_are_percent_decoded_test() ->
    %% Each captured wildcard segment decodes independently; an encoded slash
    %% stays within its segment (the split already happened on raw `/`).
    Compiled = roadrunner_router:compile([{~"/static/*path", static_handler}], []),
    ?assertEqual(
        {ok, static_handler, #{~"path" => [<<"café"/utf8>>, ~"a/b"]}, #{}},
        match_no_pipeline(~"/static/caf%C3%A9/a%2Fb", Compiled)
    ).

match_route_with_state_test() ->
    %% 3-tuple route attaches per-handler state. State is baked into
    %% the pipeline closure (verified behaviorally by
    %% `compile_bakes_state_into_pipeline_test`); the structural test
    %% here just confirms the route resolves to the right handler +
    %% bindings.
    Compiled = roadrunner_router:compile(
        [
            {~"/static/*path", static_handler, #{dir => ~"/var/www"}}
        ],
        []
    ),
    ?assertEqual(
        {ok, static_handler, #{~"path" => [~"a.css"]}, #{}},
        match_no_pipeline(~"/static/a.css", Compiled)
    ).

match_two_tuple_route_returns_empty_cfg_test() ->
    %% 2-tuple shorthand: empty route cfg map.
    Compiled = roadrunner_router:compile([{~"/", home_handler}], []),
    ?assertEqual(
        {ok, home_handler, #{}, #{}},
        match_no_pipeline(~"/", Compiled)
    ).

match_two_tuple_with_params_test() ->
    Compiled = roadrunner_router:compile([{~"/users/:id", users_handler}], []),
    ?assertEqual(
        {ok, users_handler, #{~"id" => ~"42"}, #{}},
        match_no_pipeline(~"/users/42", Compiled)
    ).

match_mixed_two_and_three_tuple_routes_test() ->
    Compiled = roadrunner_router:compile(
        [
            {~"/", home_handler},
            {~"/static/*path", static_handler, #{dir => ~"/var/www"}}
        ],
        []
    ),
    ?assertEqual(
        {ok, home_handler, #{}, #{}},
        match_no_pipeline(~"/", Compiled)
    ),
    ?assertEqual(
        {ok, static_handler, #{~"path" => [~"a.css"]}, #{}},
        match_no_pipeline(~"/static/a.css", Compiled)
    ).

%% =============================================================================
%% Map-form route entries
%% =============================================================================

match_map_route_minimum_test() ->
    %% `#{path, handler}` — no state, no middlewares; cfg map is empty.
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/", handler => home_handler}
        ],
        []
    ),
    ?assertEqual(
        {ok, home_handler, #{}, #{}},
        match_no_pipeline(~"/", Compiled)
    ).

match_map_route_with_state_test() ->
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/users/:id", handler => users_handler, state => #{role => admin}}
        ],
        []
    ),
    ?assertEqual(
        {ok, users_handler, #{~"id" => ~"42"}, #{}},
        match_no_pipeline(~"/users/42", Compiled)
    ).

match_map_route_with_middlewares_test() ->
    %% Map-form route with middlewares: cfg carries `pipeline` post-compile;
    %% the per-route mws are baked into it. Behavior (mws actually fire) is
    %% covered end-to-end in `roadrunner_middleware_tests`.
    Compiled = roadrunner_router:compile(
        [
            #{
                path => ~"/admin/*p",
                handler => admin_handler,
                middlewares => [roadrunner_test_middlewares, roadrunner_test_init_middleware]
            }
        ],
        []
    ),
    ?assertEqual(
        {ok, admin_handler, #{~"p" => [~"x"]}, #{}},
        match_no_pipeline(~"/admin/x", Compiled)
    ).

match_map_route_with_state_and_middlewares_test() ->
    Compiled = roadrunner_router:compile(
        [
            #{
                path => ~"/api/:resource",
                handler => api_handler,
                state => #{db => primary},
                middlewares => [roadrunner_test_middlewares]
            }
        ],
        []
    ),
    ?assertEqual(
        {ok, api_handler, #{~"resource" => ~"users"}, #{}},
        match_no_pipeline(~"/api/users", Compiled)
    ).

match_mixed_tuple_and_map_routes_test() ->
    %% Tuple and map entries coexist; each carries its own cfg.
    Compiled = roadrunner_router:compile(
        [
            {~"/", home_handler},
            {~"/about", about_handler, ~"hello"},
            #{
                path => ~"/api/*p",
                handler => api_handler,
                middlewares => [roadrunner_test_middlewares]
            }
        ],
        []
    ),
    ?assertEqual(
        {ok, home_handler, #{}, #{}},
        match_no_pipeline(~"/", Compiled)
    ),
    ?assertEqual(
        {ok, about_handler, #{}, #{}},
        match_no_pipeline(~"/about", Compiled)
    ),
    ?assertEqual(
        {ok, api_handler, #{~"p" => [~"users"]}, #{}},
        match_no_pipeline(~"/api/users", Compiled)
    ).

compile_rejects_wildcard_followed_by_a_literal_test() ->
    %% A segment after the wildcard is never reached by the match clauses, so
    %% the route could only ever be dead weight in the table.
    ?assertError(
        {invalid_route_path, ~"/foo/*rest/bar", wildcard_not_last},
        roadrunner_router:compile(
            [
                {~"/foo/*rest/bar", weird_handler},
                {~"/foo/*rest", normal_handler}
            ],
            []
        )
    ).

%% =============================================================================
%% Adversarial path edge cases.
%% =============================================================================

match_double_slash_collapses_to_single_test() ->
    %% Lenient: `path_segments/1` uses `trim_all` so `//` is the same as
    %% `/`. Probably what most apps expect; document via assertion.
    Compiled = roadrunner_router:compile([{~"/users/:id", users_handler}], []),
    ?assertEqual(
        {ok, users_handler, #{~"id" => ~"42"}, #{}},
        match_no_pipeline(~"/users//42", Compiled)
    ).

match_short_and_long_paths_split_alike_test() ->
    %% Paths up to 32 bytes are split by a byte walk, longer ones by
    %% `binary:split/3`; both drop the empty segments of `//` and a trailing
    %% `/` the same way, on either side of the boundary.
    Compiled = roadrunner_router:compile([{~"/a/:b/c/:d", h}], []),
    X = binary:copy(~"x", 9),
    Y = binary:copy(~"y", 9),
    Short = <<"//a/", X/binary, "//c/", Y/binary, "/">>,
    Exact = <<"//a/", X/binary, "//c/", Y/binary, "//////">>,
    Long = <<Exact/binary, "/">>,
    ?assertEqual({27, 32, 33}, {byte_size(Short), byte_size(Exact), byte_size(Long)}),
    [
        ?assertEqual({ok, h, #{~"b" => X, ~"d" => Y}, #{}}, match_no_pipeline(P, Compiled))
     || P <- [Short, Exact, Long]
    ].

match_trailing_slash_treated_as_no_slash_test() ->
    Compiled = roadrunner_router:compile([{~"/about", about_handler}], []),
    ?assertEqual(
        {ok, about_handler, #{}, #{}},
        match_no_pipeline(~"/about/", Compiled)
    ).

match_empty_path_matches_root_route_test() ->
    %% `<<>>` and `<<"/">>` both produce zero segments — equivalent.
    Compiled = roadrunner_router:compile([{~"/", home_handler}], []),
    ?assertEqual({ok, home_handler, #{}, #{}}, match_no_pipeline(~"", Compiled)).

match_param_captures_percent_encoded_segment_test() ->
    %% The router percent-decodes captured segments, so `%20` becomes a space
    %% (consistent with query params).
    Compiled = roadrunner_router:compile([{~"/users/:id", users_handler}], []),
    ?assertEqual(
        {ok, users_handler, #{~"id" => ~"joe bob"}, #{}},
        match_no_pipeline(~"/users/joe%20bob", Compiled)
    ).

match_param_with_special_chars_in_segment_test() ->
    %% A segment containing `:`, `*`, `.` etc. is just bytes — no special
    %% meaning at match time (only the pattern's leading char matters).
    Compiled = roadrunner_router:compile([{~"/users/:id", users_handler}], []),
    ?assertEqual(
        {ok, users_handler, #{~"id" => ~":star*dot."}, #{}},
        match_no_pipeline(~"/users/:star*dot.", Compiled)
    ).

match_route_path_with_only_slashes_test() ->
    %% Pattern of all slashes compiles to an empty segment list — only
    %% empty paths match.
    Compiled = roadrunner_router:compile([{~"////", root_handler}], []),
    ?assertEqual(
        {ok, root_handler, #{}, #{}},
        match_no_pipeline(~"/", Compiled)
    ),
    ?assertEqual(
        not_found,
        match_no_pipeline(~"/anything", Compiled)
    ).

%% =============================================================================
%% Adversarial / corner cases — document observable behavior so regressions
%% are caught at the router boundary instead of leaking into handlers.
%% =============================================================================

match_empty_param_name_binds_under_empty_binary_test() ->
    %% `/:` parses as `{param, <<>>}`. The capture goes under the empty
    %% binary key — surprising but harmless; documenting the behavior so a
    %% future "reject empty param name" change is a deliberate decision,
    %% not a silent break.
    Compiled = roadrunner_router:compile([{~"/:", h}], []),
    ?assertEqual(
        {ok, h, #{<<>> => ~"foo"}, #{}},
        match_no_pipeline(~"/foo", Compiled)
    ).

match_empty_wildcard_name_binds_remainder_under_empty_binary_test() ->
    %% Same shape for `/*` — captures the tail as a list under `<<>>`.
    Compiled = roadrunner_router:compile([{~"/*", h}], []),
    ?assertEqual(
        {ok, h, #{<<>> => [~"a", ~"b", ~"c"]}, #{}},
        match_no_pipeline(~"/a/b/c", Compiled)
    ).

match_duplicate_param_names_keep_last_binding_test() ->
    %% A pattern repeats the same `:x` — bindings is a map, so the
    %% second value silently overwrites the first. Footgun; locking
    %% in the behavior so we don't accidentally start raising.
    Compiled = roadrunner_router:compile([{~"/:x/:x", h}], []),
    ?assertEqual(
        {ok, h, #{~"x" => ~"second"}, #{}},
        match_no_pipeline(~"/first/second", Compiled)
    ).

compile_rejects_multiple_wildcards_test() ->
    %% The wildcard match clause requires the wildcard segment to be last, so
    %% the second `*b` could only ever be read as a literal sitting after a
    %% wildcard. Rejected rather than registered as a route that never matches;
    %% allowing nested wildcards later stays a deliberate change.
    ?assertError(
        {invalid_route_path, ~"/*a/*b", wildcard_not_last},
        roadrunner_router:compile([{~"/*a/*b", h}], [])
    ).

compile_rejects_root_wildcard_followed_by_a_literal_test() ->
    %% Same constraint from the root: anything declared after a wildcard
    %% segment is unreachable.
    ?assertError(
        {invalid_route_path, ~"/*tail/post", wildcard_not_last},
        roadrunner_router:compile([{~"/*tail/post", h}], [])
    ).

match_nul_byte_in_segment_is_captured_raw_test() ->
    %% NUL is just a byte to the router — the request-line parser
    %% rejects NUL upstream so a real wire request can't reach here
    %% with a NUL, but a caller invoking `match/3` directly with a
    %% poisoned binary gets it back verbatim. Documented as caller's
    %% responsibility to validate.
    Compiled = roadrunner_router:compile([{~"/admin/:p", h}], []),
    ?assertEqual(
        {ok, h, #{~"p" => <<"sec", 0, "ret">>}, #{}},
        match_no_pipeline(<<"/admin/sec", 0, "ret">>, Compiled)
    ).

match_path_without_leading_slash_resolves_same_as_with_test() ->
    %% `binary:split(_, ~"/", [global, trim_all])` strips empty leading
    %% segments, so `~"users/joe"` and `~"/users/joe"` both produce
    %% `[~"users", ~"joe"]` and match identically.
    Compiled = roadrunner_router:compile([{~"/users/:id", h}], []),
    Expected = {ok, h, #{~"id" => ~"joe"}, #{}},
    ?assertEqual(Expected, match_no_pipeline(~"/users/joe", Compiled)),
    ?assertEqual(Expected, match_no_pipeline(~"users/joe", Compiled)).

%% =============================================================================
%% Pipeline shape + state injection (the post-compile 4th element is the
%% pre-composed `next()` fun; state on 3-tuple / map-with-state routes is
%% injected onto the req before the chain runs)
%% =============================================================================

compile_returns_callable_pipeline_test() ->
    %% Every compiled route, regardless of shape, ends with a 1-arity
    %% fun in the 4th element of `match/3`'s return. Behavior is
    %% covered by `roadrunner_middleware_tests`.
    Compiled = roadrunner_router:compile(
        [
            {~"/", h},
            {~"/x", h, undefined},
            #{path => ~"/y", handler => h, middlewares => [roadrunner_test_middlewares]}
        ],
        []
    ),
    [
        ?assert(is_function(P, 1))
     || Path <- [~"/", ~"/x", ~"/y"],
        {ok, _, _, P, _} <- [roadrunner_router:match(~"GET", Path, Compiled)]
    ].

compile_bakes_state_into_pipeline_test() ->
    %% State attached at compile time is injected onto the req by the
    %% pipeline's outermost closure, so middlewares + handler see it.
    %% The fixture handler echoes `roadrunner_req:state(Req)` as the
    %% response body.
    Compiled = roadrunner_router:compile(
        [{~"/", roadrunner_state_echo_handler, #{my => state}}], []
    ),
    {ok, _, _, Pipeline, _State} = roadrunner_router:match(~"GET", ~"/", Compiled),
    {{200, _, Body}, _} = Pipeline(empty_req()),
    ?assertEqual(#{my => state}, binary_to_term(Body)).

match_exposes_state_as_5th_element_test() ->
    %% State is also surfaced statically as the 5th element so callers
    %% that need to introspect a route can read it without running
    %% the pipeline.
    Compiled = roadrunner_router:compile(
        [
            {~"/none", h},
            {~"/legacy", h, undefined},
            {~"/three", h, #{role => admin}},
            #{path => ~"/map_no_state", handler => h},
            #{path => ~"/map_with_state", handler => h, state => keep_me}
        ],
        []
    ),
    [
        ?assertEqual(Expected, element(5, roadrunner_router:match(~"GET", P, Compiled)))
     || {P, Expected} <- [
            {~"/none", undefined},
            {~"/legacy", undefined},
            {~"/three", #{role => admin}},
            {~"/map_no_state", undefined},
            {~"/map_with_state", keep_me}
        ]
    ].

%% =============================================================================
%% Method-aware routing (map-form `methods` allowlist)
%% =============================================================================

match_method_in_allowlist_test() ->
    Compiled = roadrunner_router:compile(
        [#{path => ~"/account", handler => acct_handler, methods => [~"POST"]}], []
    ),
    ?assertEqual(
        {ok, acct_handler, #{}, #{}},
        match_no_pipeline(~"POST", ~"/account", Compiled)
    ).

match_method_not_in_allowlist_returns_405_test() ->
    Compiled = roadrunner_router:compile(
        [#{path => ~"/account", handler => acct_handler, methods => [~"POST"]}], []
    ),
    ?assertEqual(
        {method_not_allowed, [~"POST"]},
        roadrunner_router:match(~"GET", ~"/account", Compiled)
    ).

match_no_methods_key_answers_every_method_test() ->
    %% A route with no `methods` allowlist accepts any verb.
    Compiled = roadrunner_router:compile(
        [#{path => ~"/any", handler => any_handler}], []
    ),
    [
        ?assertEqual(
            {ok, any_handler, #{}, #{}},
            match_no_pipeline(M, ~"/any", Compiled)
        )
     || M <- [~"GET", ~"POST", ~"DELETE", ~"PROPFIND"]
    ].

match_same_path_dispatches_on_method_test() ->
    %% Two routes share a path with disjoint methods — the verb selects
    %% the handler (REST-style dispatch).
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/users", handler => users_index, methods => [~"GET"]},
            #{path => ~"/users", handler => users_create, methods => [~"POST"]}
        ],
        []
    ),
    ?assertEqual(
        {ok, users_index, #{}, #{}},
        match_no_pipeline(~"GET", ~"/users", Compiled)
    ),
    ?assertEqual(
        {ok, users_create, #{}, #{}},
        match_no_pipeline(~"POST", ~"/users", Compiled)
    ).

match_405_allow_unions_same_path_methods_test() ->
    %% A method matching neither same-path route yields a 405 whose Allow
    %% set is the sorted, de-duplicated union — sorted regardless of the
    %% order the methods were declared in (here `HEAD` before `GET`).
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/users", handler => users_index, methods => [~"HEAD", ~"GET"]},
            #{path => ~"/users", handler => users_create, methods => [~"GET", ~"POST"]}
        ],
        []
    ),
    ?assertEqual(
        {method_not_allowed, [~"GET", ~"HEAD", ~"POST"]},
        roadrunner_router:match(~"DELETE", ~"/users", Compiled)
    ).

match_method_mismatch_with_no_path_match_is_not_found_test() ->
    %% A disallowed method only yields 405 when some path matched; an
    %% unknown path is still a 404, not a 405.
    Compiled = roadrunner_router:compile(
        [#{path => ~"/account", handler => acct_handler, methods => [~"POST"]}], []
    ),
    ?assertEqual(not_found, roadrunner_router:match(~"GET", ~"/nope", Compiled)).

match_options_star_is_answered_by_the_router_test() ->
    %% `OPTIONS *` is about the server, not a resource: it never reaches a
    %% route, not even a root param or wildcard one that would match `*`,
    %% and resolves to the router's own 200 with an empty body.
    Compiled = roadrunner_router:compile(
        [{~"/:id", id_handler}, {~"/*path", rest_handler}], []
    ),
    {ok, roadrunner_router, #{}, Pipeline, undefined} =
        roadrunner_router:match(~"OPTIONS", ~"*", Compiled),
    Req = #{method => ~"OPTIONS", path => ~"*"},
    ?assertEqual({{200, [], ~""}, Req}, Pipeline(Req)),
    %% Matched as a path with any other method, which no request parser
    %% lets through, `*` is one segment like any other.
    ?assertEqual(
        {ok, id_handler, #{~"id" => ~"*"}, #{}},
        match_no_pipeline(~"GET", ~"*", Compiled)
    ).

match_path_without_leading_slash_test() ->
    %% A path given without its leading `/` matches as if it had one.
    Compiled = roadrunner_router:compile([{~"/users/:id", user_handler}], []),
    ?assertEqual(
        {ok, user_handler, #{~"id" => ~"7"}, #{}},
        match_no_pipeline(~"GET", ~"users/7", Compiled)
    ).

compile_rejects_empty_methods_list_test() ->
    %% An empty `methods` (a route that answers nothing) is a config error.
    ?assertError(
        {invalid_route_methods, []},
        roadrunner_router:compile([#{path => ~"/x", handler => h, methods => []}], [])
    ).

compile_rejects_non_binary_methods_test() ->
    %% Atom methods would never match the binary wire method — raise loudly.
    ?assertError(
        {invalid_route_methods, [get, post]},
        roadrunner_router:compile([#{path => ~"/x", handler => h, methods => [get, post]}], [])
    ).

compile_rejects_invalid_max_content_length_test_() ->
    %% A route's body cap is a byte count, like the listener's.
    [
        ?_assertError(
            {invalid_route_max_content_length, Bad},
            roadrunner_router:compile(
                [#{path => ~"/x", handler => h, max_content_length => Bad}], []
            )
        )
     || Bad <- [-1, 1.5, ~"10", unlimited]
    ].

%% `infinity` sets no cap on a body the handler reads as it arrives; one
%% the listener reads whole first keeps the listener's cap.
infinity_max_content_length_needs_manual_buffering_test() ->
    Routes = [#{path => ~"/x", handler => ?MODULE, max_content_length => infinity}],
    ?assertMatch(
        {ok, ?MODULE, _, _, _, infinity},
        roadrunner_router:resolve(~"POST", ~"/x", roadrunner_router:compile(Routes, [], manual))
    ),
    ?assertMatch(
        {ok, ?MODULE, _, _, _, undefined},
        roadrunner_router:resolve(~"POST", ~"/x", roadrunner_router:compile(Routes, [], auto))
    ),
    ?assertMatch(
        {ok, ?MODULE, _, _, _, undefined},
        roadrunner_router:resolve(~"POST", ~"/x", roadrunner_router:compile(Routes, []))
    ),
    ?assertEqual(ok, roadrunner_router:validate(Routes)).

compile_rejects_invalid_rate_limit_test_() ->
    %% A map of positive integers with `rate` set, and no other keys.
    [
        ?_assertError(
            {invalid_route_rate_limit, Bad},
            roadrunner_router:compile([#{path => ~"/x", handler => h, rate_limit => Bad}], [])
        )
     || Bad <- [
            5,
            #{},
            #{period => 1},
            #{rate => 0},
            #{rate => 1, period => -1},
            #{rate => 1, burst => 1.5},
            #{rate => 1, idle_ttl => 1000}
        ]
    ].

rate_limit_is_a_pipeline_stage_test() ->
    %% A route's `rate_limit` is not among the limits the connection reads: it
    %% leads the route's own middlewares, after the listener's, so a refusal is
    %% decorated by the listener's middlewares and never reaches the route's.
    {ok, _} = roadrunner_test_event_handler:start(),
    Table = ets:new(router_rl, [public]),
    persistent_term:put(
        {roadrunner_route_rate_limit, router_rl}, {Table, atomics:new(1, []), false}
    ),
    Tag = fun(Name) ->
        fun(Req, Next, _State) ->
            {{Status, Headers, Body}, Req2} = Next(Req),
            {{Status, [{Name, ~"1"} | Headers], Body}, Req2}
        end
    end,
    Compiled = roadrunner_router:compile(
        [
            #{
                path => ~"/login",
                handler => roadrunner_client_ip_handler,
                methods => [~"POST", ~"GET"],
                middlewares => [Tag(~"x-route")],
                rate_limit => #{rate => 1, period => 60}
            },
            #{
                path => ~"/upload",
                handler => roadrunner_client_ip_handler,
                max_content_length => 64,
                rate_limit => #{rate => 1}
            }
        ],
        [Tag(~"x-listener")]
    ),
    Req = #{listener_name => router_rl, peer => {{127, 0, 0, 1}, 5000}},
    try
        {ok, _, _, Pipeline, _, undefined} = roadrunner_router:resolve(~"GET", ~"/login", Compiled),
        ?assertMatch(
            {ok, _, _, _, _, 64},
            roadrunner_router:resolve(~"POST", ~"/upload", Compiled)
        ),
        {{200, Served, _}, _} = Pipeline(Req),
        ?assertEqual({~"x-route", ~"1"}, lists:keyfind(~"x-route", 1, Served)),
        {{429, Refused, ~""}, _} = Pipeline(Req),
        ?assertEqual({~"retry-after", ~"60"}, lists:keyfind(~"retry-after", 1, Refused)),
        ?assertEqual({~"x-listener", ~"1"}, lists:keyfind(~"x-listener", 1, Refused)),
        ?assertEqual(false, lists:keyfind(~"x-route", 1, Refused)),
        %% The bucket key: the route's path, its methods in one order, and its
        %% bucket terms (rate, capacity, cost).
        ?assertMatch(
            [{{{~"/login", [~"GET", ~"POST"], {1, 60000, 60000}}, {127, 0, 0, 1}}, _, _}],
            ets:tab2list(Table)
        )
    after
        persistent_term:erase({roadrunner_route_rate_limit, router_rl})
    end.

compile_rejects_invalid_max_concurrent_requests_test_() ->
    %% A positive integer up to 2^31-1.
    [
        ?_assertError(
            {invalid_route_max_concurrent_requests, Bad},
            roadrunner_router:compile(
                [#{path => ~"/x", handler => h, max_concurrent_requests => Bad}], []
            )
        )
     || Bad <- [0, -1, 1.5, infinity, 16#80000000]
    ].

compile_rejects_invalid_route_overload_mode_test_() ->
    %% Shed or queue, with only the keys each documents, in range; no
    %% `refuse` for a route.
    [
        ?_assertError(
            {invalid_route_overload_mode, Bad},
            roadrunner_router:compile(
                [
                    #{
                        path => ~"/x",
                        handler => h,
                        max_concurrent_requests => 4,
                        overload_mode => Bad
                    }
                ],
                []
            )
        )
     || Bad <- [
            refuse,
            shed,
            {shed, []},
            {shed, #{retry_after => 0}},
            {shed, #{retry_after => 16#80000000}},
            {shed, #{retry_after => 1, max_queued => 1}},
            {queue, []},
            {queue, #{max_queued => 0}},
            {queue, #{max_queued => 16#80000000}},
            {queue, #{timeout => 0}},
            {queue, #{timeout => 16#100000000}},
            {queue, #{timeout => 10, retry_after => 1}},
            {refuse, #{}}
        ]
    ].

overload_mode_needs_max_concurrent_requests_test() ->
    Mode = {queue, #{}},
    ?assertEqual(
        {error, {invalid_route_overload_mode, {Mode, requires_max_concurrent_requests}}},
        roadrunner_router:validate([#{path => ~"/x", handler => h, overload_mode => Mode}])
    ).

ceilings_fill_in_the_defaults_test() ->
    %% In table order, keyed by path and sorted methods, shed by default
    %% with `Retry-After: 1`, and a queue as deep as its ceiling unless set.
    %% A queue's `timeout` stays unset: the listener fills it.
    Routes = [
        {~"/plain", h},
        #{path => ~"/a", handler => h, max_concurrent_requests => 2},
        #{
            path => ~"/b",
            handler => h,
            methods => [~"POST", ~"GET"],
            max_concurrent_requests => 3,
            overload_mode => {shed, #{retry_after => 9}}
        },
        #{
            path => ~"/c",
            handler => h,
            max_concurrent_requests => 4,
            overload_mode => {queue, #{}}
        },
        #{
            path => ~"/d",
            handler => h,
            max_concurrent_requests => 5,
            overload_mode => {queue, #{max_queued => 1, timeout => 50}}
        }
    ],
    ?assertEqual(ok, roadrunner_router:validate(Routes)),
    ?assertEqual(
        [
            {{~"/a", undefined}, 2, {shed, #{retry_after => 1}}},
            {{~"/b", [~"GET", ~"POST"]}, 3, {shed, #{retry_after => 9}}},
            {{~"/c", undefined}, 4, {queue, #{max_queued => 4}}},
            {{~"/d", undefined}, 5, {queue, #{max_queued => 1, timeout => 50}}}
        ],
        roadrunner_router:ceilings(Routes)
    ).

ceiling_needs_a_listener_count_test() ->
    %% Compiled outside a listener, a ceiling has nothing counting it: the
    %% route carries its body cap alone.
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/a", handler => ?MODULE, max_concurrent_requests => 1},
            #{
                path => ~"/b",
                handler => ?MODULE,
                max_concurrent_requests => 1,
                max_content_length => 9
            }
        ],
        []
    ),
    ?assertEqual(undefined, limits(~"/a", Compiled)),
    ?assertEqual(9, limits(~"/b", Compiled)).

validate_reports_a_bad_rate_limit_test() ->
    ?assertEqual(
        {error, {invalid_route_rate_limit, #{rate => 0}}},
        roadrunner_router:validate([#{path => ~"/x", handler => h, rate_limit => #{rate => 0}}])
    ).

resolve_carries_the_route_limits_test() ->
    %% `resolve/3` is `match/3` plus the matched route's limits: what it sets,
    %% or `undefined` for every route form that sets none.
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/upload", handler => ?MODULE, max_content_length => 0},
            #{path => ~"/map", handler => ?MODULE},
            {~"/pair", ?MODULE},
            {~"/triple", ?MODULE, st}
        ],
        []
    ),
    ?assertMatch(
        {ok, ?MODULE, #{}, _, _, 0},
        roadrunner_router:resolve(~"POST", ~"/upload", Compiled)
    ),
    ?assertMatch(
        {ok, ?MODULE, #{}, _, _, undefined}, roadrunner_router:resolve(~"GET", ~"/map", Compiled)
    ),
    ?assertMatch(
        {ok, ?MODULE, #{}, _, _, undefined}, roadrunner_router:resolve(~"GET", ~"/pair", Compiled)
    ),
    ?assertMatch(
        {ok, ?MODULE, #{}, _, st, undefined},
        roadrunner_router:resolve(~"GET", ~"/triple", Compiled)
    ),
    ?assertEqual(not_found, roadrunner_router:resolve(~"GET", ~"/none", Compiled)),
    %% `match/3` keeps its shape: no limits.
    ?assertMatch({ok, ?MODULE, #{}, _, _}, roadrunner_router:match(~"POST", ~"/upload", Compiled)).

compile_rejects_a_fresh_process_that_is_no_boolean_test_() ->
    [
        ?_assertError(
            {invalid_route_fresh_process, Bad},
            roadrunner_router:compile(
                [#{path => ~"/x", handler => ?MODULE, fresh_process => Bad}], []
            )
        )
     || Bad <- [undefined, yes, 1, ~"true"]
    ].

resolve_says_whose_handler_gets_a_new_process_test() ->
    Loops = roadrunner_waiting_handler,
    Compiled = roadrunner_router:compile(
        [
            {~"/loop", Loops},
            {~"/loop_with_state", Loops, st},
            #{path => ~"/loop_capped", handler => Loops, max_content_length => 9},
            #{path => ~"/loop_in_the_same", handler => Loops, fresh_process => false},
            #{path => ~"/stream", handler => ?MODULE, fresh_process => true},
            #{
                path => ~"/in_the_same",
                handler => ?MODULE,
                fresh_process => false,
                max_content_length => 9
            },
            {~"/not_there_yet", roadrunner_no_such_handler}
        ],
        []
    ),
    [
        ?assertEqual({Path, Limits}, {Path, limits(Path, Compiled)})
     || {Path, Limits} <- [
            {~"/loop", {undefined, undefined, fresh_process}},
            {~"/loop_with_state", {undefined, undefined, fresh_process}},
            {~"/loop_capped", {9, undefined, fresh_process}},
            {~"/loop_in_the_same", undefined},
            {~"/stream", {undefined, undefined, fresh_process}},
            {~"/in_the_same", 9},
            %% It might export `handle_info/3` once it is.
            {~"/not_there_yet", {undefined, undefined, fresh_process}}
        ]
    ],
    ?assertEqual([], roadrunner_router:compiled_ceilings(Compiled)).

a_new_process_stands_beside_the_ceiling_test() ->
    Compiled = roadrunner_router:compile(
        [
            #{
                path => ~"/loop",
                handler => roadrunner_waiting_handler,
                max_concurrent_requests => 2
            },
            #{
                path => ~"/stream",
                handler => ?MODULE,
                fresh_process => true,
                max_concurrent_requests => 2,
                max_content_length => 9
            },
            #{path => ~"/plain", handler => ?MODULE, max_concurrent_requests => 2},
            #{
                path => ~"/in_the_same",
                handler => roadrunner_waiting_handler,
                fresh_process => false,
                max_concurrent_requests => 2
            }
        ],
        [],
        auto,
        #{
            {Path, undefined} => Path
         || Path <- [~"/loop", ~"/stream", ~"/plain", ~"/in_the_same"]
        }
    ),
    ?assertEqual({undefined, ~"/loop", fresh_process}, limits(~"/loop", Compiled)),
    ?assertEqual({9, ~"/stream", fresh_process}, limits(~"/stream", Compiled)),
    ?assertEqual({undefined, ~"/plain"}, limits(~"/plain", Compiled)),
    ?assertEqual({undefined, ~"/in_the_same"}, limits(~"/in_the_same", Compiled)),
    ?assertEqual(
        [~"/loop", ~"/stream", ~"/plain", ~"/in_the_same"],
        roadrunner_router:compiled_ceilings(Compiled)
    ).

limits(Path, Compiled) ->
    {ok, _Handler, _Bindings, _Pipeline, _State, Limits} =
        roadrunner_router:resolve(~"GET", Path, Compiled),
    Limits.

compile_rejects_method_specific_route_below_an_all_methods_one_test() ->
    %% An all-methods route short-circuits every method on its path, so a later
    %% same-path method-specific route never gets a request.
    ?assertError(
        {unreachable_route, 2, ~"/x", [{1, ~"/x"}]},
        roadrunner_router:compile(
            [
                #{path => ~"/x", handler => catch_all},
                #{path => ~"/x", handler => only_post, methods => [~"POST"]}
            ],
            []
        )
    ).

%% =============================================================================
%% Route reachability — compile/2 rejects a route the entries above it already
%% answer in full, so a mis-ordered table fails at boot instead of 404-ing.
%% =============================================================================

compile_rejects_duplicate_path_test() ->
    ?assertError(
        {unreachable_route, 2, ~"/a", [{1, ~"/a"}]},
        roadrunner_router:compile([{~"/a", first_handler}, {~"/a", second_handler}], [])
    ).

compile_rejects_duplicate_root_path_test() ->
    %% Both compile to an empty segment list, so the walk bottoms out on two
    %% empty patterns and still reports the shadow.
    ?assertError(
        {unreachable_route, 2, ~"////", [{1, ~"/"}]},
        roadrunner_router:compile([{~"/", home_handler}, {~"////", root_handler}], [])
    ).

compile_rejects_route_swallowed_by_an_earlier_wildcard_test() ->
    %% The wildcard is often generated rather than typed (a framework expanding
    %% an asset route to `<Path>/*path`), so someone reordering two lines gets
    %% no visual cue that the one above carries a catch-all.
    ?assertError(
        {unreachable_route, 2, ~"/static/assets/*path", [{1, ~"/static/*path"}]},
        roadrunner_router:compile(
            [
                {~"/static/*path", site_handler},
                {~"/static/assets/*path", assets_handler}
            ],
            []
        )
    ).

compile_rejects_route_shadowed_by_a_non_adjacent_earlier_route_test() ->
    %% The shadower is two lines up with an unrelated route between them, and
    %% carries state, so the reported positions have to come from the table
    %% rather than from adjacency.
    ?assertError(
        {unreachable_route, 3, ~"/a", [{1, ~"/a"}]},
        roadrunner_router:compile(
            [
                {~"/a", first_handler, #{tier => primary}},
                {~"/b", second_handler},
                {~"/a", third_handler}
            ],
            []
        )
    ).

compile_rejects_trailing_slash_duplicate_test() ->
    %% `/a` and `/a/` compile to the same segment list, so the second is a
    %% duplicate rather than a route on a distinct path. The error says so.
    ?assertError(
        {unreachable_route, 2, ~"/a/", [{1, ~"/a"}]},
        roadrunner_router:compile([{~"/a", first_handler}, {~"/a/", second_handler}], [])
    ).

compile_rejects_method_route_below_a_covering_wildcard_test() ->
    %% Path coverage and method coverage compose: the wildcard answers every
    %% path below `/api` for every method, which includes this route's GET.
    ?assertError(
        {unreachable_route, 2, ~"/api/users", [{1, ~"/api/*p"}]},
        roadrunner_router:compile(
            [
                {~"/api/*p", api_handler},
                #{path => ~"/api/users", handler => users_handler, methods => [~"GET"]}
            ],
            []
        )
    ).

compile_rejects_method_union_across_different_path_shapes_test() ->
    %% The two routes above cover this one's path in different ways (a literal
    %% prefix with a capture, then two captures) and take one method each
    %% between them.
    ?assertError(
        {unreachable_route, 3, ~"/x/y", [{1, ~"/x/:id"}, {2, ~"/:a/:b"}]},
        roadrunner_router:compile(
            [
                #{path => ~"/x/:id", handler => get_handler, methods => [~"GET"]},
                #{path => ~"/:a/:b", handler => post_handler, methods => [~"POST"]},
                #{path => ~"/x/y", handler => rw_handler, methods => [~"GET", ~"POST"]}
            ],
            []
        )
    ).

compile_allows_route_a_covering_path_leaves_a_method_open_test() ->
    %% `/x/:id` covers `/x/y` but only answers GET, so the POST on the deeper
    %% route keeps it alive.
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/x/:id", handler => get_handler, methods => [~"GET"]},
            #{path => ~"/x/y", handler => rw_handler, methods => [~"GET", ~"POST"]}
        ],
        []
    ),
    ?assertEqual({ok, rw_handler, #{}, #{}}, match_no_pipeline(~"POST", ~"/x/y", Compiled)),
    ?assertEqual(
        {ok, get_handler, #{~"id" => ~"y"}, #{}}, match_no_pipeline(~"GET", ~"/x/y", Compiled)
    ).

compile_rejects_literal_below_a_covering_param_test() ->
    ?assertError(
        {unreachable_route, 2, ~"/users/me", [{1, ~"/users/:id"}]},
        roadrunner_router:compile(
            [{~"/users/:id", users_handler}, {~"/users/me", me_handler}],
            []
        )
    ).

compile_rejects_param_below_a_covering_param_test() ->
    %% Capture names narrow nothing — `/:a` and `/:b` match the same paths.
    ?assertError(
        {unreachable_route, 2, ~"/:b", [{1, ~"/:a"}]},
        roadrunner_router:compile([{~"/:a", first_handler}, {~"/:b", second_handler}], [])
    ).

compile_rejects_everything_below_a_root_wildcard_test() ->
    ?assertError(
        {unreachable_route, 2, ~"/", [{1, ~"/*all"}]},
        roadrunner_router:compile([{~"/*all", catchall_handler}, {~"/", home_handler}], [])
    ).

compile_rejects_wildcard_prefix_below_its_own_wildcard_test() ->
    %% `/static/*path` matches `/static` itself (empty remainder), so a bare
    %% `/static` written below it never gets there.
    ?assertError(
        {unreachable_route, 2, ~"/static", [{1, ~"/static/*path"}]},
        roadrunner_router:compile(
            [{~"/static/*path", static_handler}, {~"/static", index_handler}],
            []
        )
    ).

compile_allows_specific_route_above_a_wildcard_test() ->
    %% The same two routes in the working order: the specific one is reachable.
    Compiled = roadrunner_router:compile(
        [
            {~"/static/assets/*path", assets_handler},
            {~"/static/*path", site_handler}
        ],
        []
    ),
    ?assertEqual(
        {ok, assets_handler, #{~"path" => [~"app.js"]}, #{}},
        match_no_pipeline(~"/static/assets/app.js", Compiled)
    ),
    ?assertEqual(
        {ok, site_handler, #{~"path" => [~"logo.png"]}, #{}},
        match_no_pipeline(~"/static/logo.png", Compiled)
    ).

compile_allows_sibling_literals_test() ->
    Compiled = roadrunner_router:compile([{~"/a", a_handler}, {~"/b", b_handler}], []),
    ?assertEqual({ok, b_handler, #{}, #{}}, match_no_pipeline(~"/b", Compiled)).

compile_allows_deeper_route_below_a_shorter_one_test() ->
    Compiled = roadrunner_router:compile([{~"/a", a_handler}, {~"/a/b", ab_handler}], []),
    ?assertEqual({ok, ab_handler, #{}, #{}}, match_no_pipeline(~"/a/b", Compiled)).

compile_allows_wildcard_below_a_sibling_param_test() ->
    %% `/:a` takes exactly one segment; `/*p` also answers `/` and deeper
    %% paths, so it keeps work of its own.
    Compiled = roadrunner_router:compile(
        [{~"/:a", param_handler}, {~"/*p", catchall_handler}],
        []
    ),
    ?assertEqual({ok, param_handler, #{~"a" => ~"x"}, #{}}, match_no_pipeline(~"/x", Compiled)),
    ?assertEqual(
        {ok, catchall_handler, #{~"p" => [~"x", ~"y"]}, #{}},
        match_no_pipeline(~"/x/y", Compiled)
    ).

compile_allows_same_path_with_disjoint_methods_test() ->
    %% Same-path method dispatch: neither route can answer the other's method.
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/x", handler => get_handler, methods => [~"GET"]},
            #{path => ~"/x", handler => post_handler, methods => [~"POST"]}
        ],
        []
    ),
    ?assertEqual({ok, get_handler, #{}, #{}}, match_no_pipeline(~"GET", ~"/x", Compiled)),
    ?assertEqual({ok, post_handler, #{}, #{}}, match_no_pipeline(~"POST", ~"/x", Compiled)).

compile_rejects_same_path_with_a_method_subset_test() ->
    ?assertError(
        {unreachable_route, 2, ~"/x", [{1, ~"/x"}]},
        roadrunner_router:compile(
            [
                #{path => ~"/x", handler => rw_handler, methods => [~"GET", ~"POST"]},
                #{path => ~"/x", handler => ro_handler, methods => [~"GET"]}
            ],
            []
        )
    ).

compile_rejects_route_whose_methods_earlier_routes_cover_between_them_test() ->
    %% No single earlier route covers the third one, but the two above it do
    %% between them, so both are named.
    ?assertError(
        {unreachable_route, 3, ~"/x", [{1, ~"/x"}, {2, ~"/x"}]},
        roadrunner_router:compile(
            [
                #{path => ~"/x", handler => get_handler, methods => [~"GET"]},
                #{path => ~"/x", handler => post_handler, methods => [~"POST"]},
                #{path => ~"/x", handler => rw_handler, methods => [~"GET", ~"POST"]}
            ],
            []
        )
    ).

compile_allows_route_with_a_method_earlier_routes_leave_open_test() ->
    %% Same shape, but the last route also declares PUT — nothing above answers
    %% it, so it stays reachable.
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/x", handler => get_handler, methods => [~"GET"]},
            #{path => ~"/x", handler => post_handler, methods => [~"POST"]},
            #{path => ~"/x", handler => put_handler, methods => [~"GET", ~"PUT"]}
        ],
        []
    ),
    ?assertEqual({ok, put_handler, #{}, #{}}, match_no_pipeline(~"PUT", ~"/x", Compiled)).

compile_allows_all_methods_route_below_method_specific_ones_test() ->
    %% A route with no allowlist answers every method, and no finite set of
    %% earlier allowlists can exhaust that.
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/x", handler => get_handler, methods => [~"GET"]},
            {~"/x", catch_all_handler}
        ],
        []
    ),
    ?assertEqual({ok, get_handler, #{}, #{}}, match_no_pipeline(~"GET", ~"/x", Compiled)),
    ?assertEqual({ok, catch_all_handler, #{}, #{}}, match_no_pipeline(~"DELETE", ~"/x", Compiled)).

%% =============================================================================
%% Lookup tree: declaration order and method checks across branches
%% =============================================================================

match_earlier_literal_beats_later_param_on_same_path_test() ->
    %% Both branches match `/users/me`; the literal is declared first.
    Compiled = roadrunner_router:compile(
        [{~"/users/me", me_handler}, {~"/users/:id", user_handler}], []
    ),
    ?assertEqual({ok, me_handler, #{}, #{}}, match_no_pipeline(~"/users/me", Compiled)),
    ?assertEqual(
        {ok, user_handler, #{~"id" => ~"42"}, #{}}, match_no_pipeline(~"/users/42", Compiled)
    ).

match_earlier_param_beats_later_literal_when_both_answer_test() ->
    %% The param route answers only POST, so the literal stays reachable for
    %% other methods; for POST the earlier param route still wins.
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/users/:id", handler => user_handler, methods => [~"POST"]},
            {~"/users/me", me_handler}
        ],
        []
    ),
    ?assertEqual(
        {ok, user_handler, #{~"id" => ~"me"}, #{}},
        match_no_pipeline(~"POST", ~"/users/me", Compiled)
    ),
    ?assertEqual({ok, me_handler, #{}, #{}}, match_no_pipeline(~"GET", ~"/users/me", Compiled)).

match_falls_through_to_another_branch_on_method_test() ->
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/users/me", handler => me_handler, methods => [~"GET"]},
            {~"/users/:id", user_handler}
        ],
        []
    ),
    ?assertEqual({ok, me_handler, #{}, #{}}, match_no_pipeline(~"GET", ~"/users/me", Compiled)),
    ?assertEqual(
        {ok, user_handler, #{~"id" => ~"me"}, #{}},
        match_no_pipeline(~"DELETE", ~"/users/me", Compiled)
    ).

match_shared_param_branch_test() ->
    %% Routes reusing a param name at the same depth share one branch.
    Compiled = roadrunner_router:compile(
        [{~"/users/:id", user_handler}, {~"/users/:id/posts", posts_handler}], []
    ),
    ?assertEqual(
        {ok, user_handler, #{~"id" => ~"7"}, #{}}, match_no_pipeline(~"/users/7", Compiled)
    ),
    ?assertEqual(
        {ok, posts_handler, #{~"id" => ~"7"}, #{}}, match_no_pipeline(~"/users/7/posts", Compiled)
    ).

match_different_param_names_at_same_depth_test() ->
    Compiled = roadrunner_router:compile(
        [
            {~"/users/me", me_handler},
            {~"/users/:id", user_handler},
            {~"/users/:name/posts", posts_handler},
            {~"/users/:slug/posts/:post", post_handler}
        ],
        []
    ),
    ?assertEqual({ok, me_handler, #{}, #{}}, match_no_pipeline(~"/users/me", Compiled)),
    ?assertEqual(
        {ok, user_handler, #{~"id" => ~"7"}, #{}}, match_no_pipeline(~"/users/7", Compiled)
    ),
    ?assertEqual(
        {ok, posts_handler, #{~"name" => ~"bob"}, #{}},
        match_no_pipeline(~"/users/bob/posts", Compiled)
    ),
    ?assertEqual(
        {ok, post_handler, #{~"slug" => ~"bob", ~"post" => ~"3"}, #{}},
        match_no_pipeline(~"/users/bob/posts/3", Compiled)
    ).

match_literal_above_wildcard_at_same_depth_test() ->
    Compiled = roadrunner_router:compile(
        [{~"/static/app.js", app_handler}, {~"/static/*path", static_handler}], []
    ),
    ?assertEqual({ok, app_handler, #{}, #{}}, match_no_pipeline(~"/static/app.js", Compiled)),
    ?assertEqual(
        {ok, static_handler, #{~"path" => [~"css", ~"a.css"]}, #{}},
        match_no_pipeline(~"/static/css/a.css", Compiled)
    ).

match_wildcard_method_not_allowed_test() ->
    Compiled = roadrunner_router:compile(
        [#{path => ~"/files/*path", handler => files_handler, methods => [~"GET"]}], []
    ),
    ?assertEqual(
        {ok, files_handler, #{~"path" => [~"a"]}, #{}},
        match_no_pipeline(~"GET", ~"/files/a", Compiled)
    ),
    ?assertEqual({method_not_allowed, [~"GET"]}, match_no_pipeline(~"POST", ~"/files/a", Compiled)).

match_405_allow_unions_literal_and_wildcard_routes_test() ->
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/files/readme", handler => readme_handler, methods => [~"PUT"]},
            #{path => ~"/files/*path", handler => files_handler, methods => [~"GET"]}
        ],
        []
    ),
    ?assertEqual(
        {method_not_allowed, [~"GET", ~"PUT"]},
        match_no_pipeline(~"DELETE", ~"/files/readme", Compiled)
    ),
    ?assertEqual(
        {ok, files_handler, #{~"path" => [~"readme"]}, #{}},
        match_no_pipeline(~"GET", ~"/files/readme", Compiled)
    ).

match_all_methods_route_below_method_routes_on_same_path_test() ->
    Compiled = roadrunner_router:compile(
        [
            #{path => ~"/items", handler => list_handler, methods => [~"GET"]},
            #{path => ~"/items", handler => create_handler, methods => [~"POST"]},
            {~"/items", fallback_handler}
        ],
        []
    ),
    ?assertEqual({ok, list_handler, #{}, #{}}, match_no_pipeline(~"GET", ~"/items", Compiled)),
    ?assertEqual({ok, create_handler, #{}, #{}}, match_no_pipeline(~"POST", ~"/items", Compiled)),
    ?assertEqual({ok, fallback_handler, #{}, #{}}, match_no_pipeline(~"PUT", ~"/items", Compiled)).

%% =============================================================================
%% validate/1 — the same check as a value, for callers that cannot raise
%% =============================================================================

validate_accepts_a_workable_table_test() ->
    ?assertEqual(
        ok,
        roadrunner_router:validate([
            {~"/users/me", me_handler},
            {~"/users/:id", users_handler},
            #{path => ~"/x", handler => get_handler, methods => [~"GET"]},
            #{path => ~"/x", handler => post_handler, methods => [~"POST"]},
            {~"/static/*path", static_handler}
        ])
    ).

validate_accepts_an_explicit_undefined_methods_test() ->
    %% `methods()` includes `undefined`, so spelling it out is the same as
    %% leaving the key off: the route answers every method.
    Routes = [#{path => ~"/x", handler => h, methods => undefined}],
    ?assertEqual(ok, roadrunner_router:validate(Routes)),
    Compiled = roadrunner_router:compile(Routes, []),
    ?assertEqual({ok, h, #{}, #{}}, match_no_pipeline(~"DELETE", ~"/x", Compiled)).

validate_reports_an_unreachable_route_test() ->
    ?assertEqual(
        {error, {unreachable_route, 2, ~"/a", [{1, ~"/a"}]}},
        roadrunner_router:validate([{~"/a", first_handler}, {~"/a", second_handler}])
    ).

validate_reports_a_misplaced_wildcard_test() ->
    ?assertEqual(
        {error, {invalid_route_path, ~"/foo/*rest/bar", wildcard_not_last}},
        roadrunner_router:validate([{~"/foo/*rest/bar", weird_handler}])
    ).

validate_reports_bad_methods_test() ->
    ?assertEqual(
        {error, {invalid_route_methods, []}},
        roadrunner_router:validate([#{path => ~"/x", handler => h, methods => []}])
    ).

validate_reports_a_bad_max_content_length_test() ->
    ?assertEqual(
        {error, {invalid_route_max_content_length, -1}},
        roadrunner_router:validate([#{path => ~"/x", handler => h, max_content_length => -1}])
    ).

validate_reports_a_non_binary_path_test() ->
    ?assertEqual(
        {error, {invalid_route, {123, h}}},
        roadrunner_router:validate([{123, h}])
    ).

validate_reports_a_non_module_handler_test() ->
    %% A handler has to be a module atom; anything else could never be called.
    ?assertEqual(
        {error, {invalid_route, {~"/x", "handler"}}},
        roadrunner_router:validate([{~"/x", "handler"}])
    ).

validate_reports_a_map_entry_missing_its_handler_test() ->
    ?assertEqual(
        {error, {invalid_route, #{path => ~"/x"}}},
        roadrunner_router:validate([#{path => ~"/x"}])
    ).

validate_stops_at_the_first_bad_entry_test() ->
    %% Two problems in one table: the earlier entry is the one reported, so the
    %% caller fixes the table top down rather than chasing a later symptom.
    ?assertEqual(
        {error, {invalid_route_path, ~"/a/*x/y", wildcard_not_last}},
        roadrunner_router:validate([{~"/a/*x/y", h1}, {~"/b", h2}, {~"/b", h3}])
    ).

compile_raises_what_validate_reports_test() ->
    %% `compile/2` runs exactly `validate/1` and raises its reason, so the two
    %% never disagree about which tables are workable.
    Routes = [{123, h}],
    ?assertEqual({error, {invalid_route, {123, h}}}, roadrunner_router:validate(Routes)),
    ?assertError({invalid_route, {123, h}}, roadrunner_router:compile(Routes, [])).

%% =============================================================================
%% Handler init_route/1 (`roadrunner_init_route_handler` reports each run)
%% =============================================================================

init_route_runs_once_per_route_and_replaces_the_state_test() ->
    State = #{notify => self()},
    Compiled = roadrunner_router:compile(
        [
            {~"/a", roadrunner_init_route_handler, State},
            #{path => ~"/b", handler => roadrunner_init_route_handler, state => State}
        ],
        []
    ),
    ?assertEqual([State, State], init_route_runs()),
    ?assertMatch(
        {ok, roadrunner_init_route_handler, #{}, _, {routed, State}},
        roadrunner_router:match(~"GET", ~"/a", Compiled)
    ),
    ?assertMatch(
        {ok, roadrunner_init_route_handler, #{}, _, {routed, State}},
        roadrunner_router:match(~"GET", ~"/b", Compiled)
    ).

init_route_state_is_the_one_the_handler_sees_test() ->
    State = #{notify => self()},
    Compiled = roadrunner_router:compile([{~"/a", roadrunner_init_route_handler, State}], []),
    {ok, _, _, Pipeline, _} = roadrunner_router:match(~"GET", ~"/a", Compiled),
    {{200, [], Body}, _Req} = Pipeline(empty_req()),
    ?assertEqual({routed, State}, binary_to_term(Body)),
    ?assertEqual([State], init_route_runs()).

init_route_gets_undefined_for_a_route_without_state_test() ->
    %% The returned state is injected even though the route set none.
    Compiled = roadrunner_router:compile(
        [
            {~"/a", roadrunner_init_route_handler},
            #{path => ~"/b", handler => roadrunner_init_route_handler}
        ],
        []
    ),
    {ok, _, _, PipelineA, {routed, undefined}} = roadrunner_router:match(~"GET", ~"/a", Compiled),
    {ok, _, _, _, {routed, undefined}} = roadrunner_router:match(~"GET", ~"/b", Compiled),
    {{200, [], Body}, _Req} = PipelineA(empty_req()),
    ?assertEqual({routed, undefined}, binary_to_term(Body)).

validate_does_not_run_init_route_test() ->
    ?assertEqual(
        ok,
        roadrunner_router:validate([{~"/a", roadrunner_init_route_handler, #{notify => self()}}])
    ),
    ?assertEqual([], init_route_runs()).

compile_does_not_run_init_route_for_an_unworkable_table_test() ->
    State = #{notify => self()},
    ?assertError(
        {unreachable_route, 2, ~"/a", [{1, ~"/a"}]},
        roadrunner_router:compile(
            [
                {~"/a", roadrunner_init_route_handler, State},
                {~"/a", roadrunner_init_route_handler, State}
            ],
            []
        )
    ),
    ?assertEqual([], init_route_runs()).

init_route_raise_names_the_route_test() ->
    ?assertError(
        {init_route_failed, ~"/b", roadrunner_init_route_handler, bad_option},
        roadrunner_router:compile(
            [
                {~"/a", roadrunner_init_route_handler},
                {~"/b", roadrunner_init_route_handler, #{raise => bad_option}}
            ],
            []
        )
    ).

handler_without_init_route_keeps_its_state_test() ->
    Compiled = roadrunner_router:compile(
        [{~"/a", roadrunner_hello_handler, #{k => v}}, {~"/b", roadrunner_hello_handler}], []
    ),
    {ok, _, _, _, #{k := v}} = roadrunner_router:match(~"GET", ~"/a", Compiled),
    {ok, _, _, _, undefined} = roadrunner_router:match(~"GET", ~"/b", Compiled).

init_route_does_not_run_the_ws_init_test() ->
    %% The fixture is also a `roadrunner_ws_handler`; its `init/1` would report
    %% `ws_init` (and crash on a state that is not `{routed, _}`).
    _ = roadrunner_router:compile(
        [{~"/a", roadrunner_init_route_handler, #{notify => self()}}], []
    ),
    receive
        {ws_init, _} -> error(ws_init_ran)
    after 0 -> ok
    end,
    ?assertEqual([#{notify => self()}], init_route_runs()).

%% --- helpers ---

%% The states `roadrunner_init_route_handler:init_route/1` reported, in order.
init_route_runs() ->
    receive
        {init_route, State} -> [State | init_route_runs()]
    after 0 -> []
    end.

%% Drop the pipeline (4th element) and state (5th) so the handler
%% module + bindings can be asserted with `?assertEqual`. The
%% pipeline is funs-are-not-comparable, and state has its own
%% dedicated test (`match_exposes_state_as_5th_element_test`).
%% Defaults the method to GET — the path-matching tests use routes with
%% no `methods` allowlist, so every method (incl. GET) is accepted.
match_no_pipeline(Path, Compiled) ->
    match_no_pipeline(~"GET", Path, Compiled).

match_no_pipeline(Method, Path, Compiled) ->
    case roadrunner_router:match(Method, Path, Compiled) of
        {ok, Mod, Bindings, _Pipeline, _State} -> {ok, Mod, Bindings, #{}};
        Other -> Other
    end.

empty_req() ->
    #{method => ~"GET", target => ~"/", version => {1, 1}, headers => []}.

%% =============================================================================
%% one_spelling/1 — what `roadrunner_req:path/1` gives.
%% =============================================================================

every_byte_of_a_segment_has_one_spelling_test() ->
    %% What a segment holds unescaped, RFC 3986 §3.3.
    Plain = ~"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~!$&'()*+,;=:@",
    [
        begin
            Upper = <<$%, (binary:encode_hex(<<C>>))/binary>>,
            Lower = <<$%, (binary:encode_hex(<<C>>, lowercase))/binary>>,
            Want =
                case binary:match(Plain, <<C>>) of
                    nomatch -> <<"/x", Upper/binary>>;
                    _ -> <<"/x", C>>
                end,
            Sent =
                [<<"/x", Upper/binary>>, <<"/x", Lower/binary>>] ++
                    [<<"/x", C>> || C =/= $/, C =/= $%],
            [?assertEqual({C, Want}, {C, roadrunner_router:one_spelling(P)}) || P <- Sent]
        end
     || C <- lists:seq(0, 255)
    ].

one_spelling_test() ->
    [
        ?assertEqual({Path, Want}, {Path, roadrunner_router:one_spelling(Path)})
     || {Path, Want} <- [
            {~"/", ~"/"},
            {~"//", ~"/"},
            {~"/.", ~"/"},
            {~"/a/.", ~"/a"},
            {~"/a/./", ~"/a/"},
            {~"/a//", ~"/a/"},
            {~"/.a/..b/...", ~"/.a/..b/..."},
            {~"/a/../b", ~"/a/../b"},
            {~"/a/%2e%2E", ~"/a/.."},
            {~"/%", ~"/%25"},
            %% The router keeps a segment with a malformed escape whole.
            {~"/%61%zz", ~"/%2561%25zz"},
            {~"/%2561", ~"/%2561"},
            %% No path.
            {~"*", ~"*"},
            {~"", ~""}
        ]
    ].

%% =============================================================================
%% implements/2 — a 405 or a 501 for a method the path does not take.
%% =============================================================================

standard_methods_are_implemented_test() ->
    Compiled = roadrunner_router:compile([#{path => ~"/", handler => h, methods => [~"GET"]}], []),
    [
        ?assert(roadrunner_router:implements(Method, Compiled), Method)
     || Method <- [
            ~"GET",
            ~"HEAD",
            ~"POST",
            ~"PUT",
            ~"PATCH",
            ~"DELETE",
            ~"OPTIONS",
            ~"TRACE",
            ~"CONNECT"
        ]
    ],
    %% Methods are case-sensitive (RFC 9110 §9.1).
    [
        ?assertNot(roadrunner_router:implements(Method, Compiled), Method)
     || Method <- [~"FOOBAR", ~"get", ~"PROPFIND"]
    ].

a_method_of_any_route_is_implemented_test() ->
    Get = #{path => ~"/", handler => h, methods => [~"GET"]},
    Dav = #{path => ~"/dav/*path", handler => h, methods => [~"PROPFIND", ~"GET"]},
    Implements = fun(Method, Routes) ->
        roadrunner_router:implements(Method, roadrunner_router:compile(Routes, []))
    end,
    ?assert(Implements(~"PROPFIND", [Dav, Get])),
    ?assert(Implements(~"PROPFIND", [Get, Dav])),
    ?assertNot(Implements(~"FOOBAR", [Get, Dav])),
    %% A route without `methods` answers them all.
    ?assert(Implements(~"FOOBAR", [Get, {~"/any", h}])),
    ?assertNot(Implements(~"FOOBAR", [])).

%% `match/3` says what it said: a caller learns the `Allow` list by asking with a
%% method that no route has.
match_reports_the_allowed_methods_for_any_method_test() ->
    Compiled = roadrunner_router:compile([#{path => ~"/", handler => h, methods => [~"GET"]}], []),
    ?assertEqual(
        {method_not_allowed, [~"GET"]}, roadrunner_router:match(~"FOOBAR", ~"/", Compiled)
    ).
