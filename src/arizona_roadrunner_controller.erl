-module(arizona_roadrunner_controller).
-moduledoc """
Roadrunner handler for controller routes: runs `arizona_controller:dispatch/3`
and maps its reply onto roadrunner's response shapes.

A controller route (`{get, ...}`/`{post, ...}`/.../`{match, ...}`) compiles to this
dispatcher (the way `{live, ...}` routes go through `arizona_roadrunner_http`).
Roadrunner has every `t:arizona_controller:reply/0` kind, so each maps one to one; a
loop's state carries the controller module, so `handle_info/3` reaches it, and
roadrunner's `{roadrunner_disconnect, Reason}` reaches it as
`{arizona_disconnect, Reason}`.
""".

-behaviour(roadrunner_handler).

%% --------------------------------------------------------------------
%% API function exports
%% --------------------------------------------------------------------

-export([handle/1]).
-export([handle_info/3]).

%% --------------------------------------------------------------------
%% API Functions
%% --------------------------------------------------------------------

-doc """
Roadrunner `handle/1` callback. Dispatches the controller route and hands
roadrunner back the request the action returned, whose body reader a manual
body read advanced.
""".
-spec handle(Req) -> {Response, Req} when
    Req :: roadrunner_req:request(),
    Response :: roadrunner_handler:response().
handle(Req) ->
    #{arizona := #{handler := Handler} = Route} = roadrunner_req:state(Req),
    arizona_roadrunner_crash:without_request(fun() ->
        {Reply, ArzReq} = arizona_controller:dispatch(
            Route, arizona_roadrunner_req:new(Req), arizona_roadrunner_server
        ),
        {to_roadrunner(Handler, Reply), arizona_req:raw(ArzReq)}
    end).

-doc """
Roadrunner `handle_info/3` callback for a `{loop, ...}` reply: hands each message
to the controller's own `handle_info/3`.
""".
-spec handle_info(Info, Push, State) -> {ok, State} | {stop, State} when
    Info :: term(),
    Push :: roadrunner_handler:push_fun(),
    State :: {module(), term()}.
handle_info({roadrunner_disconnect, Reason}, Push, State) ->
    handle_info({arizona_disconnect, Reason}, Push, State);
handle_info(Info, Push, {Handler, LoopState}) ->
    arizona_roadrunner_crash:without_request(fun() ->
        case Handler:handle_info(Info, Push, LoopState) of
            {ok, LoopState1} -> {ok, {Handler, LoopState1}};
            {stop, LoopState1} -> {stop, {Handler, LoopState1}}
        end
    end).

%% --------------------------------------------------------------------
%% Internal functions
%% --------------------------------------------------------------------

%% A buffered reply without framing gets its `content-length` from roadrunner.
to_roadrunner(_Handler, {Status, Headers, Body}) when is_integer(Status) ->
    {Status, binary_headers(Headers), Body};
to_roadrunner(Handler, {loop, Status, Headers, State}) ->
    {loop, Status, binary_headers(Headers), {Handler, State}};
%% Roadrunner calls the fun after `handle/1` has returned. It refuses anything else in its
%% place before it sends the status.
to_roadrunner(_Handler, {stream, Status, Headers, Fun}) when is_function(Fun, 1) ->
    Stream = fun(Send) ->
        arizona_roadrunner_crash:without_request(fun() -> Fun(Send) end)
    end,
    {stream, Status, binary_headers(Headers), Stream};
%% Roadrunner leaves the length of a file to its caller. Without one a client that keeps
%% the connection over HTTP/1.1 waits for more, as nothing says where the answer ends.
to_roadrunner(_Handler, {sendfile, Status, Headers, {_Path, _Offset, Length} = File}) ->
    {sendfile, Status, with_length(Status, binary_headers(Headers), Length), File}.

%% In place of one the controller gave: a wrong one makes the client read the rest of the
%% file as the start of the next answer. A 204 must not have any (RFC 9110, section 8.6).
with_length(Status, Headers, Length) ->
    Others = [Header || {Name, _Value} = Header <- Headers, Name =/= ~"content-length"],
    case Status of
        204 -> Others;
        _ -> [{~"content-length", integer_to_binary(Length)} | Others]
    end.

binary_headers(Headers) ->
    [{Name, iolist_to_binary(Value)} || {Name, Value} <- Headers].
