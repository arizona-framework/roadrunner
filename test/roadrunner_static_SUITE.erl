-module(roadrunner_static_SUITE).
-moduledoc """
`roadrunner_static` options that `init_route/1` resolves when the listener
starts: a `dir` or `file` under an application's `priv` directory, a
single-file route, and a bad option stopping the listener from starting. The
application is a stand-in, `rr_static_app`, whose `ebin` the suite puts on the
code path so `code:priv_dir/1` finds its `priv` fixtures.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([
    suite/0,
    all/0,
    init_per_suite/1,
    end_per_suite/1,
    end_per_testcase/2
]).
-export([
    priv_dir_route_serves_from_the_app/1,
    file_route_serves_its_file/1,
    file_route_answers_head/1,
    file_route_honours_etag_and_last_modified/1,
    file_route_serves_a_range/1,
    head_ignores_a_range/1,
    large_parts_of_a_file_on_every_protocol/1,
    a_fresh_file_that_changed_is_sent_as_any_other/1,
    file_route_serves_a_precompressed_sibling/1,
    a_file_with_a_sibling_varies_by_encoding/1,
    a_file_without_a_sibling_does_not_vary/1,
    a_sibling_of_another_type_is_known_from_the_cache/1,
    types_worth_compressing_vary/1,
    each_encoding_has_its_own_tag/1,
    a_tag_of_another_encoding_is_no_match/1,
    a_sibling_that_changes_gets_another_tag/1,
    if_none_match_as_the_rfc_has_it/1,
    if_range_with_the_tag_of_the_plain_file/1,
    file_route_carries_cache_control_and_mime_types/1,
    file_route_follows_a_symlinked_file/1,
    links_resolve_in_a_latin1_vm/1,
    only_get_and_head_are_answered/1,
    a_segment_holding_a_slash_is_not_found/1,
    file_route_caches_its_metadata/1,
    file_route_answers_404_when_missing/1,
    priv_file_route_serves_its_file/1,
    bad_options_stop_the_listener_from_starting/1
]).
-export([handle/1]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [
        priv_dir_route_serves_from_the_app,
        file_route_serves_its_file,
        file_route_answers_head,
        file_route_honours_etag_and_last_modified,
        file_route_serves_a_range,
        head_ignores_a_range,
        large_parts_of_a_file_on_every_protocol,
        a_fresh_file_that_changed_is_sent_as_any_other,
        file_route_serves_a_precompressed_sibling,
        a_file_with_a_sibling_varies_by_encoding,
        a_file_without_a_sibling_does_not_vary,
        a_sibling_of_another_type_is_known_from_the_cache,
        types_worth_compressing_vary,
        each_encoding_has_its_own_tag,
        a_tag_of_another_encoding_is_no_match,
        a_sibling_that_changes_gets_another_tag,
        if_none_match_as_the_rfc_has_it,
        if_range_with_the_tag_of_the_plain_file,
        file_route_carries_cache_control_and_mime_types,
        file_route_follows_a_symlinked_file,
        links_resolve_in_a_latin1_vm,
        only_get_and_head_are_answered,
        a_segment_holding_a_slash_is_not_found,
        file_route_caches_its_metadata,
        file_route_answers_404_when_missing,
        priv_file_route_serves_its_file,
        bad_options_stop_the_listener_from_starting
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(roadrunner),
    Lib = filename:join(?config(priv_dir, Config), "rr_static_app-1.0"),
    Ebin = filename:join(Lib, "ebin"),
    Static = filename:join([Lib, "priv", "static"]),
    ok = filelib:ensure_dir(filename:join(Ebin, "x")),
    ok = filelib:ensure_path(filename:join(Static, "css")),
    ok = file:write_file(filename:join([Static, "css", "app.css"]), ~"body{}"),
    ok = file:write_file(filename:join(Static, "robots.txt"), ~"User-agent: *"),
    true = code:add_patha(Ebin),
    Files = filename:join(?config(priv_dir, Config), "files"),
    ok = filelib:ensure_path(Files),
    %% index.html is "<h1>Index</h1>", 14 bytes.
    ok = file:write_file(filename:join(Files, "index.html"), ~"<h1>Index</h1>"),
    ok = file:write_file(filename:join(Files, "index.html.br"), ~"brotli-index"),
    ok = file:write_file(filename:join(Files, "scene.glb"), ~"glTF"),
    Outside = filename:join(?config(priv_dir, Config), "outside.txt"),
    ok = file:write_file(Outside, ~"outside the files dir"),
    ok = file:make_symlink(Outside, filename:join(Files, "link.txt")),
    [{ebin, Ebin}, {files, Files} | Config].

end_per_suite(Config) ->
    true = code:del_path(?config(ebin, Config)),
    Config.

end_per_testcase(_Case, _Config) ->
    case whereis(?MODULE) of
        undefined -> ok;
        _Pid -> ok = roadrunner_listener:stop(?MODULE)
    end.

%% =============================================================================
%% Cases
%% =============================================================================

priv_dir_route_serves_from_the_app(_Config) ->
    Port = start([{~"/assets/*path", roadrunner_static, #{dir => {priv, rr_static_app, ~"static"}}}]),
    {200, Headers, Body} = http_get(Port, ~"/assets/css/app.css"),
    ?assertEqual(~"body{}", Body),
    ?assertEqual(~"text/css; charset=utf-8", header(~"content-type", Headers)),
    %% The string form of `SubPath` resolves the same way.
    ok = roadrunner_listener:stop(?MODULE),
    Port2 = start([{~"/assets/*path", roadrunner_static, #{dir => {priv, rr_static_app, "static"}}}]),
    ?assertMatch({200, _, ~"User-agent: *"}, http_get(Port2, ~"/assets/robots.txt")),
    ?assertMatch({404, _, _}, http_get(Port2, ~"/assets/missing.css")).

file_route_serves_its_file(Config) ->
    Port = start([{~"/", roadrunner_static, #{file => file(Config, "index.html")}}]),
    {200, Headers, Body} = http_get(Port, ~"/"),
    ?assertEqual(~"<h1>Index</h1>", Body),
    ?assertEqual(~"text/html; charset=utf-8", header(~"content-type", Headers)),
    ?assertEqual(~"14", header(~"content-length", Headers)).

file_route_answers_head(Config) ->
    Port = start([{~"/", roadrunner_static, #{file => file(Config, "index.html")}}]),
    {200, Headers, Body} = request(Port, ~"HEAD", ~"/", []),
    ?assertEqual(~"", Body),
    ?assertEqual(~"14", header(~"content-length", Headers)).

file_route_honours_etag_and_last_modified(Config) ->
    Port = start([{~"/", roadrunner_static, #{file => file(Config, "index.html")}}]),
    {200, Headers, _} = http_get(Port, ~"/"),
    ETag = header(~"etag", Headers),
    LastModified = header(~"last-modified", Headers),
    ?assertMatch({304, _, ~""}, request(Port, ~"GET", ~"/", [{~"if-none-match", ETag}])),
    ?assertMatch(
        {304, _, ~""}, request(Port, ~"GET", ~"/", [{~"if-modified-since", LastModified}])
    ).

file_route_serves_a_range(Config) ->
    Port = start([{~"/", roadrunner_static, #{file => file(Config, "index.html")}}]),
    {206, Headers, Body} = request(Port, ~"GET", ~"/", [{~"range", ~"bytes=0-3"}]),
    ?assertEqual(~"<h1>", Body),
    ?assertEqual(~"bytes 0-3/14", header(~"content-range", Headers)),
    ?assertEqual(~"text/html; charset=utf-8", header(~"content-type", Headers)).

%% RFC 9110 §14.2: ranges are defined for GET alone. What a client learned from the
%% 206 to a HEAD, that it may fetch parts, it learns from `accept-ranges`.
head_ignores_a_range(Config) ->
    [
        begin
            Port = start([
                {~"/", roadrunner_static, Opts#{file => file(Config, "index.html")}}
            ]),
            [
                begin
                    {Status, Headers, Body} = request(Port, ~"HEAD", ~"/", Asked),
                    ?assertEqual({Asked, 200, ~""}, {Asked, Status, Body}),
                    ?assertEqual(~"14", header(~"content-length", Headers)),
                    ?assertEqual(~"bytes", header(~"accept-ranges", Headers)),
                    ?assertNot(lists:keymember(~"content-range", 1, Headers))
                end
             || Asked <- [
                    [],
                    [{~"range", ~"bytes=0-3"}],
                    %% No 416 either.
                    [{~"range", ~"bytes=99-"}],
                    [{~"range", ~"bytes=0-3"}, {~"if-range", ~"\"other\""}]
                ]
            ],
            %% With a sibling, as without the range.
            {200, Compressed, ~""} = request(Port, ~"HEAD", ~"/", [
                {~"range", ~"bytes=0-3"}, {~"accept-encoding", ~"br"}
            ]),
            ?assertEqual(~"br", header(~"content-encoding", Compressed)),
            %% A GET gets its part, and does not say more than before.
            {206, Part, ~"<h1>"} = request(Port, ~"GET", ~"/", [{~"range", ~"bytes=0-3"}]),
            {200, Whole, _} = http_get(Port, ~"/"),
            [?assertNot(lists:keymember(~"accept-ranges", 1, H)) || H <- [Part, Whole]],
            ok = roadrunner_listener:stop(?MODULE)
        end
     || Opts <- [#{}, #{cache_ttl_ms => infinity}]
    ],
    ok = roadrunner_static:cache_clear().

%% All of a file too large for one write, a part from its start and one from
%% its middle: the right bytes on each protocol, over TLS and not.
large_parts_of_a_file_on_every_protocol(Config) ->
    File = filename:join(?config(priv_dir, Config), "large.bin"),
    Bytes = <<<<N:32>> || N <- lists:seq(1, 50_000)>>,
    ok = file:write_file(File, Bytes),
    Routes = [{~"/", roadrunner_static, #{file => File}}],
    [
        begin
            Port = start(Routes, Opts),
            [
                ?assertEqual({Protocol, Range, Status, Part}, {Protocol, Range, Got, Body})
             || {Range, Status, Part} <- [
                    {[], 200, Bytes},
                    {[{~"range", ~"bytes=0-99999"}], 206, binary:part(Bytes, 0, 100_000)},
                    {[{~"range", ~"bytes=50001-150000"}], 206, binary:part(Bytes, 50_001, 100_000)}
                ],
                {Got, Body} <- [get_over(Protocol, Port, Range)]
            ],
            ok = roadrunner_listener:stop(?MODULE)
        end
     || {Protocol, Opts} <- protocols()
    ].

%% A file read in one step, right after its size was looked up, may still have
%% changed in between: what the client then gets is what it gets when the file
%% is opened, read and closed.
a_fresh_file_that_changed_is_sent_as_any_other(Config) ->
    File = filename:join(?config(priv_dir, Config), "changed.txt"),
    [
        begin
            Opened = outcomes(Protocol, Opts, File, File),
            ?assertMatch([{200, ~"0123456789"}, {200, ~"0123456789"} | _], Opened),
            ?assertEqual(
                {Protocol, Opened}, {Protocol, outcomes(Protocol, Opts, {fresh, File}, File)}
            )
        end
     || {Protocol, Opts} <- protocols()
    ].

%% A response of 10 bytes from `Source`, with the file as long as that, grown,
%% shrunk, emptied and gone by the time it is read.
outcomes(Protocol, Opts, Source, File) ->
    Port = start([{~"/", ?MODULE, {Source, 10}}], Opts),
    Got = [
        begin
            ok = change(File, Bytes),
            outcome(Protocol, Port)
        end
     || Bytes <- [~"0123456789", ~"0123456789 and more" | cut_short(Protocol)]
    ],
    ok = roadrunner_listener:stop(?MODULE),
    Got.

%% The files too short for the response. The HTTP/2 client only learns of a
%% reset stream by its timeout, so there it is one of them, and not over TLS,
%% where the same worker sends it.
cut_short(h2) -> [];
cut_short(h2c) -> [~"01234"];
cut_short(_Protocol) -> [~"01234", ~"", gone].

%% What a client sees: status and body, or that there was no full response.
outcome(Protocol, Port) ->
    try
        get_over(Protocol, Port, [])
    catch
        error:_ -> no_response
    end.

change(File, gone) -> file:delete(File);
change(File, Bytes) -> file:write_file(File, Bytes).

handle(Req) ->
    {Source, Length} = roadrunner_req:state(Req),
    {
        {sendfile, 200, [{~"content-length", integer_to_binary(Length)}], {Source, 0, Length}},
        Req
    }.

protocols() ->
    Tls = #{tls => roadrunner_test_certs:server_opts()},
    [
        {h1, #{}},
        {h1_tls, Tls},
        {h2c, #{protocols => [http2]}},
        {h2, Tls#{protocols => [http2]}},
        {h3, Tls#{protocols => [http3]}}
    ].

file_route_serves_a_precompressed_sibling(Config) ->
    Port = start([{~"/", roadrunner_static, #{file => file(Config, "index.html")}}]),
    {200, Headers, Body} = request(Port, ~"GET", ~"/", [{~"accept-encoding", ~"br, gzip"}]),
    ?assertEqual(~"brotli-index", Body),
    ?assertEqual(~"br", header(~"content-encoding", Headers)),
    ?assertEqual(~"text/html; charset=utf-8", header(~"content-type", Headers)).

%% Which of the two a cache holds depends on `Accept-Encoding`, so every
%% answer for the file says so (RFC 9110 §12.5.5, §15.4.5), also the one to a
%% client that accepts no encoding. `app.js` has only the `.gz`, and
%% `alone.txt` none: its type is enough.
a_file_with_a_sibling_varies_by_encoding(Config) ->
    ok = file:write_file(file(Config, "app.js"), ~"let a = 1;"),
    ok = file:write_file(file(Config, "app.js.gz"), zlib:gzip(~"let a = 1;")),
    ok = file:write_file(file(Config, "alone.txt"), ~"alone"),
    [
        ?assertEqual(
            {Name, Opts, Asked, Status, [~"accept-encoding"]}, {Name, Opts, Asked, Got, Vary}
        )
     || Name <- ["index.html", "app.js", "alone.txt"],
        {Opts, Asked, Status, Got, Vary} <- varies(Config, Name)
    ].

%% Of a type that is not worth compressing: no sibling, or one the route may
%% not serve.
a_file_without_a_sibling_does_not_vary(Config) ->
    ok = file:write_file(file(Config, "alone.glb"), ~"glTF"),
    ok = file:make_symlink(
        filename:join(?config(priv_dir, Config), "outside.txt"), file(Config, "alone.glb.gz")
    ),
    [
        ?assertEqual({Name, Opts, Asked, Status, []}, {Name, Opts, Asked, Got, Vary})
     || Name <- ["scene.glb", "alone.glb"],
        {Opts, Asked, Status, Got, Vary} <- varies(Config, Name),
        %% The middleware says it on every 304.
        not (maps:get(middlewares, Opts) =/= [] andalso Status =:= 304)
    ].

%% Without the metadata cache only the answers about the compressed file show, for
%% such a type, that there is a sibling; with it every answer does.
a_sibling_of_another_type_is_known_from_the_cache(Config) ->
    ok = file:write_file(file(Config, "packed.glb"), ~"glTF"),
    ok = file:write_file(file(Config, "packed.glb.gz"), zlib:gzip(~"glTF")),
    [
        begin
            Compressed =
                (Method =:= ~"HEAD" orelse not lists:keymember(~"range", 1, Headers)) andalso
                    lists:member(
                        proplists:get_value(~"accept-encoding", Headers), [~"gzip", ~"gzip, br"]
                    ),
            Known = Compressed orelse is_map_key(cache_ttl_ms, Opts),
            Expected = [~"accept-encoding" || Known],
            ?assertEqual({Opts, Asked, Status, Expected}, {Opts, Asked, Got, Vary})
        end
     || {Opts, {Method, Headers} = Asked, Status, Got, Vary} <- varies(Config, "packed.glb"),
        not (maps:get(middlewares, Opts) =/= [] andalso Status =:= 304)
    ].

types_worth_compressing_vary(Config) ->
    Dir = file(Config, "types"),
    ok = filelib:ensure_path(Dir),
    Varies = [
        ~".html",
        ~".htm",
        ~".css",
        ~".js",
        ~".mjs",
        ~".json",
        ~".map",
        ~".webmanifest",
        ~".xml",
        ~".txt",
        ~".csv",
        ~".md",
        ~".vtt",
        ~".wasm",
        ~".bmp",
        ~".svg",
        ~".ico",
        ~".ttf",
        ~".otf",
        %% The route's own.
        ~".geojson",
        ~".cjs",
        ~".jsonp"
    ],
    Not = [
        ~".pdf",
        ~".zip",
        ~".png",
        ~".apng",
        ~".jpg",
        ~".jpeg",
        ~".gif",
        ~".webp",
        ~".avif",
        ~".woff",
        ~".woff2",
        ~".mp3",
        ~".m4a",
        ~".ogg",
        ~".wav",
        ~".mp4",
        ~".webm",
        ~".unknown",
        ~""
    ],
    Port = start([
        {~"/*path", roadrunner_static, #{
            dir => Dir,
            mime_types => #{
                ~".geojson" => ~"application/geo+json",
                ~".cjs" => ~"application/javascript",
                ~".jsonp" => ~"application/json; charset=utf-8"
            }
        }}
    ]),
    [
        begin
            ok = file:write_file(filename:join(Dir, <<"f", Ext/binary>>), ~"x"),
            {200, Headers, ~"x"} = http_get(Port, <<"/f", Ext/binary>>),
            ?assertEqual({Ext, Vary}, {Ext, proplists:get_all_values(~"vary", Headers)})
        end
     || {Exts, Vary} <- [{Varies, [~"accept-encoding"]}, {Not, []}], Ext <- Exts
    ].

%% The `Vary` fields of a file's answers, from the disk and from the caches,
%% with and without the compress middleware, which adds its own.
varies(Config, Name) ->
    Path = list_to_binary([$/, Name]),
    [
        begin
            {Got, Headers, _} = request(Port, Method, Path, Asked),
            {
                (maps:remove(dir, Opts))#{middlewares => Middlewares},
                {Method, Asked},
                Status,
                Got,
                proplists:get_all_values(~"vary", Headers)
            }
        end
     || Cache <- [#{}, #{cache_ttl_ms => infinity}],
        Middlewares <- [[], [roadrunner_compress]],
        Opts <- [Cache#{dir => file(Config, "")}],
        Port <- [start_static(Opts, Middlewares)],
        Method <- [~"GET", ~"HEAD"],
        Encoding <- [[], [~"br"], [~"gzip"], [~"gzip, br"], [~"identity"]],
        ETag <- [etag_of(Port, Path, [{~"accept-encoding", Value} || Value <- Encoding])],
        {Status, Extra} <- [
            {200, []},
            %% Twice: the second one finds the file in memory.
            {200, []},
            {304, [{~"if-none-match", ETag}]},
            {partial_status(Method), [{~"range", ~"bytes=0-1"}]},
            %% More than one range gets the whole file.
            {200, [{~"range", ~"bytes=0-0,2-2"}]}
        ],
        Asked <- [[{~"accept-encoding", Value} || Value <- Encoding] ++ Extra]
    ].

partial_status(~"GET") -> 206;
partial_status(~"HEAD") -> 200.

start_static(#{dir := Dir} = Opts, Middlewares) ->
    %% A file is only held in memory when its last change is a while ago.
    [
        ok = file:change_time(filename:join(Dir, Name), {{2026, 1, 1}, {0, 0, 0}})
     || Name <- filelib:wildcard("*.*", Dir),
        filelib:is_regular(filename:join(Dir, Name))
    ],
    _ = whereis(?MODULE) =/= undefined andalso roadrunner_listener:stop(?MODULE),
    ok = roadrunner_static:cache_clear(),
    start([
        #{
            path => ~"/*path",
            handler => roadrunner_static,
            state => Opts,
            middlewares => Middlewares
        }
    ]).

etag_of(Port, Path, Asked) ->
    {200, Headers, _} = request(Port, ~"GET", Path, Asked),
    header(~"etag", Headers).

-define(PLAIN, ~"plain bytes of the page").
-define(BR, ~"brotli bytes").
-define(GZ, ~"gzip's bytes").

%% `page.css` with both siblings, which are of one size and one mtime, from the
%% disk and from the caches: `Fun` gets the port.
with_page(Config, Fun) ->
    ok = file:write_file(file(Config, "page.css"), ?PLAIN),
    ok = file:write_file(file(Config, "page.css.br"), ?BR),
    ok = file:write_file(file(Config, "page.css.gz"), ?GZ),
    [
        Fun(start_static(Opts#{dir => file(Config, "")}, []))
     || Opts <- [#{}, #{cache_ttl_ms => infinity}]
    ].

page(Port, Asked) ->
    request(Port, ~"GET", ~"/page.css", Asked).

accepting(Encoding) ->
    [{~"accept-encoding", Encoding} || Encoding =/= none].

each_encoding_has_its_own_tag(Config) ->
    with_page(Config, fun(Port) ->
        Tags = [
            begin
                {200, Headers, Body} = page(Port, accepting(Encoding)),
                ETag = header(~"etag", Headers),
                %% Strong ones, and each finds its own again, by GET and HEAD.
                ?assertMatch(<<$", _/binary>>, ETag),
                [
                    begin
                        {304, Got, ~""} = request(Port, Method, ~"/page.css", [
                            {~"if-none-match", ETag} | accepting(Encoding)
                        ]),
                        ?assertEqual(ETag, header(~"etag", Got)),
                        ?assertEqual(~"accept-encoding", header(~"vary", Got))
                    end
                 || Method <- [~"GET", ~"HEAD"]
                ],
                ETag
            end
         || {Encoding, Body} <- [{none, ?PLAIN}, {~"br", ?BR}, {~"gzip", ?GZ}]
        ],
        ?assertEqual(3, length(lists:usort(Tags)))
    end).

%% The client has the page in another encoding than it would get, so it gets the
%% page. That is also what a client sees once that has a compressed file from
%% before the tags were apart, under the tag of the plain one. The date it sends
%% beside the tag is the same for all and says nothing.
a_tag_of_another_encoding_is_no_match(Config) ->
    with_page(Config, fun(Port) ->
        Encodings = [{none, ?PLAIN}, {~"br", ?BR}, {~"gzip", ?GZ}],
        {200, Plain, _} = page(Port, []),
        Date = {~"if-modified-since", header(~"last-modified", Plain)},
        [
            begin
                Held = etag_of(Port, ~"/page.css", accepting(Holds)),
                Asked = [{~"if-none-match", Held}, Date | accepting(Accepts)],
                {200, Headers, Got} = page(Port, Asked),
                ?assertEqual({Holds, Accepts, Body}, {Holds, Accepts, Got}),
                ?assertNotEqual(Held, header(~"etag", Headers))
            end
         || {Holds, _} <- Encodings, {Accepts, Body} <- Encodings, Holds =/= Accepts
        ],
        %% The date alone still counts, and the answer names the tag it is about.
        [
            begin
                {304, Headers, ~""} = page(Port, [Date | accepting(Accepts)]),
                ?assertEqual(
                    etag_of(Port, ~"/page.css", accepting(Accepts)), header(~"etag", Headers)
                )
            end
         || {Accepts, _} <- Encodings
        ]
    end).

%% Compressed anew at another level, say: other bytes for the same original. Also
%% for a sibling that is a symlink, whose tag comes from the file it leads to.
a_sibling_that_changes_gets_another_tag(Config) ->
    ok = file:write_file(file(Config, "again.css"), ?PLAIN),
    ok = file:write_file(file(Config, "again.css.br"), ?BR),
    ok = file:write_file(file(Config, "target.gz"), ?GZ),
    ok = file:make_symlink("target.gz", file(Config, "again.css.gz")),
    Port = start_static(#{dir => file(Config, "")}, []),
    Tags = fun() ->
        [etag_of(Port, ~"/again.css", accepting(E)) || E <- [none, ~"br", ~"gzip"]]
    end,
    [Plain, Br, Gz] = Tags(),
    ok = file:write_file(file(Config, "again.css.br"), <<?BR/binary, "more">>),
    ok = file:write_file(file(Config, "target.gz"), <<?GZ/binary, "more">>),
    [Plain, Br1, Gz1] = Tags(),
    ?assertEqual(5, length(lists:usort([Plain, Br, Gz, Br1, Gz1]))).

%% RFC 9110 §13.1.2 and §13.1.3.
if_none_match_as_the_rfc_has_it(Config) ->
    with_page(Config, fun(Port) ->
        ETag = etag_of(Port, ~"/page.css", []),
        Future = {~"if-modified-since", ~"Fri, 01 Jan 2100 00:00:00 GMT"},
        [
            ?assertMatch(
                {Value, {Status, _, _}}, {Value, page(Port, [{~"if-none-match", Value}, Future])}
            )
         || {Status, Value} <- [
                {304, ETag},
                %% A proxy that compresses on its way makes the tag weak.
                {304, <<"W/", ETag/binary>>},
                {304, <<"\"other\", ", ETag/binary>>},
                {304, ~"*"},
                {200, ~"\"other\""},
                {200, ~"other"}
            ]
        ]
    end).

%% A part is only sent to a client that holds a part of the same bytes.
if_range_with_the_tag_of_the_plain_file(Config) ->
    with_page(Config, fun(Port) ->
        {200, Headers, _} = page(Port, []),
        Plain = header(~"etag", Headers),
        Br = etag_of(Port, ~"/page.css", accepting(~"br")),
        Range = {~"range", ~"bytes=0-4"},
        [
            begin
                {Got, _, Body} = page(Port, [Range, {~"if-range", Value} | accepting(Encoding)]),
                ?assertEqual({Value, Encoding, Want}, {Value, Encoding, {Got, Body}})
            end
         || {Value, Encoding, Want} <- [
                {Plain, none, {206, ~"plain"}},
                {Plain, ~"br", {206, ~"plain"}},
                {header(~"last-modified", Headers), ~"br", {206, ~"plain"}},
                %% It holds a part of the compressed file, or of an older one.
                {Br, ~"br", {200, ?BR}},
                {Br, none, {200, ?PLAIN}},
                {~"\"older\"", ~"br", {200, ?BR}},
                {<<"W/", Plain/binary>>, none, {200, ?PLAIN}},
                {~"Wed, 01 Jan 2020 00:00:00 GMT", none, {200, ?PLAIN}}
            ]
        ],
        %% Without `If-Range` as before.
        ?assertMatch({206, _, ~"plain"}, page(Port, [Range | accepting(~"br")])),
        %% Nothing without a `Range` to go with it.
        ?assertMatch({200, _, ?BR}, page(Port, [{~"if-range", Plain} | accepting(~"br")]))
    end).

file_route_carries_cache_control_and_mime_types(Config) ->
    Port = start([
        {~"/scene", roadrunner_static, #{
            file => list_to_binary(file(Config, "scene.glb")),
            cache_control => ~"public, max-age=60",
            mime_types => #{~".GLB" => ~"model/gltf-binary"}
        }}
    ]),
    {200, Headers, ~"glTF"} = http_get(Port, ~"/scene"),
    ?assertEqual(~"model/gltf-binary", header(~"content-type", Headers)),
    ?assertEqual(~"public, max-age=60", header(~"cache-control", Headers)).

file_route_follows_a_symlinked_file(Config) ->
    %% The link points outside its directory: a `dir` route's default policy
    %% would refuse it, a `file` route serves what the operator named.
    Port = start([{~"/link", roadrunner_static, #{file => file(Config, "link.txt")}}]),
    ?assertMatch({200, _, ~"outside the files dir"}, http_get(Port, ~"/link")).

links_resolve_in_a_latin1_vm(Config) ->
    %% A VM started without a locale reads file names as latin1. A link's
    %% target is the bytes on disk there too, not their UTF-8 form, which
    %% may name another file.
    Dir = list_to_binary(file(Config, "latin1")),
    ok = filelib:ensure_dir(filename:join(Dir, ~"x")),
    Name = <<"n", 16#E8>>,
    ok = file:make_symlink(file(Config, "../outside.txt"), filename:join(Dir, Name)),
    ok = file:write_file(filename:join(Dir, <<"n", 16#C3, 16#A8>>), ~"another file"),
    ok = file:make_symlink(Name, filename:join(Dir, ~"escapes")),
    ok = file:write_file(filename:join(Dir, <<"i", 16#E8>>), ~"inside"),
    ok = file:make_symlink(<<"i", 16#E8>>, filename:join(Dir, ~"stays")),
    {ok, Peer, _Node} = peer:start_link(#{
        connection => standard_io,
        args => ["+fnl", "-pa", filename:join(code:lib_dir(roadrunner), "ebin")]
    }),
    try
        latin1 = peer:call(Peer, file, native_name_encoding, []),
        Req = #{
            method => ~"GET",
            headers => [],
            state => peer:call(Peer, roadrunner_static, init_route, [#{dir => Dir}])
        },
        Handle = fun(Path) ->
            {Response, _} = peer:call(Peer, roadrunner_static, handle, [
                Req#{bindings => #{~"path" => [Path]}}
            ]),
            Response
        end,
        ?assertMatch({404, _, _}, Handle(~"escapes")),
        ?assertMatch({sendfile, 200, _, {_, 0, 6}}, Handle(~"stays"))
    after
        peer:stop(Peer)
    end.

only_get_and_head_are_answered(Config) ->
    %% A file has no other method, so a route limited to `GET` above a
    %% wider static one is not got around with another.
    Req = #{headers => [], state => roadrunner_static:init_route(#{dir => file(Config, "")})},
    Handle = fun(Method) ->
        {Response, _} = roadrunner_static:handle(Req#{
            method => Method, bindings => #{~"path" => [~"index.html"]}
        }),
        Response
    end,
    ?assertMatch({sendfile, 200, _, _}, Handle(~"GET")),
    ?assertMatch({sendfile, 200, _, _}, Handle(~"HEAD")),
    [
        ?assertMatch({405, [{~"allow", ~"GET, HEAD"} | _], ~""}, Handle(Method))
     || Method <- [~"POST", ~"PUT", ~"DELETE", ~"OPTIONS"]
    ].

a_segment_holding_a_slash_is_not_found(Config) ->
    %% `/css%2Fapp.css`: a `/` in a file's name cannot be, and one that
    %% names a directory spells a path other routes never saw.
    ok = filelib:ensure_dir(file(Config, "css/x")),
    ok = file:write_file(file(Config, "css/app.css"), ~"body{}"),
    Port = start([{~"/*path", roadrunner_static, #{dir => file(Config, "")}}]),
    ?assertMatch({200, _, ~"body{}"}, http_get(Port, ~"/css/app.css")),
    ?assertMatch({404, _, _}, http_get(Port, ~"/css%2Fapp.css")),
    ?assertMatch({404, _, _}, http_get(Port, ~"/css%2f")).

file_route_caches_its_metadata(Config) ->
    File = list_to_binary(file(Config, "index.html")),
    ok = roadrunner_static:cache_clear(),
    Port = start([{~"/", roadrunner_static, #{file => File, cache_ttl_ms => 60000}}]),
    ?assertMatch({200, _, ~"<h1>Index</h1>"}, http_get(Port, ~"/")),
    ?assertMatch(
        {ok, 14, _, _, _, #{br := _}, _}, roadrunner_static_cache:lookup({File, undefined, follow})
    ),
    %% Served again from the cached metadata.
    ?assertMatch({200, _, ~"<h1>Index</h1>"}, http_get(Port, ~"/")),
    ok = roadrunner_static:cache_clear().

file_route_answers_404_when_missing(Config) ->
    Port = start([
        {~"/gone", roadrunner_static, #{file => file(Config, "missing.html")}},
        %% A directory is not a file to serve either.
        {~"/dir", roadrunner_static, #{file => ?config(files, Config)}},
        %% A `dir` route without a `*path` wildcard names the directory itself.
        {~"/docroot", roadrunner_static, #{dir => ?config(files, Config)}}
    ]),
    ?assertMatch({404, _, _}, http_get(Port, ~"/gone")),
    ?assertMatch({404, _, _}, http_get(Port, ~"/dir")),
    ?assertMatch({404, _, _}, http_get(Port, ~"/docroot")).

priv_file_route_serves_its_file(_Config) ->
    Port = start([
        {~"/robots.txt", roadrunner_static, #{file => {priv, rr_static_app, ~"static/robots.txt"}}}
    ]),
    {200, Headers, Body} = http_get(Port, ~"/robots.txt"),
    ?assertEqual(~"User-agent: *", Body),
    ?assertEqual(~"text/plain; charset=utf-8", header(~"content-type", Headers)).

bad_options_stop_the_listener_from_starting(_Config) ->
    process_flag(trap_exit, true),
    Cases = [
        {#{dir => ~"/x", typo => 1}, {unknown_static_opt, typo}},
        {#{dir => ~"/x", file => ~"/x/a"}, {static_opt_conflict, dir, file}},
        {#{}, {missing_static_opt, dir_or_file}},
        {#{dir => {priv, rr_no_such_app, ~"x"}}, {static_app_not_found, dir, rr_no_such_app}},
        {#{dir => 42}, {invalid_static_opt, dir, 42}},
        {#{file => ~"/x/a", symlink_policy => follow}, {static_opt_conflict, file, symlink_policy}},
        {#{dir => ~"/x", cache_control => 1}, {invalid_static_opt, cache_control, 1}},
        {#{dir => ~"/x", symlink_policy => folow}, {invalid_static_opt, symlink_policy, folow}},
        {#{dir => ~"/x", cache_ttl_ms => -5}, {invalid_static_opt, cache_ttl_ms, -5}},
        {#{dir => ~"/x", mime_types => [bad]}, {invalid_static_opt, mime_types, [bad]}}
    ],
    [
        ?assertMatch(
            {error, {{init_route_failed, ~"/s/*path", roadrunner_static, Reason}, _}},
            roadrunner_listener:start_link(?MODULE, #{
                port => 0, routes => [{~"/s/*path", roadrunner_static, Opts}]
            })
        )
     || {Opts, Reason} <- Cases
    ],
    %% The single-handler form runs the same check.
    ?assertMatch(
        {error, {{init_route_failed, undefined, roadrunner_static, {unknown_static_opt, typo}}, _}},
        roadrunner_listener:start_link(?MODULE, #{
            port => 0, routes => {roadrunner_static, #{dir => ~"/x", typo => 1}}
        })
    ).

%% =============================================================================
%% Helpers
%% =============================================================================

%% A GET of `/`: the status and the body.
get_over(h1_tls, Port, Headers) ->
    {ok, Sock} = ssl:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}, {verify, verify_none}], 5000
    ),
    ok = ssl:send(Sock, [
        ~"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n",
        [[Name, ~": ", Value, ~"\r\n"] || {Name, Value} <- Headers],
        ~"\r\n"
    ]),
    [<<"HTTP/1.1 ", Status:3/binary, _/binary>>, Body] = binary:split(
        ssl_recv_all(Sock, <<>>), ~"\r\n\r\n"
    ),
    {binary_to_integer(Status), Body};
get_over(h3, Port, Headers) ->
    {ok, Conn} = roadrunner_quic_test_h3:connect("127.0.0.1", Port),
    {ok, Id} = roadrunner_quic_test_h3:open_request(
        Conn,
        [
            {~":method", ~"GET"},
            {~":scheme", ~"https"},
            {~":authority", ~"localhost"},
            {~":path", ~"/"}
            | Headers
        ],
        true
    ),
    {Status, _, Body} = roadrunner_quic_test_h3:collect(Conn, Id),
    _ = roadrunner_quic_test_h3:close(Conn),
    {Status, Body};
get_over(Protocol, Port, Headers) ->
    {ok, Conn} = roadrunner_bench_client:open("127.0.0.1", Port, Protocol),
    {ok, Status, _, Body, Conn1} = roadrunner_bench_client:request(
        Conn, ~"GET", ~"/", Headers, ~""
    ),
    _ = roadrunner_bench_client:close(Conn1),
    {Status, Body}.

ssl_recv_all(Sock, Acc) ->
    case ssl:recv(Sock, 0, 5000) of
        {ok, Data} -> ssl_recv_all(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.

start(Routes) ->
    start(Routes, #{}).

start(Routes, Opts) ->
    {ok, _} = roadrunner_listener:start_link(?MODULE, Opts#{port => 0, routes => Routes}),
    roadrunner_listener:port(?MODULE).

file(Config, Name) ->
    filename:join(?config(files, Config), Name).

http_get(Port, Path) ->
    request(Port, ~"GET", Path, []).

%% One HTTP/1.1 exchange on its own connection: `{Status, Headers, Body}` with
%% lowercased header names.
request(Port, Method, Path, Headers) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(Sock, [
        Method,
        ~" ",
        Path,
        ~" HTTP/1.1\r\nhost: x\r\nconnection: close\r\n",
        [[Name, ~": ", Value, ~"\r\n"] || {Name, Value} <- Headers],
        ~"\r\n"
    ]),
    Reply = recv_until_closed(Sock, <<>>),
    ok = gen_tcp:close(Sock),
    [Head, Body] = binary:split(Reply, ~"\r\n\r\n"),
    [<<"HTTP/1.1 ", Status:3/binary, _/binary>> | Lines] = binary:split(Head, ~"\r\n", [global]),
    {binary_to_integer(Status), [parse_header(Line) || Line <- Lines], Body}.

parse_header(Line) ->
    [Name, Value] = binary:split(Line, ~": "),
    {roadrunner_bin:ascii_lowercase(Name), Value}.

header(Name, Headers) ->
    {Name, Value} = lists:keyfind(Name, 1, Headers),
    Value.

recv_until_closed(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_until_closed(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.
