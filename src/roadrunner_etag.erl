-module(roadrunner_etag).
-moduledoc """
Conditional request middleware for dynamic responses (RFC 9110 §13.1.2).

For a `GET` or `HEAD` answered with a buffered `200`, it derives a weak
`ETag` from the response body (or keeps one the handler already set) and
answers a matching `If-None-Match` with a bodyless `304 Not Modified`, so a
client that revalidates doesn't download the body again.

Add it to a listener's `middlewares` (or a map-form route's
`middlewares`). It takes no config:

```erlang
roadrunner:start_listener(my_api, #{
    port => 8080,
    routes => Routes,
    middlewares => [roadrunner_compress, roadrunner_etag]
}).
```

List it after `roadrunner_compress`, as above. The first entry runs
outermost, so `roadrunner_etag` then sees the uncompressed body, and a
`304` skips the compression work.

## Weak validators

The ETag is weak (`W/"..."`) because a later step may re-encode the body,
for example `roadrunner_compress` gzipping it, so the bytes on the wire are
not guaranteed to stay identical. `If-None-Match` uses weak comparison
(RFC 9110 §8.8.3.2): the `W/` prefix is ignored on either side, so a client
that echoes the tag in either form still revalidates. `*` matches any
current representation.

## Scope

Only a buffered `200` for `GET` or `HEAD` is handled. Other statuses and
methods, and `{stream, ...}`, `{loop, ...}`, `{sendfile, ...}`,
`{send, ...}`, and `{websocket, ...}` responses, pass through unchanged. Computing the ETag
reads the whole body once per response, so use it on read-heavy endpoints
where skipping the body on revalidation is worth the hash.
""".

-behaviour(roadrunner_middleware).

-export([call/3]).
%% For `roadrunner_static`, which has tags of its own.
-export([if_none_match/2]).

%% No per-instance config — the validator is derived from the response body
%% and the request's `If-None-Match` per request. With no `init/1`, the entry's
%% config reaches `call/3` as `State`, which is ignored.
-doc "Add an `ETag` to the response and answer a matching `If-None-Match` with `304` (`roadrunner_middleware` callback).".
-spec call(roadrunner_req:request(), roadrunner_middleware:next(), roadrunner_middleware:state()) ->
    roadrunner_handler:result().
call(Req, Next, _State) ->
    {Response, Req2} = Next(Req),
    {transform(Req, Response), Req2}.

%% Only a buffered 200 on a conditional-safe method is eligible; every other
%% status / method and the streaming / loop / sendfile / websocket shapes
%% pass through.
-spec transform(roadrunner_req:request(), roadrunner_handler:response()) ->
    roadrunner_handler:response().
transform(Req, {200, Headers, Body} = Response) ->
    case conditional_method(roadrunner_req:method(Req)) of
        true -> conditional(Req, Headers, Body);
        false -> Response
    end;
transform(_Req, Other) ->
    Other.

-spec conditional_method(binary()) -> boolean().
conditional_method(~"GET") -> true;
conditional_method(~"HEAD") -> true;
conditional_method(_) -> false.

%% Resolve the ETag, then either answer 304 when the client's If-None-Match
%% validates it or attach it to the 200 so the client can revalidate next time.
-spec conditional(roadrunner_req:request(), roadrunner_http:headers(), iodata()) ->
    roadrunner_handler:response().
conditional(Req, Headers, Body) ->
    ETag = etag(Headers, Body),
    case roadrunner_req:header_normalized(~"if-none-match", Req) of
        undefined ->
            {200, with_etag(Headers, ETag), Body};
        IfNoneMatch ->
            case if_none_match(IfNoneMatch, ETag) of
                true -> not_modified(Headers, ETag);
                false -> {200, with_etag(Headers, ETag), Body}
            end
    end.

%% A handler-set ETag wins; otherwise a weak digest of the body.
-spec etag(roadrunner_http:headers(), iodata()) -> binary().
etag(Headers, Body) ->
    case lists:keyfind(~"etag", 1, Headers) of
        {_, ETag} -> ETag;
        false -> weak_etag(Body)
    end.

-spec weak_etag(iodata()) -> binary().
weak_etag(Body) ->
    Hex = binary:encode_hex(crypto:hash(md5, Body), lowercase),
    <<"W/", $", Hex/binary, $">>.

-spec with_etag(roadrunner_http:headers(), binary()) -> roadrunner_http:headers().
with_etag(Headers, ETag) ->
    case lists:keymember(~"etag", 1, Headers) of
        true -> Headers;
        false -> [{~"etag", ETag} | Headers]
    end.

%% A 304 carries no body and echoes the cache-relevant header fields a 200
%% would have (Cache-Control, Vary, Expires, ..., RFC 9110 §15.4.5). Keep the
%% handler's headers, drop the body's Content-Type and Content-Length, and
%% ensure the validator is present. A length is only allowed when it is that of
%% the 200 (§8.6), which is not known here: `roadrunner_compress` may change it.
-spec not_modified(roadrunner_http:headers(), binary()) -> roadrunner_handler:response().
not_modified(Headers, ETag) ->
    Kept = [
        Header
     || {Name, _} = Header <- with_etag(Headers, ETag),
        Name =/= ~"content-type",
        Name =/= ~"content-length"
    ],
    {304, Kept, ~""}.

%% RFC 7232 §3.2: If-None-Match is `*` (matches any current representation) or
%% a comma-separated entity-tag list, matched with the weak comparison
%% (§2.3.2) — opaque-tags compared, the `W/` prefix ignored on either side.
-doc false.
-spec if_none_match(binary(), binary()) -> boolean().
if_none_match(IfNoneMatch, ETag) ->
    case roadrunner_bin:trim_ows(IfNoneMatch) of
        ~"*" -> true;
        _ -> lists:member(opaque_tag(ETag), entity_tags(IfNoneMatch))
    end.

%% Strip the weak prefix, leaving the quoted opaque-tag for comparison.
-spec opaque_tag(binary()) -> binary().
opaque_tag(<<"W/", Quoted/binary>>) -> Quoted;
opaque_tag(Quoted) -> Quoted.

%% Split an If-None-Match list into its opaque-tags (the quoted runs),
%% quote-aware so a comma inside a tag does not split it. The `W/` prefixes
%% and the inter-entry commas / whitespace fall outside the quotes.
-spec entity_tags(binary()) -> [binary()].
entity_tags(Bin) ->
    case binary:split(Bin, ~"\"", [global]) of
        [_NoQuotes] -> [];
        [_Before | Quoted] -> quoted_runs(Quoted)
    end.

-spec quoted_runs([binary()]) -> [binary()].
quoted_runs([Content, _Between | Rest]) ->
    [<<$", Content/binary, $">> | quoted_runs(Rest)];
quoted_runs(_) ->
    [].
