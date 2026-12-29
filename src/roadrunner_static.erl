-module(roadrunner_static).
-moduledoc """
Built-in static file handler.

A route serves either a directory or a single file. For a directory, give
`dir` and end the route's path in a `*path` wildcard, which carries the
file's path under `dir`:

```
{~"/static/*path", roadrunner_static, #{dir => ~"/var/www"}}
```

For one file, give `file`. The route needs no wildcard, and every request
it answers gets that file:

```
{~"/favicon.ico", roadrunner_static, #{file => ~"/var/www/favicon.ico"}}
```

Both read the file from disk, set `Content-Type` from its extension, and
answer 404 when the file is missing (or is not a regular file). A
directory route also answers 404 for any path that contains `..`, or a
`%2F` in one of its segments. Only `GET` and `HEAD` are answered; any
other method gets a 405. Every other feature below works the same way in
both modes.

A directory route serves every file under `dir`, the ones whose name
starts with a dot (`.env`, `.git/config`) included: keep what is not
public out of it. For `X-Content-Type-Options: nosniff`, which files
uploaded by users need, add `m:roadrunner_security_headers` to the route.

## Options

The route's state is a map of `t:opts/0`:

- `dir` or `file` (exactly one is required): a path, as a binary or a
  string, or `{priv, App, SubPath}`
- `cache_control`: a `Cache-Control` value (see below)
- `symlink_policy`: `refuse_escapes`, `follow` or `refuse` (directory
  routes only, see below)
- `cache_ttl_ms`: a non-negative integer or `infinity` (see below)
- `cache_max_bytes` and `cache_max_file_size`: how much of its files a
  route with `cache_ttl_ms` holds in memory (see below)
- `mime_types`: extra or replacement content types (see below)

The options are checked once, when the listener starts (and again on
`roadrunner_listener:reload_routes/2`), by the handler's
`init_route/1`. An unknown key, a value of the wrong shape, both or
neither of `dir` and `file`, or an application `code:priv_dir/1` does not
know stops the listener from starting with an error naming the option
(see `init_route/1`), instead of failing a request later.

A relative path is made absolute against the working directory at that
point. `{priv, App, SubPath}` is `SubPath` under the application's
`priv` directory, looked up once, so a release can serve the assets it
ships without building the path itself:

```
{~"/assets/*path", roadrunner_static, #{dir => {priv, my_app, ~"static"}}},
{~"/robots.txt", roadrunner_static, #{file => {priv, my_app, ~"robots.txt"}}}
```

## Content-Type

The extension is matched without regard to case, so `logo.PNG` is served
as `image/png`. The built-in table covers the common web types:

- Documents and code: `.html` and `.htm` (`text/html`), `.css`, `.js` and
  `.mjs` (`text/javascript`), `.json` and `.map` (`application/json`),
  `.webmanifest` (`application/manifest+json`), `.xml`
  (`application/xml`), `.txt`, `.csv`, `.md`, `.vtt`, `.wasm`
  (`application/wasm`), `.pdf`, `.zip`
- Images: `.png`, `.apng`, `.jpg`, `.jpeg`, `.gif`, `.webp`, `.avif`,
  `.bmp`, `.svg` (`image/svg+xml`), `.ico` (`image/x-icon`)
- Fonts: `.woff`, `.woff2`, `.ttf`, `.otf` (`font/*`)
- Audio and video: `.mp3` (`audio/mpeg`), `.m4a` (`audio/mp4`), `.ogg`
  (`audio/ogg`), `.wav` (`audio/wav`), `.mp4` (`video/mp4`), `.webm`
  (`video/webm`)

The `text/*` types carry `; charset=utf-8`. Any other extension, and a
file with none, is served as `application/octet-stream`.

`#{mime_types => #{Ext => ContentType}}` adds types to the table or
replaces built-in ones for this route. `Ext` is the extension with its
leading dot and `ContentType` is the header value, sent verbatim:

```
{~"/static/*path", roadrunner_static, #{
    dir => ~"/var/www",
    mime_types => #{
        ~".glb" => ~"model/gltf-binary",
        ~".txt" => ~"text/plain; charset=iso-8859-1"
    }
}}
```

Each key must start with `.` and each value must be a binary. Keys are
matched without regard to case, like the file's extension: `~".glb"` and
`~".GLB"` both match `scene.glb` and `scene.GLB`. Two keys that differ
only in case are refused. The route's types are merged into the built-in
table when the listener starts, so a request does one lookup. A `file`
route looks its type up once, then.

## Range requests

A `Range` header with one byte range gets that range (`206`), or `416`
when no byte of the file falls in it. A header with more than one range
gets the whole file (`200`), as RFC 9110 §14.2 allows a server to ignore
`Range`: no `multipart/byteranges` response is built, so many or
overlapping ranges cannot make a response larger than the file. On plain
TCP a file over 16 KB goes out with `sendfile`, so the connection holds
none of it in memory. A smaller one goes out with the response head in one
write. Without the metadata cache below it is also read in one step, right
after its size was looked up; with it, it comes from memory.

A `HEAD` with a `Range` gets the `200` of the whole file, as ranges are defined
for `GET` alone (RFC 9110 §14.2). The `200` to any `HEAD` says
`Accept-Ranges: bytes`, so a client can still ask that way whether it may fetch
a file in parts.

## Precompressed-sibling serving

When a request's `Accept-Encoding` opts into a compressed encoding
and the requested file has a matching precompressed sibling on disk,
the sibling is served verbatim with the corresponding
`Content-Encoding` plus `Vary: Accept-Encoding`. This matches nginx's
`gzip_static on` behaviour and lets operators pre-compress build
assets once instead of paying the compression cost per request.

Two encodings are negotiated, brotli first:

- `Accept-Encoding: br` with a `<file>.br` sibling on disk →
  `Content-Encoding: br`
- `Accept-Encoding: gzip` with a `<file>.gz` sibling on disk →
  `Content-Encoding: gzip`

Brotli wins when the client accepts both and the `.br` sibling
exists; gzip is the fallback. With neither sibling on disk (or
neither encoding accepted) the raw file is served. Roadrunner never
compresses on the fly — it only `sendfile`s a sibling an operator
placed on disk, so there is no brotli or gzip codec dependency.

The raw `200`, the `206` and the `304` of such a file have
`Vary: Accept-Encoding` as well, so a shared cache does not give one
client's variant to all. To spare a look at the disk on each request, this
goes by the content type: files of a type worth compressing (`text/*`, JSON,
JavaScript, XML, SVG, WebAssembly, and uncompressed fonts and images) say it
with or without a sibling. Any other type says it only with the metadata
cache below, which knows the siblings, so turn that on for a `.br` or `.gz`
beside, say, a `.glb`.

`Accept-Encoding` is matched via plain substring (`br`, `gzip`)
rather than full RFC 9110 §12.5.3 qvalue ranking. Browsers and
clients that reach the static path send these tokens plainly.

Each variant has an ETag of its own, made from its own size and mtime: a
strong tag names one sequence of bytes. `If-None-Match` is compared with the
one of the variant that would go out, and `If-Modified-Since` counts only
without it. A `Range` request disables the precompressed path on that
request — byte offsets over a compressed representation have subtle
semantics and the simple "Range wins" rule matches what nginx does.
With an `If-Range` that is neither the original's ETag nor its
`Last-Modified`, the `Range` is ignored: the client gets the whole file, in the
encoding it accepts, and never a part that does not fit what it holds.
The `Content-Type` always reflects the original file's extension,
not the sibling's.

## Cache-Control

`#{cache_control => Value}` sets a `Cache-Control` response header,
verbatim, on every cacheable response for the file — the `200` (full
file and any precompressed sibling), the `206` range, and the
`304 Not Modified`. A `404` or a `416` never carries it, so a missing
file or an unsatisfiable range is never marked cacheable.

The value is an opaque binary the operator controls in full —
roadrunner does not parse, validate, or merge directives. This mirrors
nginx's `add_header Cache-Control`, where the operator writes the exact
directive string.

The option is off by default. With no `cache_control` key the responses
are byte-for-byte what they are without it, carrying no `Cache-Control`
header at all. `ETag` and `Last-Modified` only enable conditional
revalidation — a follow-up request that may come back `304` — whereas
`Cache-Control` is what lets a browser or a CDN reuse the resource from
its own cache without contacting the server at all.

A typical value for content-hashed build assets:

```
{~"/static/*path", roadrunner_static, #{
    dir => ~"/var/www",
    cache_control => ~"public, max-age=31536000, immutable"
}}
```

`max-age` caps how many seconds a cache may reuse the response,
`immutable` tells browsers not to revalidate during that window, and
`public` lets shared caches such as CDNs and proxies store it.

## Symlink policy

`#{symlink_policy => Policy}` (default `refuse_escapes`) controls
how symlinks inside the docroot of a `dir` route are handled. The policy applies to
every part of the requested path below `dir`, the directories included, and to
the precompressed sibling served in a file's place.

- `refuse_escapes` (default) — symlinks that stay inside `dir` are
  followed; symlinks that leave it (e.g. an absolute target like
  `/etc/passwd`, or a relative target whose `..` segments climb past
  `dir`) return 404, even if the target leads back in. An absolute
  target counts as inside when it starts with `dir` as configured, so
  with a `dir` that is itself behind a symlink, link to files in it by
  relative targets. Every link of a chain is checked, so a link to an
  in-docroot link that points outside is refused too. Stricter than nginx/Apache defaults
  but matches what an operator typically wants for a public
  docroot.
- `follow` — every symlink is followed regardless of where it
  points (nginx `disable_symlinks off` equivalent). Use only when
  the docroot's filesystem permissions prevent untrusted writes.
- `refuse` — every symlink returns 404, even safe in-docroot ones.

A `file` route always follows its file when it is a symlink, wherever the
link points: the operator named that path, and no request can choose
another one, so there is nothing to escape. Setting `symlink_policy` on a
`file` route is refused when the listener starts, since it would have no
effect.

## Metadata cache

`#{cache_ttl_ms => N}` caches the `stat` result (size, mtime) for
each regular file in a node-global ETS table for `N` milliseconds. Hot
paths skip the per-request `read_link_info` syscall after the
first hit. A path that goes through a symlink bypasses the cache,
because the policy gate needs the un-followed lookup (a `file`
route's symlinked file too); with `follow`, only a symlinked file
does. Routes share an entry only when their `dir` and policy are the
same.

The default is `0` (disabled). Enabling the cache assumes files
are **immutable during the TTL window**: a file held in memory (see
below) is served as it was, and one that is not has the cached `size`
in its `Content-Length` header while its bytes are read fresh from
disk, so a file replaced or resized mid-window produces a
length / body mismatch (truncated or short response). Safe for
deploy-then-restart workflows with versioned-by-hash assets;
unsafe for mutable files (user uploads, dev hot-reload).

Set to a positive integer to opt in (e.g., `cache_ttl_ms => 1000`),
or `infinity` for "cache for the lifetime of the listener; only a
listener restart re-stats". nginx's `open_file_cache` makes the same
trade-off and is also off by default.

Call `roadrunner_static:cache_clear/0` to flush every cached entry
without a listener restart — useful after a deploy that swaps files
under an `infinity` (or long) TTL.

When an entry's time is over, one request looks the file up again, and
others for the same file wait for that one.

## Files in memory

A route with `cache_ttl_ms` also holds its small files in memory, so a
request for one does not go to the disk at all. Two options size that:

- `cache_max_bytes` (default 33554432, 32 MB): the route reads another
  file into memory only while the files the node holds, those of all
  routes together, stay within this many bytes. `0` holds none: the route
  then caches metadata only
- `cache_max_file_size` (default 65536, 64 KB): the largest file it holds.
  Larger ones are read from the disk for each request

Neither is accepted without `cache_ttl_ms`.

A file is held from the first `GET` for all of it until its `cache_ttl_ms`
is over, and then read again, whatever its size and mtime say. A
precompressed sibling is held on its own, beside the original when that is
asked for too. A `HEAD`, a `304` and a range read no file into memory;
a range of a file that is held is cut from there.

Bytes are only held when they are the ones the metadata tells of: the file
has the size and mtime of the lookup before it is read and after. A file
last changed less than 2 seconds ago is not held yet, as a second change
to the same size would not show. Files reached through a symlink are never
held, nor is a precompressed sibling that is one.

Requests that need the same file wait for the one that reads it, however
long the disk takes.

When there is no room, files are served from the disk, and none is dropped
for another. What expired makes room within about 10 seconds. With
`infinity` files stay until `roadrunner_static:cache_clear/0`, also those
that were deleted or replaced on the disk, so choose `cache_max_bytes` for
all the files that should be held.

The limit counts each file once, however many responses send it. A
response still on its way to a slow client keeps the bytes it sends until
it is done, also when their time is over, so memory can go beyond the limit
by the files that were replaced or expired while responses with them were
under way. `max_clients` and `send_timeout` bound those.
""".

-behaviour(roadrunner_handler).

-include_lib("kernel/include/file.hrl").

-on_load(init_patterns/0).

-define(COMMA_CP_KEY, {?MODULE, comma_cp}).
-define(DASH_CP_KEY, {?MODULE, dash_cp}).

%% Caching is opt-in: default is `0` (disabled). See `## Metadata cache`
%% in the moduledoc above for when to enable and the trade-offs.
-define(DEFAULT_CACHE_TTL_MS, 0).
%% With it, the most bytes of files the node holds in memory, and the largest
%% file it holds. See `## Files in memory` there.
-define(DEFAULT_CACHE_MAX_BYTES, 33_554_432).
-define(DEFAULT_CACHE_MAX_FILE_SIZE, 65_536).
%% How old a file's last change must be, in seconds, for its bytes to be held:
%% a second change within the same second, to the same size, does not show.
-define(SETTLED_AFTER, 2).
%% The most symlinks the `refuse_escapes` check follows in a leaf's chain,
%% the kernel's own limit (Linux `MAXSYMLINKS`).
-define(MAX_SYMLINK_HOPS, 40).

-export([init_route/1, handle/1, cache_clear/0]).
%% Exported for direct eunit branch coverage of the extension lookup.
-export([content_type_for/2]).
%% The same for a file that changes while it is read, which no test can time.
-export([unchanged/5]).

-export_type([opts/0, path/0, state/0, siblings/0, sibling_mtime/0]).

%% Every option `init_route/1` accepts.
-define(OPTS, [
    dir,
    file,
    cache_control,
    symlink_policy,
    cache_ttl_ms,
    cache_max_bytes,
    cache_max_file_size,
    mime_types
]).

-doc """
The route state `roadrunner_static` takes, checked when the routes compile
(see the moduledoc for each option). Exactly one of `dir` and `file` is
required.
""".
-type opts() :: #{
    dir => path(),
    file => path(),
    cache_control => binary(),
    symlink_policy => follow | refuse | refuse_escapes,
    cache_ttl_ms => timeout(),
    cache_max_bytes => non_neg_integer(),
    cache_max_file_size => pos_integer(),
    mime_types => #{binary() => binary()}
}.

-doc """
Where `dir` or `file` points: a path, as a binary or a string, or
`{priv, App, SubPath}` for `SubPath` under `code:priv_dir(App)`. A
relative path is made absolute against the working directory when the
routes compile.
""".
-type path() :: file:name_all() | {priv, App :: atom(), SubPath :: file:name_all()}.

%% The checked options `init_route/1` builds and `handle/1` reads per request.
%% `path` is the absolute docroot (`dir`) or file (`file`), `root` the docroot
%% with a trailing `/` for the symlink check (`undefined` for a file). `types`
%% is `builtin` for the built-in table, the built-in table merged with the
%% route's `mime_types`, or, for a file, its `Content-Type` already looked up.
%% `builtin` keeps the table a literal instead of a copy in every state.
-record(static, {
    mode :: dir | file,
    path :: binary(),
    root :: binary() | undefined,
    types :: builtin | #{binary() => binary()} | binary(),
    cache_control :: binary() | undefined,
    symlink_policy :: follow | refuse | refuse_escapes,
    cache_ttl_ms :: timeout(),
    cache_max_bytes :: non_neg_integer(),
    cache_max_file_size :: pos_integer()
}).

%% What a request knows of a file from the metadata cache.
-record(cached, {
    key :: roadrunner_static_cache:key(),
    generation :: roadrunner_static_cache:generation(),
    siblings :: siblings()
}).

-doc """
A route's options once `init_route/1` has checked them: what the handler
reads on each request. Treat as opaque.
""".
-opaque state() :: #static{}.

%% How a request came to know its file: with the cache off, or for a path
%% through a symlink, looked up for this request (the route's state), else from
%% the metadata cache.
-type known() :: #static{} | #cached{}.

-doc """
Precompressed siblings found on disk for a regular file, keyed by
encoding. A key is present only when that sibling is a regular file;
the value is its size in bytes and its mtime (`t:sibling_mtime/0`). `#{}`
means neither sibling exists.
""".
-type siblings() :: #{br | gz => {Size :: non_neg_integer(), Mtime :: sibling_mtime()}}.

-doc """
A precompressed sibling's mtime, marked for one that is a symlink: the mtime is
then that of the file it leads to.
""".
-type sibling_mtime() :: integer() | {linked, integer()}.

%% On the answers for a file that may go out as a precompressed sibling. In
%% lower case it is an entry of HTTP/3's static table.
-define(VARY, {~"vary", ~"accept-encoding"}).

%% Built-in extension to `Content-Type` table, keyed by the lowercased
%% extension with its leading dot. Types are the IANA-registered ones (WHATWG
%% for `.wav` and source maps, which IANA does not cover). Text types carry
%% `charset=utf-8`; JSON and XML types do not, since their encoding is part of
%% the format. `init_route/1` merges a route's `mime_types` over it.
-define(MIME_TYPES, #{
    %% Documents and code
    ~".html" => ~"text/html; charset=utf-8",
    ~".htm" => ~"text/html; charset=utf-8",
    ~".css" => ~"text/css; charset=utf-8",
    ~".js" => ~"text/javascript; charset=utf-8",
    ~".mjs" => ~"text/javascript; charset=utf-8",
    ~".json" => ~"application/json",
    ~".map" => ~"application/json",
    ~".webmanifest" => ~"application/manifest+json",
    ~".xml" => ~"application/xml",
    ~".txt" => ~"text/plain; charset=utf-8",
    ~".csv" => ~"text/csv; charset=utf-8",
    ~".md" => ~"text/markdown; charset=utf-8",
    ~".vtt" => ~"text/vtt; charset=utf-8",
    ~".wasm" => ~"application/wasm",
    ~".pdf" => ~"application/pdf",
    ~".zip" => ~"application/zip",
    %% Images
    ~".png" => ~"image/png",
    ~".apng" => ~"image/apng",
    ~".jpg" => ~"image/jpeg",
    ~".jpeg" => ~"image/jpeg",
    ~".gif" => ~"image/gif",
    ~".webp" => ~"image/webp",
    ~".avif" => ~"image/avif",
    ~".bmp" => ~"image/bmp",
    ~".svg" => ~"image/svg+xml",
    ~".ico" => ~"image/x-icon",
    %% Fonts
    ~".woff" => ~"font/woff",
    ~".woff2" => ~"font/woff2",
    ~".ttf" => ~"font/ttf",
    ~".otf" => ~"font/otf",
    %% Audio and video
    ~".mp3" => ~"audio/mpeg",
    ~".m4a" => ~"audio/mp4",
    ~".ogg" => ~"audio/ogg",
    ~".wav" => ~"audio/wav",
    ~".mp4" => ~"video/mp4",
    ~".webm" => ~"video/webm"
}).

-doc """
Check the route's `t:opts/0` when the routes compile (listener start and
`roadrunner_listener:reload_routes/2`) and build the state `handle/1`
serves from: the resolved `dir` or `file`, a `{priv, App, SubPath}` path
looked up once, the `mime_types` keys lowercased and merged into the
built-in table, and for `file` its `Content-Type`. A bad option raises,
which stops the listener from starting:

- `{unknown_static_opt, Key}` for a key that is not an option
- `{invalid_static_opt, Key, Value}` for a value of the wrong shape (for a
  bad `mime_types` entry, `Value` is that `{Ext, ContentType}` entry)
- `{static_app_not_found, Key, App}` when `code:priv_dir(App)` knows no
  such application
- `{static_opt_conflict, dir, file}` when both are set, and
  `{static_opt_conflict, file, symlink_policy}` for a policy on a file route
- `{missing_static_opt, dir_or_file}` when neither is set, and
  `{missing_static_opt, cache_ttl_ms}` for a `cache_max_bytes` or
  `cache_max_file_size` without it
- `{invalid_static_opts, Opts}` when the state is not a map
""".
-spec init_route(opts()) -> state().
init_route(Opts) when is_map(Opts) ->
    ok = check_known_opts(Opts),
    Types = mime_types(Opts),
    CacheControl = cache_control(Opts),
    TtlMs = cache_ttl_ms(Opts),
    MaxBytes = cache_size(cache_max_bytes, 0, ?DEFAULT_CACHE_MAX_BYTES, Opts),
    MaxFileSize = cache_size(cache_max_file_size, 1, ?DEFAULT_CACHE_MAX_FILE_SIZE, Opts),
    case Opts of
        #{dir := _, file := _} ->
            error({static_opt_conflict, dir, file});
        #{dir := Dir} ->
            Path = without_dots(resolve_path(dir, Dir)),
            #static{
                mode = dir,
                path = Path,
                root = docroot(Path),
                types = Types,
                cache_control = CacheControl,
                symlink_policy = symlink_policy(Opts),
                cache_ttl_ms = TtlMs,
                cache_max_bytes = MaxBytes,
                cache_max_file_size = MaxFileSize
            };
        #{file := _, symlink_policy := _} ->
            error({static_opt_conflict, file, symlink_policy});
        #{file := File} ->
            Path = resolve_path(file, File),
            %% The configured file is the operator's own choice, not a path a
            %% request picks, so a symlink there is always followed.
            #static{
                mode = file,
                path = Path,
                root = undefined,
                types = content_type_for(Path, Types),
                cache_control = CacheControl,
                symlink_policy = follow,
                cache_ttl_ms = TtlMs,
                cache_max_bytes = MaxBytes,
                cache_max_file_size = MaxFileSize
            };
        #{} ->
            error({missing_static_opt, dir_or_file})
    end;
init_route(Opts) ->
    error({invalid_static_opts, Opts}).

-doc "Serve the route's file or directory (`roadrunner_handler` callback).".
-spec handle(roadrunner_req:request()) -> roadrunner_handler:result().
handle(#{method := Method} = Req) when Method =:= ~"GET"; Method =:= ~"HEAD" ->
    case roadrunner_req:state(Req) of
        #static{mode = file, path = File} = State ->
            {serve(File, State, Req), Req};
        #static{mode = dir} = State ->
            Segments =
                case roadrunner_req:bindings(Req) of
                    #{~"path" := Path} -> Path;
                    #{} -> []
                end,
            case validate_segments(Segments) of
                ok -> {serve(file_path(Segments, State), State, Req), Req};
                traversal -> {roadrunner_resp:not_found(), Req}
            end
    end;
handle(Req) ->
    {{405, [{~"allow", ~"GET, HEAD"}, {~"content-length", ~"0"}], ~""}, Req}.

%% Serve `FilePath` and add the route's `Cache-Control` where it applies, and for
%% a HEAD that ranges can be had.
-spec serve(binary(), state(), roadrunner_req:request()) -> roadrunner_handler:response().
serve(FilePath, #static{cache_control = CacheControl} = State, Req) ->
    say_accept_ranges(maybe_cache_control(serve_file(FilePath, State, Req), CacheControl), Req).

%% A HEAD gets no 206, so its 200 says that a GET would (RFC 9110 §14.3). A client
%% that is about to fetch a file in parts asks that way.
-spec say_accept_ranges(roadrunner_handler:response(), roadrunner_req:request()) ->
    roadrunner_handler:response().
say_accept_ranges({sendfile, 200, Headers, Spec}, #{method := ~"HEAD"}) ->
    {sendfile, 200, [{~"accept-ranges", ~"bytes"} | Headers], Spec};
say_accept_ranges(Resp, _Req) ->
    Resp.

%% Reject any key that is not an option, so a typo fails at listener start
%% instead of being ignored.
-spec check_known_opts(map()) -> ok.
check_known_opts(Opts) ->
    case maps:keys(maps:without(?OPTS, Opts)) of
        [] -> ok;
        [Key | _] -> error({unknown_static_opt, Key})
    end.

%% The absolute path a `dir` or `file` option names, as a binary. A
%% `{priv, App, SubPath}` path asks `code:priv_dir/1` here, once.
-spec resolve_path(dir | file, term()) -> binary().
resolve_path(Key, {priv, App, SubPath} = Value) when is_atom(App) ->
    case code:priv_dir(App) of
        {error, bad_name} ->
            error({static_app_not_found, Key, App});
        PrivDir ->
            case is_name(SubPath) of
                true -> filename:absname(filename:join(name_to_binary(PrivDir), SubPath));
                false -> error({invalid_static_opt, Key, Value})
            end
    end;
resolve_path(Key, Path) ->
    case is_name(Path) andalso not string:is_empty(Path) of
        true -> filename:absname(name_to_binary(Path));
        false -> error({invalid_static_opt, Key, Path})
    end.

%% A path written as a binary or as a string of characters.
-spec is_name(term()) -> boolean().
is_name(Name) when is_binary(Name) ->
    true;
is_name(Name) when is_list(Name) ->
    io_lib:char_list(Name);
is_name(_Name) ->
    false.

-spec name_to_binary(file:name_all()) -> binary().
name_to_binary(Name) when is_binary(Name) ->
    Name;
name_to_binary(Name) ->
    unicode:characters_to_binary(Name).

-spec cache_control(map()) -> binary() | undefined.
cache_control(#{cache_control := Value}) when is_binary(Value) ->
    Value;
cache_control(#{cache_control := Value}) ->
    error({invalid_static_opt, cache_control, Value});
cache_control(#{}) ->
    undefined.

-spec symlink_policy(map()) -> follow | refuse | refuse_escapes.
symlink_policy(#{symlink_policy := Policy}) when
    Policy =:= follow; Policy =:= refuse; Policy =:= refuse_escapes
->
    Policy;
symlink_policy(#{symlink_policy := Policy}) ->
    error({invalid_static_opt, symlink_policy, Policy});
symlink_policy(#{}) ->
    refuse_escapes.

-spec cache_ttl_ms(map()) -> timeout().
cache_ttl_ms(#{cache_ttl_ms := infinity}) ->
    infinity;
cache_ttl_ms(#{cache_ttl_ms := TtlMs}) when is_integer(TtlMs), TtlMs >= 0 ->
    TtlMs;
cache_ttl_ms(#{cache_ttl_ms := TtlMs}) ->
    error({invalid_static_opt, cache_ttl_ms, TtlMs});
cache_ttl_ms(#{}) ->
    ?DEFAULT_CACHE_TTL_MS.

-spec cache_size(cache_max_bytes | cache_max_file_size, 0 | 1, pos_integer(), map()) ->
    non_neg_integer().
cache_size(Key, Least, Default, Opts) ->
    case Opts of
        #{Key := Bytes, cache_ttl_ms := _} when is_integer(Bytes), Bytes >= Least -> Bytes;
        #{Key := Bytes} when is_integer(Bytes), Bytes >= Least ->
            error({missing_static_opt, cache_ttl_ms});
        #{Key := Bad} ->
            error({invalid_static_opt, Key, Bad});
        #{} ->
            Default
    end.

%% The route's extension table: `builtin` without `mime_types` (or with an
%% empty one), else the built-in table with the route's entries merged over
%% it, so a request looks the extension up once. Keys are lowercased here, as
%% the request's extension is, so `~".GLB"` matches `scene.glb`; two keys
%% that differ only in case are refused rather than one silently winning.
-spec mime_types(map()) -> builtin | #{binary() => binary()}.
mime_types(#{mime_types := Types}) when Types =:= #{} ->
    builtin;
mime_types(#{mime_types := Types}) when is_map(Types) ->
    Lowered = #{lowercase_ext(Ext, Type) => Type || Ext := Type <- Types},
    case map_size(Lowered) =:= map_size(Types) of
        true -> maps:merge(?MIME_TYPES, Lowered);
        false -> error({invalid_static_opt, mime_types, Types})
    end;
mime_types(#{mime_types := Types}) ->
    error({invalid_static_opt, mime_types, Types});
mime_types(#{}) ->
    builtin.

%% One `mime_types` key, lowercased: an extension with its leading dot,
%% mapped to a binary `Content-Type`.
-spec lowercase_ext(term(), term()) -> binary().
lowercase_ext(<<".", _/binary>> = Ext, Type) when is_binary(Type) ->
    roadrunner_bin:ascii_lowercase(Ext);
lowercase_ext(Ext, Type) ->
    error({invalid_static_opt, mime_types, {Ext, Type}}).

-doc """
Drop every cached static-file metadata entry, and every file held in
memory. Pair with
`cache_ttl_ms => infinity` (or any TTL longer than your deploy
cycle) to flush what is stale after replacing files in the
docroot, without restarting the listener.
""".
-spec cache_clear() -> ok.
cache_clear() ->
    roadrunner_static_cache:clear().

%% Prepend the configured `Cache-Control` header to the cacheable
%% responses. `sendfile` responses are the 200 (full file and
%% precompressed sibling) and the 206 range; the only cacheable buffered
%% response is the 304 Not Modified. The 416 and 404 (and any other
%% shape) fall through unchanged so an unsatisfiable range or a missing
%% file is never marked cacheable, and `undefined` (the option unset)
%% returns every response verbatim.
-spec maybe_cache_control(roadrunner_handler:response(), binary() | undefined) ->
    roadrunner_handler:response().
maybe_cache_control(Resp, undefined) ->
    Resp;
maybe_cache_control({sendfile, Status, Headers, FileSpec}, Value) ->
    {sendfile, Status, [{~"cache-control", Value} | Headers], FileSpec};
maybe_cache_control({304, Headers, Body}, Value) ->
    {304, [{~"cache-control", Value} | Headers], Body};
maybe_cache_control(Resp, _Value) ->
    Resp.

-spec serve_file(binary(), state(), roadrunner_req:request()) -> roadrunner_handler:response().
serve_file(FilePath, #static{cache_ttl_ms = 0} = State, Req) ->
    fresh_lookup(FilePath, State, Req);
serve_file(FilePath, State, Req) ->
    Key = cache_key(FilePath, State),
    case roadrunner_static_cache:lookup(Key) of
        {ok, Size, Mtime, ETag, LastMod, Siblings, Gen} ->
            Known = #cached{key = Key, generation = Gen, siblings = Siblings},
            serve_regular_file(FilePath, Size, Mtime, ETag, LastMod, Known, Req);
        miss ->
            fresh_lookup(FilePath, State, Req);
        expired ->
            look_up_again(Key, FilePath, State, Req)
    end.

%% A file many clients ask for expires for all of them at once: one request
%% looks it up again, and the others wait for that. One that finds nothing then
%% (the file is gone, say) looks for itself.
-spec look_up_again(
    roadrunner_static_cache:key(), binary(), state(), roadrunner_req:request()
) -> roadrunner_handler:response().
look_up_again(Key, FilePath, State, Req) ->
    Claim = roadrunner_static_cache:claim(Key),
    %% Looked for again either way: another request may have been through with
    %% it before this one asked.
    try roadrunner_static_cache:lookup(Key) of
        {ok, Size, Mtime, ETag, LastMod, Siblings, Gen} ->
            Known = #cached{key = Key, generation = Gen, siblings = Siblings},
            serve_regular_file(FilePath, Size, Mtime, ETag, LastMod, Known, Req);
        _ ->
            Response = fresh_lookup(FilePath, State, Req),
            ok = roadrunner_static_cache:forget_expired(Key),
            Response
    after
        ok = done(Claim, Key)
    end.

-spec done(granted | ready, roadrunner_static_cache:claim()) -> ok.
done(granted, What) -> roadrunner_static_cache:done(What);
done(ready, _What) -> ok.

%% What a route may serve at a path depends on its docroot and policy, so
%% they are part of the key.
-spec cache_key(binary(), state()) -> roadrunner_static_cache:key().
cache_key(FilePath, #static{root = Root, symlink_policy = Policy}) ->
    {FilePath, Root, Policy}.

%% Stat the file, populate the cache when applicable, and dispatch on
%% what is there. Used on cache miss and for paths through a symlink (which
%% never cache). A `file` route's policy is `follow`, so a symlinked file is
%% served from its target, uncached like any other.
-spec fresh_lookup(binary(), state(), roadrunner_req:request()) -> roadrunner_handler:response().
fresh_lookup(FilePath, #static{cache_ttl_ms = TtlMs} = State, Req) ->
    case locate(FilePath, State) of
        {direct, Size, Mtime} ->
            ETag = etag(Size, Mtime),
            LastMod = roadrunner_http:format_http_date(Mtime),
            serve_and_maybe_cache(FilePath, Size, Mtime, ETag, LastMod, TtlMs, State, Req);
        {linked, Size, Mtime} ->
            ETag = etag(Size, Mtime),
            LastMod = roadrunner_http:format_http_date(Mtime),
            %% A path through a symlink never caches, so a precompressed
            %% sibling is resolved lazily (stat'd per request, only for an
            %% accepted encoding).
            serve_regular_file(FilePath, Size, Mtime, ETag, LastMod, State, Req);
        none ->
            roadrunner_resp:not_found()
    end.

%% Caching off (non-positive TTL): pass the route's state on, so a
%% precompressed sibling is stat'd per request only for an encoding the client actually accepts,
%% the default-path behaviour, and nothing is cached. Caching on (positive
%% TTL or infinity): stat both siblings once now and cache the full
%% metadata, so every later hit skips both that stat and the
%% ETag/Last-Modified recompute.
-spec serve_and_maybe_cache(
    file:filename_all(),
    non_neg_integer(),
    integer(),
    binary(),
    binary(),
    timeout(),
    state(),
    roadrunner_req:request()
) -> roadrunner_handler:response().
serve_and_maybe_cache(FilePath, Size, Mtime, ETag, LastMod, 0, State, Req) ->
    serve_regular_file(FilePath, Size, Mtime, ETag, LastMod, State, Req);
serve_and_maybe_cache(FilePath, Size, Mtime, ETag, LastMod, TtlMs, State, Req) ->
    Siblings = stat_siblings(FilePath, State),
    Key = cache_key(FilePath, State),
    Gen = roadrunner_static_cache:store(Key, Size, Mtime, ETag, LastMod, Siblings, TtlMs),
    Known = #cached{key = Key, generation = Gen, siblings = Siblings},
    serve_regular_file(FilePath, Size, Mtime, ETag, LastMod, Known, Req).

-spec serve_regular_file(
    file:filename_all(),
    non_neg_integer(),
    integer(),
    binary(),
    binary(),
    known(),
    roadrunner_req:request()
) -> roadrunner_handler:response().
serve_regular_file(FilePath, Size, Mtime, ETag, LastMod, Known, Req) ->
    %% The conditions are about what would go out (RFC 9110 §13.1.2), so that is
    %% chosen first.
    Range = requested_range(Req, ETag, LastMod),
    case chosen_sibling(Range, FilePath, Known, Req) of
        none ->
            case is_cached(Req, ETag, Mtime) of
                true ->
                    not_modified(ETag, LastMod, content_type(FilePath, Req), Known);
                false ->
                    serve_with_range(FilePath, Known, Size, Mtime, ETag, LastMod, Range, Req)
            end;
        {Variant, Encoding, SiblingPath, SiblingSize, SiblingMtime} ->
            SiblingETag = sibling_etag(Variant, SiblingSize, SiblingMtime),
            case is_cached(Req, SiblingETag, Mtime) of
                true ->
                    {304, [{~"etag", SiblingETag}, {~"last-modified", LastMod}, ?VARY], ~""};
                false ->
                    precompressed_response(
                        FilePath,
                        Encoding,
                        source(SiblingPath, Variant, SiblingSize, SiblingMtime, Known, Req),
                        SiblingSize,
                        SiblingETag,
                        LastMod,
                        Req
                    )
            end
    end.

%% No `content-length`: only that of the 200 is allowed (RFC 9110 §8.6), and a
%% `0` is not.
-spec not_modified(binary(), binary(), binary(), known()) -> roadrunner_handler:response().
not_modified(ETag, LastMod, Type, Known) ->
    Headers = [{~"etag", ETag}, {~"last-modified", LastMod}],
    {304, with_vary(Headers, Type, Known), ~""}.

%% The `Range` to serve, `undefined` for none. An `If-Range` that does not name
%% the plain file, which ranges are cut from, says that the client holds a part
%% of something else: an older version, or a compressed one. It then gets all of
%% the file as if it had sent no `Range` (RFC 9110 §13.1.5). The comparison is the
%% strong one, so a weak tag never matches, and a date has to be the very one.
%% Ranges are defined for GET alone, so a HEAD has none (§14.2).
-spec requested_range(roadrunner_req:request(), binary(), binary()) -> binary() | undefined.
requested_range(#{method := ~"HEAD"}, _ETag, _LastMod) ->
    undefined;
requested_range(Req, ETag, LastMod) ->
    case roadrunner_req:header_normalized(~"range", Req) of
        undefined ->
            undefined;
        Range ->
            case roadrunner_req:header_normalized(~"if-range", Req) of
                undefined -> Range;
                ETag -> Range;
                LastMod -> Range;
                _Other -> undefined
            end
    end.

%% Whether the plain file or a precompressed sibling goes out depends on
%% `Accept-Encoding`, so the plain 200, the 206 and the 304 say so too, not only
%% the compressed 200 (RFC 9110 §12.5.5, §15.4.5). Only the disk knows if there
%% is a sibling, and a lookup for each request is too dear for that. So a file
%% of a type that is worth compressing says it with or without one, and any
%% other where the metadata cache knows of one.
-spec with_vary(roadrunner_http:headers(), binary(), known()) -> roadrunner_http:headers().
with_vary(Headers, _Type, #cached{siblings = Siblings}) when map_size(Siblings) > 0 ->
    [?VARY | Headers];
with_vary(Headers, Type, _Known) ->
    case compressible(Type) of
        true -> [?VARY | Headers];
        false -> Headers
    end.

%% By prefix, as a route's own `mime_types` may carry parameters.
-spec compressible(binary()) -> boolean().
compressible(<<"text/", _/binary>>) -> true;
compressible(<<"application/json", _/binary>>) -> true;
compressible(<<"application/javascript", _/binary>>) -> true;
compressible(<<"application/xml", _/binary>>) -> true;
compressible(<<"application/wasm", _/binary>>) -> true;
compressible(<<"image/bmp", _/binary>>) -> true;
compressible(<<"image/x-icon", _/binary>>) -> true;
compressible(<<"font/ttf", _/binary>>) -> true;
compressible(<<"font/otf", _/binary>>) -> true;
%% `image/svg+xml`, `application/manifest+json` and the like.
compressible(Type) -> binary:match(Type, [~"+json", ~"+xml"]) =/= nomatch.

%% The precompressed `<file>.br` / `<file>.gz` sibling to serve, when the client
%% accepts a matching encoding and the sibling is on disk, brotli preferred.
%% `Range` requests get none: byte offsets over a compressed representation have
%% subtle semantics, so we let Range win and serve the raw file.
-spec chosen_sibling(
    binary() | undefined, file:filename_all(), known(), roadrunner_req:request()
) ->
    {br | gz, binary(), binary(), non_neg_integer(), sibling_mtime()} | none.
chosen_sibling(undefined, FilePath, Known, Req) -> choose_sibling(FilePath, Known, Req);
chosen_sibling(_Range, _FilePath, _Known, _Req) -> none.

%% Negotiate which precompressed sibling (if any) to serve. Brotli wins
%% over gzip when the client accepts both and the `.br` sibling exists.
%% Returns `{Variant, ContentEncoding, SiblingPath, SiblingSize,
%% SiblingMtime}` or `none`.
-spec choose_sibling(file:filename_all(), known(), roadrunner_req:request()) ->
    {br | gz, binary(), binary(), non_neg_integer(), sibling_mtime()} | none.
choose_sibling(FilePath, Known, Req) ->
    AcceptEnc = roadrunner_req:header_normalized(~"accept-encoding", Req),
    case try_encoding(FilePath, br, ~"br", AcceptEnc, Known) of
        none -> try_encoding(FilePath, gz, ~"gzip", AcceptEnc, Known);
        Chosen -> Chosen
    end.

%% Resolve one candidate encoding: the client must accept its token and
%% the sibling must be on disk. The `andalso` short-circuits so the uncached
%% path only stats a sibling for an encoding the client
%% accepts. The accept token doubles as the `Content-Encoding` value.
-spec try_encoding(
    file:filename_all(), br | gz, binary(), binary() | undefined, known()
) -> {br | gz, binary(), binary(), non_neg_integer(), sibling_mtime()} | none.
try_encoding(FilePath, Key, Token, AcceptEnc, Known) ->
    case accepts(AcceptEnc, Token) andalso sibling_info(FilePath, Key, Known) of
        false -> none;
        none -> none;
        {Size, Mtime} -> {Key, Token, sibling_path(FilePath, suffix(Key)), Size, Mtime}
    end.

%% Plain substring match of an `Accept-Encoding` token, matching the
%% module's documented simplification over RFC 9110 qvalue ranking.
-spec accepts(binary() | undefined, binary()) -> boolean().
accepts(undefined, _Token) -> false;
accepts(AcceptEnc, Token) -> binary:match(AcceptEnc, Token) =/= nomatch.

%% Size and mtime of a precompressed sibling, or `none` when it is not on
%% disk. The route's state (no-cache / symlink path) stats the sibling now; a
%% cached `siblings()` map already carries them under the encoding key.
-spec sibling_info(file:filename_all(), br | gz, known()) ->
    {non_neg_integer(), sibling_mtime()} | none.
sibling_info(FilePath, Key, #static{} = State) ->
    stat_sibling(sibling_path(FilePath, suffix(Key)), State);
sibling_info(_FilePath, Key, #cached{siblings = Siblings}) ->
    case Siblings of
        #{Key := Info} -> Info;
        _ -> none
    end.

%% Stat both precompressed siblings once for caching: a `siblings()` map
%% carrying the size and mtime of each sibling that is a regular file on disk.
-spec stat_siblings(file:filename_all(), state()) -> siblings().
stat_siblings(FilePath, State) ->
    Base = add_sibling(#{}, br, stat_sibling(sibling_path(FilePath, ~".br"), State)),
    add_sibling(Base, gz, stat_sibling(sibling_path(FilePath, ~".gz"), State)).

%% Insert what is known of a sibling into the siblings map only when on disk.
-spec add_sibling(siblings(), br | gz, {non_neg_integer(), sibling_mtime()} | none) ->
    siblings().
add_sibling(Siblings, _Key, none) -> Siblings;
add_sibling(Siblings, Key, Info) -> Siblings#{Key => Info}.

%% Stat a precompressed sibling path: its byte size and mtime when it is a
%% regular file, `none` otherwise. The file it stands in for was located, so the
%% directories they share are checked, and only a sibling that is itself a
%% symlink has the policy to pass. Such a one is marked, so it is not held.
-spec stat_sibling(binary(), state()) -> {non_neg_integer(), sibling_mtime()} | none.
stat_sibling(Path, State) ->
    case file:read_link_info(Path, [raw, {time, posix}]) of
        {ok, #file_info{type = regular, size = Size, mtime = Mtime}} ->
            {Size, Mtime};
        {ok, #file_info{type = symlink}} ->
            case locate(Path, State) of
                {_Via, Size, Mtime} -> {Size, {linked, Mtime}};
                none -> none
            end;
        _ ->
            none
    end.

-spec suffix(br | gz) -> binary().
suffix(br) -> ~".br";
suffix(gz) -> ~".gz".

-spec sibling_path(file:filename_all(), binary()) -> binary().
sibling_path(FilePath, Suffix) ->
    iolist_to_binary([FilePath, Suffix]).

-spec precompressed_response(
    file:filename_all(),
    binary(),
    roadrunner_transport:source(),
    non_neg_integer(),
    binary(),
    binary(),
    roadrunner_req:request()
) -> roadrunner_handler:response().
precompressed_response(OrigPath, Encoding, Sibling, SiblingSize, ETag, LastMod, Req) ->
    {sendfile, 200,
        [
            {~"content-type", content_type(OrigPath, Req)},
            {~"content-encoding", Encoding},
            {~"content-length", integer_to_binary(SiblingSize)},
            {~"etag", ETag},
            {~"last-modified", LastMod},
            ?VARY
        ],
        {Sibling, 0, SiblingSize}}.

%% All of a file as the connection gets it: `fresh` when its size was looked up
%% for this request, so a small one is read in one step, with its bytes when
%% they are held in memory or can be now, and by its name otherwise
%% (`t:roadrunner_handler:sendfile_spec/0`). A HEAD needs no bytes.
-spec source(
    file:filename_all(),
    roadrunner_static_cache:variant(),
    non_neg_integer(),
    sibling_mtime(),
    known(),
    roadrunner_req:request()
) -> roadrunner_transport:source().
source(Path, _Variant, _Size, _Mtime, #static{}, _Req) ->
    {fresh, Path};
source(Path, Variant, Size, Mtime, Known, #{method := ~"GET"} = Req) ->
    case held(Path, Variant, Known) of
        Path ->
            State = roadrunner_req:state(Req),
            case may_hold(Size, Mtime, State) of
                true -> hold(Path, Variant, Size, Mtime, Known, State);
                false -> Path
            end;
        Held ->
            Held
    end;
source(Path, _Variant, _Size, _Mtime, #cached{}, _Req) ->
    Path.

%% The file with its bytes when they are in memory, else its name.
-spec held(file:filename_all(), roadrunner_static_cache:variant(), #cached{}) ->
    roadrunner_transport:source().
held(Path, Variant, #cached{key = Key, generation = Gen}) ->
    case roadrunner_static_cache:content(Key, Variant, Gen) of
        {ok, Bytes} -> {cached, Path, Bytes};
        miss -> Path
    end.

%% Whether a file's bytes may be held: it is not too large, there is room as
%% far as this process sees (`roadrunner_static_cache:store_content/5`
%% decides), and its last change is long enough ago for another one to show.
%% A symlink's never are: it may lead elsewhere while its bytes are held.
-spec may_hold(non_neg_integer(), sibling_mtime(), state()) -> boolean().
may_hold(_Size, {linked, _Mtime}, #static{}) ->
    false;
may_hold(Size, Mtime, #static{cache_max_bytes = Max, cache_max_file_size = MaxFile}) ->
    Size > 0 andalso Size =< MaxFile andalso
        roadrunner_static_cache:held() + Size =< Max andalso
        Mtime + ?SETTLED_AFTER =< erlang:system_time(second).

%% Read a file to hold it, or wait for the request that is reading it. When
%% that leaves no bytes (no room after all, a file that changed), it is served
%% from the disk as without the cache.
-spec hold(
    file:filename_all(),
    roadrunner_static_cache:variant(),
    pos_integer(),
    integer(),
    #cached{},
    state()
) -> roadrunner_transport:source().
hold(Path, Variant, Size, Mtime, #cached{key = Key} = Known, State) ->
    What = {Key, Variant},
    Claim = roadrunner_static_cache:claim(What),
    try held(Path, Variant, Known) of
        Path when Claim =:= granted ->
            read_to_hold(Path, Variant, Size, Mtime, Known, State);
        Source ->
            Source
    after
        ok = done(Claim, What)
    end.

-spec read_to_hold(
    file:filename_all(),
    roadrunner_static_cache:variant(),
    pos_integer(),
    integer(),
    #cached{},
    state()
) -> roadrunner_transport:source().
read_to_hold(Path, Variant, Size, Mtime, #cached{key = Key, generation = Gen}, State) ->
    case read_unchanged(Path, Size, Mtime) of
        {ok, Bytes} ->
            #static{cache_max_bytes = Max} = State,
            _ = roadrunner_static_cache:store_content(Key, Variant, Gen, Bytes, Max),
            {cached, Path, Bytes};
        changed ->
            ok = roadrunner_static_cache:forget(Key),
            Path
    end.

%% All of a file, if it is the one its metadata tells of: the open file has
%% that size and mtime before it is read and after, and as many bytes. The
%% ETag comes from the metadata, so other bytes must not go out with it.
-spec read_unchanged(file:filename_all(), pos_integer(), integer()) -> {ok, binary()} | changed.
read_unchanged(Path, Size, Mtime) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, File} ->
            Before = file:read_file_info(File, [raw, {time, posix}]),
            Read = file:pread(File, 0, Size + 1),
            After = file:read_file_info(File, [raw, {time, posix}]),
            ok = file:close(File),
            unchanged(Before, Read, After, Size, Mtime);
        {error, _} ->
            changed
    end.

%% The bytes read, if the file was the expected one before and after.
-doc false.
-spec unchanged(
    {ok, file:file_info()} | {error, term()},
    {ok, binary()} | eof | {error, term()},
    {ok, file:file_info()} | {error, term()},
    pos_integer(),
    integer()
) -> {ok, binary()} | changed.
unchanged(
    {ok, #file_info{type = regular, size = Size, mtime = Mtime}},
    {ok, Bytes},
    {ok, #file_info{size = Size, mtime = Mtime}},
    Size,
    Mtime
) when byte_size(Bytes) =:= Size ->
    {ok, Bytes};
unchanged(_Before, _Read, _After, _Size, _Mtime) ->
    changed.

%% Whether the client holds what would go out, of tag `ETag`: `If-None-Match`
%% names it, or, without that header, `If-Modified-Since` is not before the
%% file's mtime. A tag that does not match is the answer: the date beside it must
%% be ignored (RFC 9110 §13.1.3), as it is the same for each encoding.
-spec is_cached(roadrunner_req:request(), binary(), integer()) -> boolean().
is_cached(Req, ETag, Mtime) ->
    case roadrunner_req:header_normalized(~"if-none-match", Req) of
        undefined -> if_modified_since_satisfied(Req, Mtime);
        IfNoneMatch -> roadrunner_etag:if_none_match(IfNoneMatch, ETag)
    end.

-spec if_modified_since_satisfied(roadrunner_req:request(), integer()) -> boolean().
if_modified_since_satisfied(Req, Mtime) ->
    case roadrunner_req:header_normalized(~"if-modified-since", Req) of
        undefined ->
            false;
        Value ->
            case parse_http_date(Value) of
                {ok, Posix} -> Posix >= Mtime;
                error -> false
            end
    end.

%% Branches on the Range header: satisfiable single range → 206,
%% unsatisfiable → 416, anything else (no header, malformed, multi-range)
%% → fall through to a normal 200 with the full body.
-spec serve_with_range(
    file:filename_all(),
    known(),
    non_neg_integer(),
    integer(),
    binary(),
    binary(),
    binary() | undefined,
    roadrunner_req:request()
) -> roadrunner_handler:response().
serve_with_range(FilePath, Known, Size, Mtime, ETag, LastMod, Range, Req) ->
    case parse_range(Range, Size) of
        {range, Start, End} ->
            Source = part_source(FilePath, Known),
            serve_range(FilePath, Source, Size, ETag, LastMod, Start, End, Known, Req);
        unsatisfiable ->
            range_not_satisfiable(Size, ETag, LastMod);
        none ->
            Source = source(FilePath, file, Size, Mtime, Known, Req),
            serve_full_file(FilePath, Source, Size, ETag, LastMod, Known, Req)
    end.

%% A range is cut from the bytes in memory when they are there, and does not
%% have the file read into it.
-spec part_source(file:filename_all(), known()) -> roadrunner_transport:source().
part_source(Path, #static{}) -> Path;
part_source(Path, #cached{} = Known) -> held(Path, file, Known).

%% Returns a `{sendfile, ...}` response so the conn dispatches
%% `file:sendfile/5` (TCP) or a chunked read+send fallback (TLS) — the
%% file body is never copied through the Erlang heap.
-spec serve_full_file(
    file:filename_all(),
    roadrunner_transport:source(),
    non_neg_integer(),
    binary(),
    binary(),
    known(),
    roadrunner_req:request()
) -> roadrunner_handler:response().
serve_full_file(FilePath, Source, Size, ETag, LastMod, Known, Req) ->
    Type = content_type(FilePath, Req),
    Headers = [
        {~"content-type", Type},
        {~"content-length", integer_to_binary(Size)},
        {~"etag", ETag},
        {~"last-modified", LastMod}
    ],
    {sendfile, 200, with_vary(Headers, Type, Known), {Source, 0, Size}}.

%% The `Content-Type` for a file: a `file` route's, looked up once by
%% `init_route/1`, or the extension's in a `dir` route's table.
-spec content_type(file:filename_all(), roadrunner_req:request()) -> binary().
content_type(FilePath, Req) ->
    case roadrunner_req:state(Req) of
        #static{types = Type} when is_binary(Type) -> Type;
        #static{types = Types} -> content_type_for(FilePath, Types)
    end.

%% Look the lowercased extension up in the route's table: the built-in one, or
%% the built-in one with the route's `mime_types` merged over it by
%% `init_route/1`. Either way it is one lookup per request.
-doc false.
-spec content_type_for(file:filename_all(), builtin | #{binary() => binary()}) -> binary().
content_type_for(FilePath, Types) ->
    Ext = roadrunner_bin:ascii_lowercase(iolist_to_binary(filename:extension(FilePath))),
    Table =
        case Types of
            builtin -> ?MIME_TYPES;
            #{} -> Types
        end,
    case Table of
        #{Ext := Type} -> Type;
        #{} -> ~"application/octet-stream"
    end.

%% Strong ETag derived from size + posix mtime — RFC 9110 §8.8.3
%% format: opaque-tag wrapped in double quotes. Two files with the
%% same size and mtime collide; that's intentional (and matches how
%% nginx/apache build their default ETags).
-spec etag(non_neg_integer(), integer()) -> binary().
etag(Size, Mtime) ->
    <<$", (integer_to_binary(Size))/binary, $-, (integer_to_binary(Mtime))/binary, $">>.

%% A precompressed sibling's: a strong tag names one sequence of bytes (RFC 9110
%% §8.8.3.3), so it is made from the sibling's own size and mtime, and the ending
%% keeps it apart from the original's and the other sibling's.
-spec sibling_etag(br | gz, non_neg_integer(), sibling_mtime()) -> binary().
sibling_etag(Variant, Size, {linked, Mtime}) ->
    sibling_etag(Variant, Size, Mtime);
sibling_etag(Variant, Size, Mtime) ->
    Bytes = integer_to_binary(Size),
    Changed = integer_to_binary(Mtime),
    Ending = atom_to_binary(Variant),
    <<$", Bytes/binary, $-, Changed/binary, $-, Ending/binary, $">>.

%% Parse a `Range: bytes=N-M`, `bytes=N-`, or `bytes=-S` header against
%% the file `Size`. `none` means "ignore Range and serve the full body"
%% — used for missing, malformed, multi-range, and other shapes we
%% don't honor (per RFC 9110 §14.1.1: servers MUST ignore unknown
%% range units). `unsatisfiable` triggers a 416.
-spec parse_range(binary() | undefined, non_neg_integer()) ->
    {range, non_neg_integer(), non_neg_integer()} | unsatisfiable | none.
parse_range(undefined, _Size) ->
    none;
parse_range(<<"bytes=", Spec/binary>>, Size) ->
    case binary:match(Spec, persistent_term:get(?COMMA_CP_KEY)) of
        nomatch -> parse_single_range(Spec, Size);
        %% Multi-range — falls back to a 200 with the full body.
        _ -> none
    end;
parse_range(_, _Size) ->
    none.

-spec parse_single_range(binary(), non_neg_integer()) ->
    {range, non_neg_integer(), non_neg_integer()} | unsatisfiable | none.
parse_single_range(Spec, Size) ->
    case binary:split(Spec, persistent_term:get(?DASH_CP_KEY)) of
        [<<>>, SuffixLen] ->
            %% `bytes=-S` — last S bytes.
            case roadrunner_bin:digits_to_integer(SuffixLen) of
                {ok, S} when S > 0, Size > 0 ->
                    Start = max(0, Size - S),
                    {range, Start, Size - 1};
                {ok, _} ->
                    %% Well-formed but unsatisfiable: zero-length suffix
                    %% or empty file.
                    unsatisfiable;
                error ->
                    %% Malformed (non-numeric, signed): per RFC 9110
                    %% §14.2 the server MUST ignore Range.
                    none
            end;
        [StartBin, <<>>] ->
            %% `bytes=N-` — open-ended.
            case roadrunner_bin:digits_to_integer(StartBin) of
                {ok, Start} when Start < Size ->
                    {range, Start, Size - 1};
                {ok, _} ->
                    unsatisfiable;
                error ->
                    none
            end;
        [StartBin, EndBin] ->
            case
                {
                    roadrunner_bin:digits_to_integer(StartBin),
                    roadrunner_bin:digits_to_integer(EndBin)
                }
            of
                {{ok, Start}, {ok, End}} when Start =< End, Start < Size ->
                    {range, Start, min(End, Size - 1)};
                {{ok, _}, {ok, _}} ->
                    unsatisfiable;
                _ ->
                    none
            end;
        _ ->
            none
    end.

-spec serve_range(
    file:filename_all(),
    roadrunner_transport:source(),
    non_neg_integer(),
    binary(),
    binary(),
    non_neg_integer(),
    non_neg_integer(),
    known(),
    roadrunner_req:request()
) -> roadrunner_handler:response().
serve_range(FilePath, Source, Size, ETag, LastMod, Start, End, Known, Req) ->
    Length = End - Start + 1,
    ContentRange = iolist_to_binary([
        ~"bytes ",
        integer_to_binary(Start),
        $-,
        integer_to_binary(End),
        $/,
        integer_to_binary(Size)
    ]),
    Type = content_type(FilePath, Req),
    Headers = [
        {~"content-type", Type},
        {~"content-length", integer_to_binary(Length)},
        {~"content-range", ContentRange},
        {~"etag", ETag},
        {~"last-modified", LastMod}
    ],
    {sendfile, 206, with_vary(Headers, Type, Known), {Source, Start, Length}}.

-spec range_not_satisfiable(non_neg_integer(), binary(), binary()) -> roadrunner_handler:response().
range_not_satisfiable(Size, ETag, LastMod) ->
    %% RFC 9110 §15.5.17: 416 SHOULD include Content-Range with the
    %% total size so clients can recover.
    ContentRange = iolist_to_binary([~"bytes */", integer_to_binary(Size)]),
    {416,
        [
            {~"content-length", ~"0"},
            {~"content-range", ContentRange},
            {~"etag", ETag},
            {~"last-modified", LastMod}
        ],
        ~""}.

%% Reject a path-traversal segment. `roadrunner_router` percent-decodes captured
%% segments, so a single wildcard segment can now carry an embedded `/`, a `..`,
%% or a leading `/`:
%%   - `/static/%2e%2e%2fetc` decodes to one `<<"../etc">>` segment, and
%%   - `/static/%2fetc%2fpasswd` decodes to one absolute `<<"/etc/passwd">>`.
%% An absolute segment is the more dangerous case: `filename:join/1` drops the
%% docroot entirely as soon as a later component is absolute, so the join
%% escapes without ever going through `..`. A `/` inside a segment is in no
%% file's name either, and `private%2fs.txt` would reach a file by a path that
%% the routes in front of this one did not match, so a segment has to be a
%% single name. Empty segments are already stripped by the router.
-spec validate_segments([binary()]) -> ok | traversal.
validate_segments(Segments) ->
    case lists:any(fun segment_traverses/1, Segments) of
        true -> traversal;
        false -> ok
    end.

-spec segment_traverses(binary()) -> boolean().
segment_traverses(Segment) ->
    filename:pathtype(Segment) =/= relative orelse
        Segment =:= ~".." orelse
        filename:split(Segment) =/= [Segment].

%% The path of the validated `Segments` below the docroot: the one
%% `filename:join/1` makes of them, built in one go. That function goes over
%% the whole path again, a byte at a time, for each segment it adds.
-spec file_path([binary()], state()) -> binary().
file_path([], #static{path = Dir}) -> Dir;
file_path(Segments, #static{root = Root}) -> iolist_to_binary([Root | joined(Segments)]).

%% `Segments` with a `/` between them. As in `filename:join/1`, a `.` with
%% more after it is left out.
-spec joined([binary(), ...]) -> iolist().
joined([Segment]) -> [Segment];
joined([~"." | Rest]) -> joined(Rest);
joined([Segment | Rest]) -> [Segment, $/ | joined(Rest)].

%% A path without its `.` segments, which `file_path/2` drops from the
%% paths below it: `dir => ~"."` is the working directory with one at its
%% end.
-spec without_dots(binary()) -> binary().
without_dots(Path) ->
    filename:join([Segment || Segment <- filename:split(Path), Segment =/= ~"."]).

%% The docroot with one `/` at its end, which every path below it starts
%% with (`filename:absname/1` strips trailing slashes, but for `/` itself).
-spec docroot(binary()) -> binary().
docroot(~"/") -> ~"/";
docroot(Path) -> <<Path/binary, $/>>.

%% Find the regular file at `FilePath` under the route's symlink policy:
%% its size and mtime, and whether the path goes through a symlink
%% (`linked`) or not (`direct`). `none` for anything else: no such file, a
%% directory, a symlink the policy refuses.
-spec locate(binary(), state()) -> {direct | linked, non_neg_integer(), integer()} | none.
locate(FilePath, #static{symlink_policy = follow}) ->
    case file:read_link_info(FilePath, [raw, {time, posix}]) of
        {ok, #file_info{type = regular, size = Size, mtime = Mtime}} ->
            {direct, Size, Mtime};
        {ok, #file_info{type = symlink}} ->
            case file:read_file_info(FilePath, [raw, {time, posix}]) of
                {ok, #file_info{type = regular, size = Size, mtime = Mtime}} ->
                    {linked, Size, Mtime};
                _ ->
                    none
            end;
        _ ->
            none
    end;
locate(FilePath, #static{symlink_policy = Policy, root = Root}) ->
    RootSize = byte_size(Root),
    case FilePath of
        <<Root:RootSize/binary, Path/binary>> ->
            walk([], filename:split(Path), Root, Policy, ?MAX_SYMLINK_HOPS, direct);
        _ ->
            %% The docroot itself.
            none
    end.

%% Take the path below `Root` a segment at a time, as the kernel does when
%% it opens the file: a directory is entered, a symlink replaced by its
%% target. `Dir` holds the directories entered so far, the last one first,
%% and none of them is a symlink, so a `..` in a target is the last one
%% dropped, and one with nothing left to drop leaves the docroot.
%%
%% A link swapped in between this walk and the open is not seen. The walk
%% reads a link right after `read_link_info` reported it, so one removed in
%% between crashes and bubbles up as a 500 instead of silently 404ing.
%% More links than the kernel follows (Linux `MAXSYMLINKS`) are refused:
%% opening the file would fail with `ELOOP` anyway.
-spec walk(
    [binary()], [binary()], binary(), refuse | refuse_escapes, non_neg_integer(), direct | linked
) -> {direct | linked, non_neg_integer(), integer()} | none.
walk(_Dir, [], _Root, _Policy, _Hops, _Via) ->
    none;
walk(Dir, [~"." | Rest], Root, Policy, Hops, Via) ->
    walk(Dir, Rest, Root, Policy, Hops, Via);
walk([], [~".." | _], _Root, _Policy, _Hops, _Via) ->
    none;
walk([_ | Dir], [~".." | Rest], Root, Policy, Hops, Via) ->
    walk(Dir, Rest, Root, Policy, Hops, Via);
walk(Dir, [Segment | Rest], Root, Policy, Hops, Via) ->
    Path = below(Root, [Segment | Dir]),
    case file:read_link_info(Path, [raw, {time, posix}]) of
        {ok, #file_info{type = regular, size = Size, mtime = Mtime}} when Rest =:= [] ->
            {Via, Size, Mtime};
        {ok, #file_info{type = directory}} ->
            walk([Segment | Dir], Rest, Root, Policy, Hops, Via);
        {ok, #file_info{type = symlink}} when Policy =:= refuse_escapes, Hops > 0 ->
            {ok, Target} = file:read_link_all(Path),
            follow(raw_name(Target), Dir, Rest, Root, Hops - 1);
        _ ->
            none
    end.

%% Go on from a symlink in `Dir`: a relative target starts there, an
%% absolute one at the docroot it has to be in.
-spec follow(binary(), [binary()], [binary()], binary(), non_neg_integer()) ->
    {linked, non_neg_integer(), integer()} | none.
follow(Target, Dir, Rest, Root, Hops) ->
    RootSize = byte_size(Root),
    case Target of
        <<Root:RootSize/binary, Path/binary>> ->
            walk([], target_segments(Path, Rest), Root, refuse_escapes, Hops, linked);
        <<$/, _/binary>> when <<Target/binary, $/>> =:= Root ->
            %% The docroot itself.
            walk([], Rest, Root, refuse_escapes, Hops, linked);
        <<$/, _/binary>> ->
            none;
        _ ->
            walk(Dir, target_segments(Target, Rest), Root, refuse_escapes, Hops, linked)
    end.

%% A symlink target's segments, then the rest of the path. A `/` at its end
%% makes it a directory, as a `.` segment after it does.
-spec target_segments(binary(), [binary()]) -> [binary()].
target_segments(<<>>, Rest) ->
    Rest;
target_segments(Target, Rest) ->
    case binary:last(Target) of
        $/ -> filename:split(Target) ++ [~"." | Rest];
        _ -> filename:split(Target) ++ Rest
    end.

%% The bytes of a name the file system gave: `file` hands out a string in the
%% VM's file name encoding, or a binary for a name that is not valid in it.
%% A binary path is passed to the kernel as it is.
-spec raw_name(file:name_all()) -> binary().
raw_name(Name) when is_binary(Name) -> Name;
raw_name(Name) -> unicode:characters_to_binary(Name, unicode, file:native_name_encoding()).

%% The path of the segments `Dir`, the last one first, below `Root`.
-spec below(binary(), [binary(), ...]) -> binary().
below(Root, [Segment]) -> <<Root/binary, Segment/binary>>;
below(Root, [Segment | Dir]) -> <<(below(Root, Dir))/binary, $/, Segment/binary>>.

%% Parse an IMF-fixdate header back into a posix timestamp. Returns
%% `error` for any other format (we don't bother with the legacy RFC 850
%% or asctime forms; modern clients all emit IMF-fixdate).
-spec parse_http_date(binary()) -> {ok, integer()} | error.
parse_http_date(<<
    _DayName:3/binary,
    ", ",
    D1,
    D2,
    " ",
    Mon:3/binary,
    " ",
    Y1,
    Y2,
    Y3,
    Y4,
    " ",
    H1,
    H2,
    ":",
    Mi1,
    Mi2,
    ":",
    S1,
    S2,
    " GMT"
>>) ->
    try
        %% Every field is decimal digits only; a `+` or `-` sign makes
        %% the date invalid, so the header is ignored (RFC 9110 §13.1.3).
        {ok, Day} = roadrunner_bin:digits_to_integer(<<D1, D2>>),
        {ok, Year} = roadrunner_bin:digits_to_integer(<<Y1, Y2, Y3, Y4>>),
        {ok, Hour} = roadrunner_bin:digits_to_integer(<<H1, H2>>),
        {ok, Minute} = roadrunner_bin:digits_to_integer(<<Mi1, Mi2>>),
        {ok, Second} = roadrunner_bin:digits_to_integer(<<S1, S2>>),
        Month = month_number(Mon),
        DateTime = {{Year, Month, Day}, {Hour, Minute, Second}},
        Epoch = calendar:datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}}),
        {ok, calendar:datetime_to_gregorian_seconds(DateTime) - Epoch}
    catch
        _:_ -> error
    end;
parse_http_date(_) ->
    error.

%% `maps:get/2` raises `{badkey, _}` on an unknown month abbreviation;
%% the surrounding try/catch in `parse_http_date/1` turns that into
%% the `error` return, which is what we want for malformed input.
month_number(Mon) ->
    maps:get(Mon, #{
        ~"Jan" => 1,
        ~"Feb" => 2,
        ~"Mar" => 3,
        ~"Apr" => 4,
        ~"May" => 5,
        ~"Jun" => 6,
        ~"Jul" => 7,
        ~"Aug" => 8,
        ~"Sep" => 9,
        ~"Oct" => 10,
        ~"Nov" => 11,
        ~"Dec" => 12
    }).

%% `-on_load` callback. Compiles the binary patterns once into
%% `persistent_term` so the hot path reads a constant, not a recompile.
-spec init_patterns() -> ok.
init_patterns() ->
    persistent_term:put(?COMMA_CP_KEY, binary:compile_pattern(~",")),
    persistent_term:put(?DASH_CP_KEY, binary:compile_pattern(~"-")),
    ok.
