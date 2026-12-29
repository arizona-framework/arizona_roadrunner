-module(arizona_roadrunner_crash).
-moduledoc false.
%% A crash of the app's code in a request, as it may be logged.
%%
%% The crash is not handled here: the server answers it and logs it, with the reason and
%% the stack trace. Both can hold the request, and with it the visitor's cookies, their
%% headers and what they typed. So these are taken out before the crash reaches the
%% server: requests, the arguments of calls, and the values in what Arizona itself raises.
%% What the app raises stays otherwise, as it says what went wrong.
%%
%% What is thrown may be caught by a middleware of the listener, as a reply for one. So with
%% such middlewares this module is one too, outside of them: a throw reaches them whole, and
%% is cleaned here when none of them caught it, or one raised it again as an error.
%%
%% What may be shown of them is Arizona's to say, in `arizona_crash`. An adapter cannot ask for a
%% version of arizona that has it (see `rebar.config`): beside an older one, only the atoms of a
%% reason and the form of its tuples are left.

%% --------------------------------------------------------------------
%% API function exports
%% --------------------------------------------------------------------

-behaviour(roadrunner_middleware).

-export([around/1]).
-export([call/3]).
-export([without_request/1]).
-export([without_args/1]).

%% --------------------------------------------------------------------
%% Macros
%% --------------------------------------------------------------------

%% Set while a middleware of the listener may still catch what is thrown.
-define(CATCHABLE, arizona_catchable).
%% How deep a term is looked at.
-define(MAX_DEPTH, 20).
-define(IS_CREDENTIAL(Name),
    (Name =:= cookie orelse Name =:= 'Cookie' orelse Name =:= cookies orelse
        Name =:= 'set-cookie' orelse Name =:= 'Set-Cookie' orelse Name =:= set_cookie orelse
        Name =:= authorization orelse Name =:= 'Authorization')
).

%% --------------------------------------------------------------------
%% API Functions
%% --------------------------------------------------------------------

%% The listener's middlewares with this one outside of them.
-spec around(ProtoOpts) -> ProtoOpts when ProtoOpts :: map().
around(#{middlewares := [_ | _] = Middlewares} = ProtoOpts) ->
    ProtoOpts#{middlewares := [?MODULE | Middlewares]};
around(ProtoOpts) ->
    ProtoOpts.

%% A streamed reply, a loop and a WebSocket run after it, where no middleware catches.
-spec call(roadrunner_req:request(), roadrunner_middleware:next(), term()) ->
    roadrunner_handler:result().
call(Req, Next, _State) ->
    undefined = put(?CATCHABLE, true),
    try
        Next(Req)
    catch
        Class:Reason:Stacktrace ->
            raise(Class, Reason, Stacktrace)
    after
        erase(?CATCHABLE)
    end.

%% Runs `Fun` and raises what it raises, of the same class, without the request. The dev
%% reloader shows values, here as in Arizona's own crash lines.
-spec without_request(fun(() -> Result)) -> Result.
without_request(Fun) ->
    try
        Fun()
    catch
        throw:Thrown:Stacktrace ->
            case get(?CATCHABLE) of
                true -> erlang:raise(throw, Thrown, Stacktrace);
                undefined -> raise(throw, Thrown, Stacktrace)
            end;
        Class:Reason:Stacktrace ->
            raise(Class, Reason, Stacktrace)
    end.

%% `Stacktrace` with the arity of each call for its arguments.
-spec without_args(erlang:stacktrace()) -> erlang:stacktrace().
without_args([Frame | Rest]) ->
    [frame(Frame) | without_args(Rest)];
without_args(_End) ->
    [].

%% --------------------------------------------------------------------
%% Internal functions
%% --------------------------------------------------------------------

-spec raise(error | exit | throw, term(), erlang:stacktrace()) -> no_return().
raise(Class, Reason0, Stacktrace0) ->
    case arizona_error:shows_values() of
        true ->
            erlang:raise(Class, Reason0, Stacktrace0);
        false ->
            {Reason, Stacktrace} = loggable(Class, Reason0, Stacktrace0),
            erlang:raise(Class, Reason, Stacktrace)
    end.

%% Roadrunner hides in its log what Erlang put there, and gives its event the whole.
%%
%% An older Arizona has no such function. And should it fail, that must not show what it was given.
loggable(Class, Reason, Stacktrace) ->
    try
        arizona_crash:loggable(Class, Reason, Stacktrace, #{server_hides => true})
    catch
        _:_ -> {strict(Class, Reason, Stacktrace), without_args(Stacktrace)}
    end.

%% What an action or a middleware throws may be a reply that somebody catches, so it stays whole
%% when nothing in it can be of the request.
strict(throw, Thrown, Stacktrace) ->
    case is_by_action(Stacktrace) andalso is_harmless(Thrown, ?MAX_DEPTH) of
        true -> Thrown;
        false -> words(Thrown)
    end;
strict(_Class, Reason, _Stacktrace) ->
    words(Reason).

%% Not by Arizona itself, and not by a session store, which `arizona_req` hands the session to.
is_by_action(Stacktrace) ->
    Arizona = [
        Module
     || {Module, _, _, _} <- Stacktrace, application:get_application(Module) =:= {ok, arizona}
    ],
    case {Arizona, Stacktrace} of
        {[arizona_req | _], _} -> false;
        {[Module | _], [{Module, _, _, _} | _]} -> false;
        _ -> true
    end.

%% No map, as a request is one, and no header or cookie, a pair with its name first.
is_harmless(_Term, 0) ->
    false;
is_harmless({Name, _Value}, _Depth) when is_binary(Name); is_list(Name); ?IS_CREDENTIAL(Name) ->
    false;
is_harmless(Tuple, Depth) when is_tuple(Tuple) ->
    lists:all(fun(Element) -> is_harmless(Element, Depth - 1) end, tuple_to_list(Tuple));
is_harmless([Head | Tail], Depth) ->
    is_harmless(Head, Depth - 1) andalso is_harmless(Tail, Depth);
is_harmless(Term, _Depth) ->
    not is_map(Term).

words(Atom) when is_atom(Atom) -> Atom;
words(Tuple) when is_tuple(Tuple) -> list_to_tuple([words(E) || E <- tuple_to_list(Tuple)]);
words(_Value) -> redacted.

frame({Module, Function, Args, Location}) when is_list(Args) ->
    {Module, Function, length(Args), location(Location)};
frame({Module, Function, Arity, Location}) ->
    {Module, Function, Arity, location(Location)};
frame({Fun, Args, Location}) when is_list(Args) ->
    {Fun, length(Args), location(Location)};
frame(Frame) ->
    Frame.

%% `erl_error` makes its explanation from the module and the function, and prints the cause.
location(Location) ->
    [
        case Entry of
            {error_info, #{} = Info} -> {error_info, maps:with([module, function], Info)};
            _ -> Entry
        end
     || Entry <- Location
    ].
