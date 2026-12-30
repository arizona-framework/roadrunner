-module(roadrunner_compress).
-moduledoc """
Response compression middleware. Compresses response bodies with `gzip` or
`deflate` (RFC 9110 §8.4.1), chosen from the request's `Accept-Encoding`.

Add it to a listener's `middlewares` (or a map-form route's `middlewares`).
It takes no config:

```erlang
roadrunner:start_listener(my_app, #{
    port => 8080,
    routes => Routes,
    middlewares => [roadrunner_compress]
}).
```

## When a response is compressed

A buffered `{Status, Headers, Body}` response is compressed when all of
these hold:

- `Accept-Encoding` accepts `gzip` or `deflate` with a qvalue above 0
  (RFC 9110 §12.5.3). When both have the same qvalue, `gzip` wins.
- The response has no `Content-Encoding` header yet.
- It is not part of a representation: its status is not `206` and it has no
  `Content-Range` header, as ranges count the bytes of the representation
  they name (RFC 9110 §14.4).
- It has no `Content-Digest` or `Repr-Digest` header (RFC 9530) and none of
  the older `Digest` and `Content-MD5`, as each is a checksum of the bytes
  the client gets.
- The body is at least 860 bytes. Below that, the compression overhead
  outweighs the saving.

A compressed response gets a `Content-Encoding` header, and its
`Content-Length` is set to the compressed size. A strong `ETag` becomes a
weak one (`"v1"` goes out as `W/"v1"`): a strong one names one exact
sequence of bytes, the handler's (RFC 9110 §8.8.1). The client sends the
weak one back in `If-None-Match`, which is compared without the `W/`
(RFC 9110 §13.1.2), as `roadrunner_etag` does, and a `304` to it carries the
weak one too. `If-Match` and `If-Range` compare strongly, so a weak tag never
satisfies them: a resource clients update with `If-Match` needs its `ETag`
sent uncompressed. A `304` keeps no `Content-Length` when its `200` may be a
compressed one, as only the length of that one is allowed (RFC 9110 §8.6).

A `{stream, ...}` response is compressed chunk by chunk whenever an
encoding is negotiated, it has no `Content-Encoding` or checksum yet and it is
not part of a representation, whatever its size. A `Content-Length` it has is left out
then, as it counts the uncompressed body. Trailers pass through unchanged,
so a checksum among them has to be that of the compressed body.

Each write to such a stream goes out at once, so an event or a heartbeat
arrives as it is written. Short writes compress worse for it: next to a body
in one piece, writes of 100 bytes make it about a third to a half larger, of
1 KB a tenth to a fifth, of 16 KB hardly at all. Write larger pieces where
the client does not have to see each at once.

Every response without its own `Content-Encoding` gets
`Vary: Accept-Encoding`, compressed or not, so caches keep the variants
apart (RFC 9110 §12.5.5). A `Vary` it already has gets `Accept-Encoding`
added, unless that names it or is `*`.

## Not covered

- `{loop, ...}`, `{sendfile, ...}`, `{send, ...}`, and `{websocket, ...}`
  responses pass through unchanged.
- Brotli (`br`) is not supported.
- For static files, `roadrunner_static` serves precompressed `.br` / `.gz`
  files instead of compressing on the fly.

## Compressing a response sent another way

A handler or adapter that sends its response itself (`roadrunner_send`)
gets the same rules from `buffered/3`, `stream_headers/2` and
`stream_deflate/1`, so it compresses as the middleware would:

```erlang
%% A whole body.
{Headers1, Body1} = roadrunner_compress:buffered(Req, Headers, Body),
ok = roadrunner_send:reply(200, Headers1, Body1, Req).

%% A body sent in chunks.
case roadrunner_compress:stream_headers(Req, Headers) of
    {Headers1, none} ->
        {ok, Send} = roadrunner_send:stream(200, Headers1, Req),
        ok = Send(Chunk, fin);
    {Headers1, Encoding} ->
        Z = roadrunner_compress:stream_deflate(Encoding),
        {ok, Send} = roadrunner_send:stream(200, Headers1, Req),
        ok = Send(zlib:deflate(Z, Chunk, sync), nofin),
        ok = Send(zlib:deflate(Z, Last, finish), fin),
        zlib:close(Z)
end.
```
""".

%% Why gzip wins a qvalue tie: gzip has a more deterministic on-the-wire
%% format (RFC 1952) and broader client tolerance than
%% `Content-Encoding: deflate`. Historically some servers shipped raw
%% deflate (RFC 1951) instead of the zlib-wrapped form RFC 9110 §8.4.1.3
%% mandates (RFC 1950), and a handful of older clients still ship
%% workarounds for both shapes. gzip avoids the question.

-behaviour(roadrunner_middleware).

-on_load(init_patterns/0).

-export([call/3]).
-export([buffered/3, stream_headers/2, stream_deflate/1]).

-define(THRESHOLD, 860).
-define(COMMA_CP_KEY, {?MODULE, comma_cp}).
-define(SEMI_CP_KEY, {?MODULE, semi_cp}).
%% In the process dictionary while a stream fun runs: its body has its end.
-define(ENDED_KEY, {?MODULE, ended}).

-type encoding() :: gzip | deflate | none.

%% No per-instance config — encoding is negotiated per request from
%% `Accept-Encoding`, and the match patterns are compiled at load. With no
%% `init/1`, the entry's config reaches `call/3` as `State`, which is ignored.
-doc "Compress the response the rest of the pipeline returns (`roadrunner_middleware` callback).".
-spec call(roadrunner_req:request(), roadrunner_middleware:next(), roadrunner_middleware:state()) ->
    roadrunner_handler:result().
call(Req, Next, _State) ->
    {Response, Req2} = Next(Req),
    {transform(Req, Response), Req2}.

-spec transform(roadrunner_req:request(), roadrunner_handler:response()) ->
    roadrunner_handler:response().
transform(_Req, {206, Headers, Body}) ->
    {206, vary_unencoded(Headers), Body};
transform(Req, {304, Headers, Body}) ->
    {304, vary_unencoded(sent_length(Req, sent_etag(Req, Headers))), Body};
transform(_Req, {stream, 206, Headers, Fun}) when is_function(Fun, 1) ->
    {stream, 206, vary_unencoded(Headers), Fun};
transform(Req, {Status, Headers, Body}) when is_integer(Status), Status >= 100, Status =< 599 ->
    transform_buffered(Req, Status, Headers, Body);
transform(Req, {stream, Status, Headers, Fun}) when
    is_integer(Status), Status >= 100, Status =< 599, is_function(Fun, 1)
->
    transform_stream(Req, Status, Headers, Fun);
transform(_Req, Other) ->
    %% loop / websocket — pass through. Streaming gzip would need to
    %% intercept the per-message Push fun in `roadrunner_loop_response`,
    %% which isn't wired through the response shape; defer until needed.
    Other.

%% A 304 carries the `ETag` its 200 had (RFC 9110 §15.4.5), which was made
%% weak if that one was compressed. Whether it was, the client says: it sends
%% back the tag it got.
-spec sent_etag(roadrunner_req:request(), roadrunner_http:headers()) -> roadrunner_http:headers().
sent_etag(Req, Headers) ->
    maybe
        {_, <<$", _/binary>> = Strong} ?= lists:keyfind(~"etag", 1, Headers),
        <<_/binary>> = Sent ?= roadrunner_req:header_normalized(~"if-none-match", Req),
        true ?= binary:match(Sent, <<"W/", Strong/binary>>) =/= nomatch,
        true ?= negotiate_whole(Req, Headers) =/= none,
        weaken_etag(Headers)
    else
        _ -> Headers
    end.

%% A 304 may name only the length its 200 had (RFC 9110 §8.6). That of a
%% compressed one is not known here, and the header is optional.
-spec sent_length(roadrunner_req:request(), roadrunner_http:headers()) -> roadrunner_http:headers().
sent_length(Req, Headers) ->
    maybe
        true ?= has_header(~"content-length", Headers),
        false ?= has_header(~"content-encoding", Headers),
        true ?= negotiate_whole(Req, Headers) =/= none,
        lists:keydelete(~"content-length", 1, Headers)
    else
        _ -> Headers
    end.

%% A 206 is never compressed (its ranges may be named inside a
%% `multipart/byteranges` body, with no `Content-Range`), but the whole
%% representation varies, so it says so too.
-spec vary_unencoded(roadrunner_http:headers()) -> roadrunner_http:headers().
vary_unencoded(Headers) ->
    case has_header(~"content-encoding", Headers) of
        true -> Headers;
        false -> add_vary(Headers)
    end.

%% Buffered (3-tuple) responses. RFC 9110 §12.5.5 — a resource that
%% varies its representation based on a request header MUST emit a
%% `Vary` listing that header on EVERY response, even when the
%% variation didn't engage on this particular request. The compress
%% middleware always varies by `Accept-Encoding` (the result of
%% running the middleware depends on the request's value), so Vary
%% goes on every response that isn't already content-encoded.
-spec transform_buffered(
    roadrunner_req:request(),
    roadrunner_http:status(),
    roadrunner_http:headers(),
    iodata()
) -> roadrunner_handler:response().
transform_buffered(Req, Status, Headers, Body) ->
    {Headers1, Body1} = buffered(Req, Headers, Body),
    {Status, Headers1, Body1}.

-doc """
Apply the middleware's rules to a whole response body the caller sends
itself: returns the headers and body to send. The body is compressed
when the request accepts `gzip` or `deflate`, the headers carry no
`Content-Encoding`, no `Content-Range` and no checksum such as
`Content-Digest`, and the body is at least 860 bytes; then `Content-Encoding` is added, any `Content-Length` set to the
compressed size and a strong `ETag` made weak. Headers without a
`Content-Encoding` get `Vary: Accept-Encoding` either way. The status is
not known here: do not pass the body of a `multipart/byteranges` `206`.
""".
-spec buffered(roadrunner_req:request(), roadrunner_http:headers(), iodata()) ->
    {roadrunner_http:headers(), iodata()}.
buffered(Req, Headers, Body) ->
    case has_header(~"content-encoding", Headers) of
        true ->
            %% Already encoded by the handler — pass through verbatim;
            %% don't add Vary on top of whatever the handler chose.
            {Headers, Body};
        false ->
            HeadersWithVary = add_vary(Headers),
            case Body of
                Small when is_binary(Small), byte_size(Small) < ?THRESHOLD ->
                    %% A binary body's size is free to read, so a body below
                    %% the threshold skips `Accept-Encoding` negotiation
                    %% (~435 ns for `gzip, deflate, br, zstd`) outright.
                    {HeadersWithVary, Body};
                _ ->
                    case negotiate_whole(Req, Headers) of
                        none ->
                            %% No encoding negotiated → skip the `iolist_size`
                            %% walk over the body entirely.
                            {HeadersWithVary, Body};
                        Encoding ->
                            case iolist_size(Body) of
                                Size when Size >= ?THRESHOLD ->
                                    compress(HeadersWithVary, Body, Size, Encoding);
                                _ ->
                                    {HeadersWithVary, Body}
                            end
                    end
            end
    end.

-spec transform_stream(
    roadrunner_req:request(),
    roadrunner_http:status(),
    roadrunner_http:headers(),
    roadrunner_handler:stream_fun()
) -> roadrunner_handler:response().
transform_stream(Req, Status, Headers, Fun) ->
    case stream_headers(Req, Headers) of
        {Headers1, none} ->
            {stream, Status, Headers1, Fun};
        {Headers1, Encoding} ->
            HasContent = roadrunner_conn:has_content(roadrunner_req:method(Req), Status),
            wrap_stream(Status, Headers1, Fun, Encoding, HasContent)
    end.

-doc """
The headers for a response body the caller sends in chunks, and the
encoding to compress the chunks with (`stream_deflate/1`), or `none`.
Headers that already carry a `Content-Encoding` come back as they are,
with `none`. Otherwise they get `Vary: Accept-Encoding`, and, when the
request accepts `gzip` or `deflate` and they carry no `Content-Range` and no
checksum such as `Content-Digest`, `Content-Encoding`, with a strong `ETag` made weak and without the
`Content-Length`, which counts the uncompressed body. A chunked body
is compressed whatever its size, as the middleware does.
""".
-spec stream_headers(roadrunner_req:request(), roadrunner_http:headers()) ->
    {roadrunner_http:headers(), gzip | deflate | none}.
stream_headers(Req, Headers) ->
    case has_header(~"content-encoding", Headers) of
        true ->
            %% Handler set its own Content-Encoding — don't double-wrap.
            {Headers, none};
        false ->
            HeadersWithVary = add_vary(Headers),
            case negotiate_whole(Req, Headers) of
                none ->
                    {HeadersWithVary, none};
                Encoding ->
                    Unsized = lists:keydelete(~"content-length", 1, HeadersWithVary),
                    {encoded(Encoding, Unsized), Encoding}
            end
    end.

%% The encoding to compress a whole representation with; `none` for one whose
%% headers say something of its bytes that compressing would make wrong.
-spec negotiate_whole(roadrunner_req:request(), roadrunner_http:headers()) -> encoding().
negotiate_whole(Req, Headers) ->
    case negotiate_encoding(Req) of
        none ->
            none;
        Encoding ->
            case describes_bytes(Headers) of
                true -> none;
                false -> Encoding
            end
    end.

%% Which bytes these are, or a checksum of them. Both count after a
%% `Content-Encoding` (RFC 9110 §14.4, RFC 9530 §2 and §3). `digest` and
%% `content-md5` are the older checksums (RFC 3230, RFC 1864).
-spec describes_bytes(roadrunner_http:headers()) -> boolean().
describes_bytes([{~"content-range", _} | _]) -> true;
describes_bytes([{~"content-digest", _} | _]) -> true;
describes_bytes([{~"repr-digest", _} | _]) -> true;
describes_bytes([{~"digest", _} | _]) -> true;
describes_bytes([{~"content-md5", _} | _]) -> true;
describes_bytes([_ | Rest]) -> describes_bytes(Rest);
describes_bytes([]) -> false.

%% The headers of a response compressed with `Encoding`.
-spec encoded(gzip | deflate, roadrunner_http:headers()) -> roadrunner_http:headers().
encoded(Encoding, Headers) ->
    [{~"content-encoding", encoding_token(Encoding)} | weaken_etag(Headers)].

-spec weaken_etag(roadrunner_http:headers()) -> roadrunner_http:headers().
weaken_etag(Headers) ->
    case lists:keyfind(~"etag", 1, Headers) of
        {_, <<$", _/binary>> = Strong} ->
            lists:keyreplace(~"etag", 1, Headers, {~"etag", <<"W/", Strong/binary>>});
        _ ->
            Headers
    end.

-doc """
A zlib stream that compresses chunks into `Encoding`'s format (the gzip
or zlib wrapper RFC 9110 §8.4.1 names): pass each chunk through
`zlib:deflate(Z, Chunk, sync)`, the last through
`zlib:deflate(Z, Last, finish)`, and close the stream with
`zlib:close/1` when the body is done or abandoned. With `none` in place of
`sync` zlib keeps short chunks back until it has more.
""".
-spec stream_deflate(gzip | deflate) -> zlib:zstream().
stream_deflate(Encoding) ->
    Z = zlib:open(),
    ok = zlib:deflateInit(Z, default, deflated, window_bits(Encoding), 8, default),
    Z.

%% Wrap a stream response: each chunk passes through a deflate context
%% configured for the negotiated encoding. The user's `Fun` sees a
%% `Send2` callback that compresses on the way out and forwards the
%% bytes to the conn's real `Send`. The zlib context is released in
%% a `try/after` so a crashing user fun doesn't leak the resource.
-spec wrap_stream(
    roadrunner_http:status(),
    roadrunner_http:headers(),
    roadrunner_handler:stream_fun(),
    gzip | deflate,
    HasContent :: boolean()
) ->
    roadrunner_handler:response().
wrap_stream(Status, Headers, Fun, Encoding, HasContent) ->
    %% Vary and Content-Encoding are already on `Headers` — added by
    %% `stream_headers/2` before this wrap fires.
    WrappedFun = fun(Send) ->
        Z = stream_deflate(Encoding),
        _ = erase(?ENDED_KEY),
        try
            Send2 = fun(Data, FinFlag) ->
                Out = deflated(Z, Data, FinFlag),
                _ = FinFlag =:= nofin orelse put(?ENDED_KEY, true),
                Send(Out, FinFlag)
            end,
            _ = Fun(Send2),
            %% Without a `fin` the stream is ended for the fun, and a body without
            %% zlib's own end is a broken one. A response that has no content gets none:
            %% a fun that writes nothing for it is right.
            erase(?ENDED_KEY) =:= true orelse not HasContent orelse
                Send(zlib:deflate(Z, ~"", finish), fin)
        after
            zlib:close(Z)
        end
    end,
    {stream, Status, Headers, WrappedFun}.

%% One write, compressed. Each is flushed: zlib would keep a short one back, so the
%% client would wait for it, and `Send`, with nothing to write, would not notice
%% that the client has left. An empty one sends nothing, as without compression.
%% Trailers are no part of the body, so `{fin, _}` ends it as `fin` does.
-spec deflated(zlib:zstream(), iodata(), nofin | fin | {fin, roadrunner_http:headers()}) ->
    iodata().
deflated(Z, Data, nofin) ->
    case iolist_size(Data) of
        0 -> [];
        _ -> zlib:deflate(Z, Data, sync)
    end;
deflated(Z, Data, _Fin) ->
    zlib:deflate(Z, Data, finish).

-spec compress(roadrunner_http:headers(), iodata(), pos_integer(), gzip | deflate) ->
    {roadrunner_http:headers(), binary()}.
compress(Headers, Body, Size, Encoding) ->
    Compressed = compress_body(Body, Size, Encoding),
    NewLength = integer_to_binary(byte_size(Compressed)),
    %% Replace any existing Content-Length, then prepend
    %% Content-Encoding. Vary is already on `Headers` — added by
    %% the caller (`buffered/3`) before this fires.
    Headers1 = lists:keystore(~"content-length", 1, Headers, {~"content-length", NewLength}),
    {encoded(Encoding, Headers1), Compressed}.

%% A whole buffered body in one deflate call, with the window sized to the
%% body: deflate never looks further back than the bytes it has, so a
%% window covering the body plus deflate's 262-byte lookahead
%% (`MIN_LOOKAHEAD`) finds every match the full 32 KB one would. `memLevel`
%% follows the window (`windowBits - 7`, 4 to 8): it sizes the match hash
%% table to one entry per window byte and the symbol buffer that ends a
%% block to half the window. A body fits in the window, so it takes at most
%% one extra block: text compresses within a few bytes of the default 8,
%% data that does not compress takes 5 more bytes, and data that partly
%% compresses (base64, mixed binary) up to about 64 more for the extra
%% block's Huffman table. The context zlib allocates shrinks with the body
%% (a 3 KB body takes 40 KB instead of 150 KB at `memLevel` 8), for every
%% request compressing at the same time. `gzip` is the RFC 1952
%% wrapper (`windowBits + 16`); `deflate` is the zlib wrapper RFC 9110
%% §8.4.1.3 specifies (RFC 1950), whose header records the window.
-spec compress_body(iodata(), pos_integer(), gzip | deflate) -> binary().
compress_body(Body, Size, Encoding) ->
    Z = zlib:open(),
    try
        Bits = body_window_bits(Size),
        ok = zlib:deflateInit(Z, default, deflated, wrapped(Encoding, Bits), Bits - 7, default),
        iolist_to_binary(zlib:deflate(Z, Body, finish))
    after
        zlib:close(Z)
    end.

%% `windowBits` 11 to 15 (2 KB to 32 KB), the smallest that covers `Size`
%% bytes plus the lookahead; a body under the 860-byte threshold is never
%% compressed, so 2 KB is the least any body needs.
-spec body_window_bits(pos_integer()) -> 11..15.
body_window_bits(Size) when Size + 262 =< 1 bsl 11 -> 11;
body_window_bits(Size) when Size + 262 =< 1 bsl 12 -> 12;
body_window_bits(Size) when Size + 262 =< 1 bsl 13 -> 13;
body_window_bits(Size) when Size + 262 =< 1 bsl 14 -> 14;
body_window_bits(_Size) -> 15.

%% `windowBits` selects the zlib stream wrapper:
%%   16 + 15 → gzip (RFC 1952 header)
%%        15 → zlib-wrapped (RFC 1950 header) — what RFC 9110 §8.4.1.3
%%             specifies for `Content-Encoding: deflate`.
%% A stream's length isn't known up front, so it takes the full window.
-spec window_bits(gzip | deflate) -> integer().
window_bits(gzip) -> 16 + 15;
window_bits(deflate) -> 15.

%% The `windowBits` argument that picks the wrapper for a sized window.
-spec wrapped(gzip | deflate, 11..15) -> integer().
wrapped(gzip, Bits) -> 16 + Bits;
wrapped(deflate, Bits) -> Bits.

-spec encoding_token(gzip | deflate) -> binary().
encoding_token(gzip) -> ~"gzip";
encoding_token(deflate) -> ~"deflate".

%% Pick the strongest supported encoding from `Accept-Encoding` per
%% RFC 9110 §12.5.3. Each token may carry `;q=N` (0.0–1.0); `q=0`
%% means explicit refusal. The wildcard `*` covers any encoding the
%% server supports but we don't otherwise see listed. Default qvalue
%% (no `;q=`) is 1.0. When two encodings tie on qvalue, gzip wins
%% (see moduledoc rationale).
%%
%% Returned: `gzip | deflate | none`. `none` if neither has an
%% effective q > 0.
-spec negotiate_encoding(roadrunner_req:request()) -> encoding().
negotiate_encoding(Req) ->
    case roadrunner_req:header_normalized(~"accept-encoding", Req) of
        undefined ->
            none;
        Value ->
            Lower = roadrunner_bin:ascii_lowercase(Value),
            CommaCp = persistent_term:get(?COMMA_CP_KEY),
            SemiCp = persistent_term:get(?SEMI_CP_KEY),
            %% Walk tokens once, recording per-encoding qvalues.
            %% `Wildcard` covers any encoding name not seen; `Gzip`
            %% / `Deflate` override the wildcard. `undefined` means
            %% the encoding wasn't mentioned at all.
            {Gzip, Deflate, Wildcard} =
                walk_tokens(
                    binary:split(Lower, CommaCp, [global]),
                    SemiCp,
                    undefined,
                    undefined,
                    undefined
                ),
            choose(effective_q(Gzip, Wildcard), effective_q(Deflate, Wildcard))
    end.

-type qvalue() :: float() | undefined.

%% `effective_q` resolves "what qvalue applies to this encoding" given
%% the explicit value (if any) and the wildcard's value (if any).
%% Explicit overrides wildcard (RFC 9110: a more specific entry wins).
-spec effective_q(qvalue(), qvalue()) -> float().
effective_q(undefined, undefined) -> 0.0;
effective_q(undefined, Wildcard) -> Wildcard;
effective_q(Q, _) -> Q.

-spec choose(float(), float()) -> encoding().
choose(GzipQ, DeflateQ) when GzipQ > 0.0, GzipQ >= DeflateQ -> gzip;
choose(_GzipQ, DeflateQ) when DeflateQ > 0.0 -> deflate;
choose(_, _) -> none.

%% Walk the comma-split token list once, accumulating per-encoding
%% qvalues. Unrecognized encoding names (br, identity, etc.) are
%% ignored — they don't affect the gzip/deflate pick.
-spec walk_tokens([binary()], binary:cp(), qvalue(), qvalue(), qvalue()) ->
    {qvalue(), qvalue(), qvalue()}.
walk_tokens([], _SemiCp, Gzip, Deflate, Wildcard) ->
    {Gzip, Deflate, Wildcard};
walk_tokens([Token | Rest], SemiCp, Gzip, Deflate, Wildcard) ->
    {Name, Q} = parse_token(Token, SemiCp),
    case Name of
        ~"gzip" -> walk_tokens(Rest, SemiCp, Q, Deflate, Wildcard);
        ~"deflate" -> walk_tokens(Rest, SemiCp, Gzip, Q, Wildcard);
        ~"*" -> walk_tokens(Rest, SemiCp, Gzip, Deflate, Q);
        _ -> walk_tokens(Rest, SemiCp, Gzip, Deflate, Wildcard)
    end.

%% Parse one `name[;q=value]` token. Other parameters (`;level=fast`
%% and similar — RFC allows them though they're rarely used for
%% Accept-Encoding) are ignored; only `q=` is recognized.
-spec parse_token(binary(), binary:cp()) -> {binary(), float()}.
parse_token(Token, SemiCp) ->
    case binary:split(Token, SemiCp, [global]) of
        [Name] ->
            {roadrunner_bin:trim_ows(Name), 1.0};
        [Name | Params] ->
            {roadrunner_bin:trim_ows(Name), find_q(Params, 1.0)}
    end.

-spec find_q([binary()], float()) -> float().
find_q([], Default) ->
    Default;
find_q([Param | Rest], Default) ->
    case roadrunner_bin:trim_ows(Param) of
        <<"q=", QBin/binary>> -> parse_q(QBin, Default);
        _ -> find_q(Rest, Default)
    end.

%% Parse the qvalue itself. RFC 9110 §12.4.2 grammar:
%% `("0" ["." 0*3DIGIT]) / ("1" ["." 0*3("0")])`. Matched directly on
%% the binary — the string-module parsers this replaces round-trip
%% every qvalue through unicode list conversion, which profiled at a
%% low-percent share of a keep-alive request's total time whenever the
%% client sends q-values. Anything outside the grammar falls back to
%% the default (the previous parser also accepted garbage-suffixed
%% values like `0.8x`; those are malformed per RFC and now default).
-spec parse_q(binary(), float()) -> float().
parse_q(~"1", _Default) -> 1.0;
parse_q(~"0", _Default) -> 0.0;
parse_q(<<"1.", Zeros/binary>>, Default) -> one_fraction(Zeros, Default);
parse_q(<<"0.", Digits/binary>>, Default) -> zero_fraction(Digits, Default);
parse_q(_QBin, Default) -> Default.

%% `1.`, `1.0`, `1.00`, `1.000` — all exactly 1.0; any other fraction
%% after `1.` would exceed the qvalue range.
-spec one_fraction(binary(), float()) -> float().
one_fraction(~"", _Default) -> 1.0;
one_fraction(~"0", _Default) -> 1.0;
one_fraction(~"00", _Default) -> 1.0;
one_fraction(~"000", _Default) -> 1.0;
one_fraction(_Zeros, Default) -> Default.

-spec zero_fraction(binary(), float()) -> float().
zero_fraction(~"", _Default) ->
    0.0;
zero_fraction(<<D>>, _Default) when D >= $0, D =< $9 ->
    (D - $0) / 10;
zero_fraction(<<D1, D2>>, _Default) when
    D1 >= $0, D1 =< $9, D2 >= $0, D2 =< $9
->
    ((D1 - $0) * 10 + (D2 - $0)) / 100;
zero_fraction(<<D1, D2, D3>>, _Default) when
    D1 >= $0, D1 =< $9, D2 >= $0, D2 =< $9, D3 >= $0, D3 =< $9
->
    ((D1 - $0) * 100 + (D2 - $0) * 10 + (D3 - $0)) / 1000;
zero_fraction(_Digits, Default) ->
    Default.

-spec has_header(binary(), roadrunner_http:headers()) -> boolean().
has_header(Name, Headers) ->
    lists:keymember(Name, 1, Headers).

%% `Accept-Encoding` in the response's `Vary`: a field of its own when it
%% has none, else added to the first, unless one names it already or is `*`.
-spec add_vary(roadrunner_http:headers()) -> roadrunner_http:headers().
add_vary(Headers) ->
    case lists:keyfind(~"vary", 1, Headers) of
        false ->
            [{~"vary", ~"Accept-Encoding"} | Headers];
        {_, First} ->
            case lists:any(fun varies_by_encoding/1, Headers) of
                true ->
                    Headers;
                false ->
                    Value = <<First/binary, ", Accept-Encoding">>,
                    lists:keyreplace(~"vary", 1, Headers, {~"vary", Value})
            end
    end.

-spec varies_by_encoding({binary(), binary()}) -> boolean().
varies_by_encoding({~"vary", Value}) ->
    Names = binary:split(
        roadrunner_bin:ascii_lowercase(Value), persistent_term:get(?COMMA_CP_KEY), [global]
    ),
    lists:any(
        fun(Name) ->
            case roadrunner_bin:trim_ows(Name) of
                ~"accept-encoding" -> true;
                ~"*" -> true;
                _ -> false
            end
        end,
        Names
    );
varies_by_encoding(_Header) ->
    false.

%% `-on_load` callback. Compiles the Accept-Encoding token splitter
%% pattern once and stashes it in `persistent_term` so the per-request
%% `binary:split` call has no setup cost.
-spec init_patterns() -> ok.
init_patterns() ->
    persistent_term:put(?COMMA_CP_KEY, binary:compile_pattern(~",")),
    persistent_term:put(?SEMI_CP_KEY, binary:compile_pattern(~";")),
    ok.
