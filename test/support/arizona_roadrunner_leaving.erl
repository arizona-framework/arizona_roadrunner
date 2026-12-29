-module(arizona_roadrunner_leaving).
-moduledoc """
**TEST FIXTURE.** A page whose `mount/1` leaves messages for later in its process, with no
`?connected` guard on purpose, and an event stream that pushes whatever it gets.
""".
-include_lib("arizona/include/arizona_stateful.hrl").

%% The callbacks are given more than they use.
-hank([unnecessary_function_arguments]).

-export([mount/1]).
-export([render/1]).
-export([handle/2]).
-export([streams/2]).
-export([handle_info/3]).
-export([call/3]).
-export([refuse/2]).
-export([crash/2]).
-export([read/2]).

-spec mount(az:bindings()) -> az:mount_ret().
mount(#{does := crash}) ->
    error(no_page);
mount(#{does := wait}) ->
    waits_for_page ! {waits, self()},
    timer:sleep(infinity);
mount(_Bindings) ->
    Self = self(),
    %% Beside an older arizona the last page on this connection may have left it.
    _ = arizona_pubsub:subscribe(alice, Self),
    _ = erlang:send_after(200, Self, ~"alice's timer"),
    ok = pg:join(arizona_pubsub, {alice, group}, Self),
    _ = spawn(fun() ->
        timer:sleep(200),
        Self ! ~"alice's answer"
    end),
    Middleware =
        case get(from_middleware) of
            undefined -> ~"no";
            Value -> Value
        end,
    {#{id => ~"page", pid => pid(), middleware => Middleware}, #{}}.

-spec render(az:bindings()) -> az:template().
render(Bindings) ->
    ?html({'div', [{id, ?get(id)}], [~"pid=", ?get(pid), ~";", ?get(middleware), ~";end"]}).

%% Bob's event stream.
-spec handle(Req, map()) -> {arizona_controller:reply(), Req} when Req :: arizona_req:request().
handle(Req, #{state := events}) ->
    ok = arizona_pubsub:subscribe(bob, self()),
    {{loop, 200, [{~"content-type", ~"text/event-stream"}], events}, Req}.

%% The same as a stream, in a listener where nothing loops.
-spec streams(Req, map()) -> {arizona_controller:reply(), Req} when Req :: arizona_req:request().
streams(Req, _Ctx) ->
    ok = arizona_pubsub:subscribe(bob, self()),
    {{stream, 200, [], fun until_the_last/1}, Req}.

until_the_last(Send) ->
    receive
        ~"last" ->
            Send(~"last", fin);
        Message ->
            _ = Send(io_lib:format("~0tp;", [Message]), nofin),
            until_the_last(Send)
    after 5000 -> error(no_message)
    end.

-spec handle_info(term(), roadrunner_handler:push_fun(), events) -> {ok | stop, events}.
handle_info(~"last", Push, State) ->
    _ = Push(~"last"),
    {stop, State};
handle_info(Message, Push, State) ->
    _ = Push(io_lib:format("~0tp;", [Message])),
    {ok, State}.

%% Middlewares of a page. Each leaves a timer.
-spec refuse(Req, az:bindings()) -> {halt, Req} when Req :: arizona_req:request().
refuse(Req, _Bindings) ->
    _ = erlang:send_after(200, self(), ~"alice's timer"),
    {halt, arizona_req:redirect(Req, ~"/login")}.

-spec crash(arizona_req:request(), az:bindings()) -> no_return().
crash(_Req, _Bindings) ->
    _ = erlang:send_after(200, self(), ~"alice's timer"),
    error(no_answer).

-spec read(Req, az:bindings()) -> {cont, Req, az:bindings()} when Req :: arizona_req:request().
read(Req, Bindings) ->
    _ = erlang:send_after(200, self(), ~"alice's timer"),
    {ok, Body, Req1} = arizona_req:body(Req),
    30000 = byte_size(Body),
    {cont, Req1, Bindings}.

%% A middleware of the listener: what it puts into the process is there for the page, and the
%% page's request ID is there after it.
-spec call(roadrunner_req:request(), roadrunner_middleware:next(), term()) ->
    roadrunner_handler:result().
call(Req, Next, _State) ->
    undefined = put(from_middleware, ~"from the middleware"),
    case Next(Req) of
        {{Status, Headers, Body}, Req1} ->
            {{Status, [{~"x-logged-id", metadata()} | Headers], Body}, Req1};
        Other ->
            Other
    end.

%% Without the brackets, which a page escapes.
pid() -> list_to_binary(string:trim(pid_to_list(self()), both, "<>")).

metadata() ->
    case logger:get_process_metadata() of
        #{request_id := Id} -> Id;
        _ -> ~"none"
    end.
