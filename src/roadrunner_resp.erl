-module(roadrunner_resp).
-moduledoc """
Convenience builders for the buffered `{Status, Headers, Body}`
triple — one of the shapes a roadrunner handler can return.

Each helper sets `Content-Type` and `Content-Length` so handlers
don't repeat the boilerplate. The generic `body/3,4` builder backs
the typed `text`, `html`, `json`, and `ndjson` helpers and is the
escape hatch for any other media type. Every content builder also
has a variant that takes a `Headers` list, added after the
content-type and content-length (which stay authoritative). Body
framing (`Connection: close`, `Transfer-Encoding`, etc.) is still
the connection layer's job — these helpers only fill in what the
handler can know.

These helpers only construct the buffered form
(`t:buffered_response/0`). Streaming, loop, sendfile, send, and
WebSocket-upgrade handlers build their own tuple directly; see
`t:roadrunner_handler:response/0` for the full union.
""".

-export([
    body/3,
    body/4,
    text/2,
    text/3,
    html/2,
    html/3,
    json/2,
    json/3,
    ndjson/2,
    ndjson/3,
    redirect/2,
    redirect/3,
    add_header/3,
    set_cookie/4,
    no_content/0,
    bad_request/0,
    unauthorized/0,
    forbidden/0,
    not_found/0,
    method_not_allowed/1,
    internal_error/0,
    status/1,
    status/2
]).

-export_type([buffered_response/0]).

-doc "A buffered response, `{Status, Headers, Body}`, as the builders here return it.".
-type buffered_response() :: {roadrunner_http:status(), roadrunner_http:headers(), iodata()}.

-doc """
Generic buffered response — set `Status`, the `Content-Type` header,
a `Content-Length` computed from `Body`, plus any caller `Headers`.

The shared builder behind `text/3`, `html/3`, `json/3`, and
`ndjson/3`, and the escape hatch for any other media type. The
content-type and content-length come first and stay authoritative;
`Headers` are additive.
""".
-spec body(StatusCode :: roadrunner_http:status(), ContentType :: binary(), Body :: iodata()) ->
    buffered_response().
body(Status, ContentType, Body) ->
    body(Status, ContentType, [], Body).

-doc """
Generic buffered response with caller-supplied `Headers`.

Like `body/3` with an extra `Headers` list added after the
content-type and content-length, which stay authoritative.
""".
-spec body(
    StatusCode :: roadrunner_http:status(),
    ContentType :: binary(),
    Headers :: roadrunner_http:headers(),
    Body :: iodata()
) -> buffered_response().
body(Status, ContentType, Headers, Body) ->
    {Status,
        [
            {~"content-type", ContentType},
            {~"content-length", integer_to_binary(iolist_size(Body))}
            | Headers
        ],
        Body}.

-doc "Plain-text response with `text/plain; charset=utf-8`.".
-spec text(StatusCode :: roadrunner_http:status(), Body :: iodata()) -> buffered_response().
text(Status, Body) ->
    text(Status, [], Body).

-doc """
Plain-text response with `text/plain; charset=utf-8` and
caller-supplied `Headers`, added after the content-type and
content-length (which stay authoritative).
""".
-spec text(
    StatusCode :: roadrunner_http:status(),
    Headers :: roadrunner_http:headers(),
    Body :: iodata()
) -> buffered_response().
text(Status, Headers, Body) ->
    body(Status, ~"text/plain; charset=utf-8", Headers, Body).

-doc """
HTML response with `text/html; charset=utf-8`.

The charset suffix is intentional — modern browsers default to
ISO-8859-1 absent an explicit charset in the response header,
which is wrong for ~all current content. To match a server that
emits bare `text/html` (e.g. cowboy's default), override after the
build:

```erlang
roadrunner_resp:add_header(
    roadrunner_resp:html(200, Body), ~"content-type", ~"text/html"
).
```

`add_header/3` prepends, so the bare value wins on header lookup.
""".
-spec html(StatusCode :: roadrunner_http:status(), Body :: iodata()) -> buffered_response().
html(Status, Body) ->
    html(Status, [], Body).

-doc """
HTML response with `text/html; charset=utf-8` and caller-supplied
`Headers`, added after the content-type and content-length (which
stay authoritative).
""".
-spec html(
    StatusCode :: roadrunner_http:status(),
    Headers :: roadrunner_http:headers(),
    Body :: iodata()
) -> buffered_response().
html(Status, Headers, Body) ->
    body(Status, ~"text/html; charset=utf-8", Headers, Body).

-doc """
JSON response — the term is encoded as `json:encode/1` of the standard
library does it, with the same errors, and `Content-Type` is set to
`application/json`.

A list of maps with the same keys, such as the rows of a query, takes less time
than with `json:encode/1`, as the keys are encoded once for the whole list.
""".
-spec json(StatusCode :: roadrunner_http:status(), Term :: term()) -> buffered_response().
json(Status, Term) ->
    json(Status, [], Term).

-doc """
JSON response with caller-supplied `Headers`, added after the
content-type and content-length (which stay authoritative).
""".
-spec json(
    StatusCode :: roadrunner_http:status(),
    Headers :: roadrunner_http:headers(),
    Term :: term()
) -> buffered_response().
json(Status, Headers, Term) ->
    body(Status, ~"application/json", Headers, join(roadrunner_json:encode(Term))).

-doc """
NDJSON response — each item in `Items` is framed as one compact JSON
document on its own line via `roadrunner_ndjson:item/1`, and
`Content-Type` is set to `application/x-ndjson`. The buffered companion
to a `{stream, ...}` handler that pushes `roadrunner_ndjson:item/1` per
line; reach for this when the whole list fits in memory.
""".
-spec ndjson(StatusCode :: roadrunner_http:status(), Items :: [term()]) -> buffered_response().
ndjson(Status, Items) ->
    ndjson(Status, [], Items).

-doc """
NDJSON response with caller-supplied `Headers`, added after the
content-type and content-length (which stay authoritative).
""".
-spec ndjson(
    StatusCode :: roadrunner_http:status(),
    Headers :: roadrunner_http:headers(),
    Items :: [term()]
) -> buffered_response().
ndjson(Status, Headers, Items) when is_list(Items) ->
    Body = join([roadrunner_ndjson:item(Item) || Item <- Items]),
    body(Status, roadrunner_ndjson:content_type(), Headers, Body).

%% The encoder's many small parts as one binary. Left as they are, each step to the
%% socket would walk through them again: for the length and to gather them, over TLS
%% and HTTP/2 once more. A string of over 256 bytes stays the binary it is, so a
%% large one that many responses share, from a cache for example, is not copied for
%% each of them.
-spec join(iodata()) -> iodata().
join(Parts) ->
    case erlang:iolist_to_iovec(Parts) of
        [One] -> One;
        Several -> Several
    end.

-doc """
Redirect response — sets the `Location` header and an empty body.
Use a 3xx status (typically 301, 302, 303, 307, or 308).
""".
-spec redirect(StatusCode :: roadrunner_http:redirect_status(), Location :: binary()) ->
    buffered_response().
redirect(Status, Location) ->
    redirect(Status, [], Location).

-doc """
Redirect response with caller-supplied `Headers`, added after the
`Location` and content-length (which stay authoritative).
""".
-spec redirect(
    StatusCode :: roadrunner_http:redirect_status(),
    Headers :: roadrunner_http:headers(),
    Location :: binary()
) -> buffered_response().
redirect(Status, Headers, Location) when is_binary(Location) ->
    {Status,
        [
            {~"location", Location},
            {~"content-length", ~"0"}
            | Headers
        ],
        ~""}.

-doc """
Prepend a header to an existing response triple.

The header is added to the front of the list — last-write-wins for
any subsequent lookup. `Value` may be iodata; it is flattened into a
binary so the wire encoder doesn't have to.
""".
-spec add_header(buffered_response(), Name :: binary(), Value :: iodata()) -> buffered_response().
add_header({Status, Headers, Body}, Name, Value) when is_binary(Name) ->
    {Status, [{Name, iolist_to_binary(Value)} | Headers], Body}.

-doc """
Add a `Set-Cookie` header to a response — wraps `roadrunner_cookie:serialize/3`
so handlers don't have to.
""".
-spec set_cookie(
    buffered_response(), Name :: binary(), Value :: binary(), roadrunner_cookie:serialize_opts()
) ->
    buffered_response().
set_cookie(Resp, Name, Value, Opts) ->
    add_header(Resp, ~"set-cookie", roadrunner_cookie:serialize(Name, Value, Opts)).

-doc "Empty 204 No Content response.".
-spec no_content() -> buffered_response().
no_content() -> empty_status(204).

-doc "Empty 400 Bad Request response.".
-spec bad_request() -> buffered_response().
bad_request() -> empty_status(400).

-doc "Empty 401 Unauthorized response.".
-spec unauthorized() -> buffered_response().
unauthorized() -> empty_status(401).

-doc "Empty 403 Forbidden response.".
-spec forbidden() -> buffered_response().
forbidden() -> empty_status(403).

-doc "Empty 404 Not Found response.".
-spec not_found() -> buffered_response().
not_found() -> empty_status(404).

-doc """
Empty 405 Method Not Allowed response with an `Allow` header listing
the permitted methods, comma-separated (RFC 9110 requires `Allow` on a
405). Pass the uppercase method binaries the resource accepts.
""".
-spec method_not_allowed([binary()]) -> buffered_response().
method_not_allowed(Allowed) ->
    add_header(empty_status(405), ~"allow", lists:join(~", ", Allowed)).

-doc "Empty 500 Internal Server Error response.".
-spec internal_error() -> buffered_response().
internal_error() -> empty_status(500).

-doc """
Empty-body response with an arbitrary status code — handy for
statuses outside the named shortcut set (e.g., 418, 503).
""".
-spec status(roadrunner_http:status()) -> buffered_response().
status(Code) -> status(Code, []).

-doc """
Empty-body response with an arbitrary status code and caller-supplied
`Headers`, added after the content-length (which stays authoritative).
This is the headers path for the fixed-status helpers. A `304` gets no
content-length, as only that of the `200` it stands for is allowed (RFC
9110 §8.6).
""".
-spec status(roadrunner_http:status(), roadrunner_http:headers()) -> buffered_response().
status(Code, Headers) -> empty_status(Code, Headers).

-spec empty_status(roadrunner_http:status()) -> buffered_response().
empty_status(Status) -> empty_status(Status, []).

-spec empty_status(roadrunner_http:status(), roadrunner_http:headers()) -> buffered_response().
empty_status(304, Headers) ->
    {304, Headers, ~""};
empty_status(Status, Headers) ->
    {Status, [{~"content-length", ~"0"} | Headers], ~""}.
