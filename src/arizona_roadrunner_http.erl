-module(arizona_roadrunner_http).
-moduledoc """
Roadrunner handler that runs an Arizona handler for the initial
server-side render.

Wired up by `arizona_roadrunner_router` for every Arizona route. The
handler delegates the full render pipeline (wrap roadrunner req in an
`arizona_req:request()`, run middlewares, call
`arizona_render:render_view/2`, handle crashes + stashed
hot-reload compile errors) to `arizona_http:reply/3`, and maps
its result onto roadrunner's `{Response, Req}` reply shape.
""".

-behaviour(roadrunner_handler).

%% A page's process answers or goes down, which its monitor tells.
-elvis([{elvis_style, no_receive_without_timeout, disable}]).

%% --------------------------------------------------------------------
%% API function exports
%% --------------------------------------------------------------------

-export([handle/1]).

%% --------------------------------------------------------------------
%% API Functions
%% --------------------------------------------------------------------

-doc """
Roadrunner `handle/1` callback. Renders the configured Arizona
handler and replies with the document under its render target's media type.
""".
-spec handle(Req) -> {Response, Req} when
    Req :: roadrunner_req:request(),
    Response :: roadrunner_handler:response().
handle(Req) ->
    #{arizona := Route} = State = roadrunner_req:state(Req),
    case State of
        #{own_process := true} -> render_beside_a_controller(Req, Route);
        _ -> render(Req, Route)
    end.

%% --------------------------------------------------------------------
%% Internal functions
%% --------------------------------------------------------------------

render_beside_a_controller(Req, Route) ->
    case {roadrunner_req:version(Req), Req} of
        {{1, _}, #{body_reader := _}} ->
            case roadrunner_req:has_body(Req) of
                %% A body that is not read yet may come as messages to this process.
                true -> closing(render(Req, Route));
                false -> render_in_own_process(Req, Route)
            end;
        {{1, _}, _} ->
            render_in_own_process(Req, Route);
        {_OwnStream, _} ->
            render(Req, Route)
    end.

closing({{Status, Headers, Body}, Req}) ->
    {{Status, [{~"connection", ~"close"} | Headers], Body}, Req}.

render_in_own_process(Req, Route) ->
    in_own_process(fun() ->
        {{Status, Headers, Body}, Req1} = render(Req, Route),
        %% One binary is handed over as it is, while a list of many is copied.
        {{Status, Headers, iolist_to_binary(Body)}, Req1}
    end).

render(Req, #{handler := H} = State) ->
    arizona_roadrunner_crash:without_request(fun() ->
        %% Hand roadrunner back the *threaded* raw request, as its handler contract
        %% asks: in `body_buffering => manual` mode reading the body advances the
        %% raw req's body_reader. Roadrunner also remembers the latest reader
        %% itself and drains from it, so an older req no longer re-reads a
        %% consumed body out of the next pipelined request.
        {Status, Headers, Body, ArzReq1} = arizona_http:reply(
            H, arizona_roadrunner_req:new(Req), State
        ),
        ContentLength = {~"content-length", integer_to_binary(iolist_size(Body))},
        {{Status, Headers ++ [ContentLength], Body}, arizona_req:raw(ArzReq1)}
    end).

%% Over HTTP/1.1 all requests of a connection run in its process, behind a proxy those of
%% different visitors. What a page's `mount/1` leaves there, such as a timer or a group it
%% joined, would send its messages to the event stream of the next one. So the page runs in a
%% process that ends with it, on a listener with a controller: nothing else waits for messages.
in_own_process(Fun) ->
    Parent = self(),
    Ref = make_ref(),
    Dictionary = get(),
    {_Pid, Monitor} = spawn_opt(
        fun() ->
            ok = put_all(Dictionary),
            Outcome =
                try
                    {answered, Fun()}
                catch
                    Class:Reason:Stacktrace -> {raised, Class, Reason, Stacktrace}
                end,
            Parent ! {Ref, Outcome, get()}
        end,
        %% Room for a page, so that it is not collected while it grows.
        [link, monitor, {min_heap_size, 6772}, process_info(self(), max_heap_size)]
    ),
    receive
        {Ref, Outcome, Dictionary1} ->
            true = demonitor(Monitor, [flush]),
            ok = put_all(Dictionary1),
            case Outcome of
                {answered, Answer} -> Answer;
                {raised, Class, Reason, Stacktrace} -> erlang:raise(Class, Reason, Stacktrace)
            end;
        {'DOWN', Monitor, process, _Pid1, Reason} ->
            exit(Reason)
    end.

%% What a middleware of the listener wrote for the page, and the page for it: the logger's
%% metadata is there too, with the request ID for what the server logs afterwards.
put_all(Dictionary) ->
    lists:foreach(fun({Key, Value}) -> put(Key, Value) end, Dictionary).
