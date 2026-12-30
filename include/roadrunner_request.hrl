%% What every request map holds. A handler gives back the request it was
%% called with; the connection reads it once more after the response.
-define(IS_REQUEST(Req),
    (is_map_key(method, Req) andalso is_map_key(version, Req) andalso is_map_key(headers, Req))
).
