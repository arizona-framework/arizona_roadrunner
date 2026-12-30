-module(arizona_roadrunner_server).
-moduledoc """
Boots a roadrunner listener wired up with Arizona routes: the roadrunner
`arizona_server` adapter.

`start/2` compiles the route list, stashes the originals so they
can be re-compiled later, configures this listener's own dispatch
persistent term (`{arizona_roadrunner_dispatch, Name}`), and launches
a roadrunner listener under `roadrunner_sup` via
`roadrunner:start_listener/2`.

`recompile_routes/0` rebuilds every Arizona-managed dispatch by
walking persistent terms tagged with the routes key. The dev hot
reloader calls this after a successful recompile so new or changed
routes take effect without restarting the listener.

## Options

- `routes` -- list of `t:arizona_roadrunner_router:route/0` (required)
- `error_template` -- `{Module, Function}` answering a page crash on any
  live route, in any render target, handed the crash (see `arizona_http`).
  Unset by default: a crash then answers plain text naming the request ID;
  `{arizona_error_template, render}` shows the crash report
- `scheme` -- `http` (default) or `https`
- `tls` -- `[ssl:tls_server_option()]`. Supplying it turns the listener
  into an HTTPS one, so `scheme => https` is optional sugar; pairing it
  with an explicit `scheme => http` is a contradiction and raises
  `tls_with_http_scheme`
- `transport_opts` -- `[{port, Port}]` sugar for the listen port. Only
  `port` is accepted; any other entry errors (`unsupported_transport_opt`)
  rather than being silently dropped -- roadrunner takes other
  listener/socket options (`ip`, `socket_backlog`, ...) directly in
  `proto_opts`. Port precedence: `transport_opts` port, then
  `proto_opts.port`, then `4040`
- `proto_opts` -- map of roadrunner listener opts merged on top of
  the dispatch (e.g. `max_clients`, `max_content_length`,
  `request_timeout`, `tls`, `slot_reconciliation`; since roadrunner
  0.9.0 also the per-connection memory bounds -- a top-level
  `recv_buffer`, and under `ws` the per-session `recv_buffer` and
  `hibernate_after` to park idle WebSocket sessions -- plus
  `tls_handshake_timeout`). With `{log, #{redact => false}}` in
  Arizona's env, or its dev reloader on, `log => #{redact => false}` is the default, so
  the log of a crash shows its values
- `compress` -- `true` (default) or `false`. When true,
  `roadrunner_compress` is attached to `live` and `asset` routes so
  HTML pages and static assets above the threshold are gzip/deflate
  encoded per `Accept-Encoding`. The dev SSE reload stream and the
  WebSocket upgrade response are intentionally **not** compressed.
  Set to `false` if you have an upstream proxy doing compression
  already -- and note the one thing that still compresses under `false`:
  a route explicitly listing `arizona_middleware:compress()` in its
  `middlewares` (route-level explicit beats the listener default). Behind
  a compressing proxy, leave `compress()` out of routes too.

Any option value (`port`, `scheme`, `tls` cert paths, `proto_opts` tunables)
may be an env-var reference resolved at startup -- `{env, "PORT", 8080}` or the
required `{env, "PORT"}`. See `m:arizona_config`.

## Requests of one connection

Over HTTP/1.1 Roadrunner runs all requests of a connection in its process, one after the other,
and behind a proxy that keeps its connections they come from different visitors. A `{loop, ...}`
or `{stream, ...}` reply that waits for messages waits in that process. So on a listener with a
controller each page is rendered in a process of its own, which ends with it: what its `mount/1`
left there reaches nobody. A controller's action, its middlewares and those in `proto_opts` still
run in the connection's process: cancel a timer, leave a `pg` group and end a monitor of theirs
yourself. HTTP/2 and HTTP/3 run each request in a process of its own.

## Enabling HTTP/2

Roadrunner ships with HTTP/2 support (RFC 9113, h2spec-compliant).
Opt in via `proto_opts.protocols`. Browsers require TLS + ALPN for
HTTP/2, so pair it with `scheme => https` and a `tls` config:

```erlang
arizona_roadrunner_server:start(arizona_http, #{
    routes => Routes,
    scheme => https,
    tls => [{certfile, "priv/cert.pem"}, {keyfile, "priv/key.pem"}],
    proto_opts => #{protocols => [http1, http2]}
}).
```

Roadrunner negotiates the protocol per connection from the ALPN
offer; HTTP/1.1 clients still work on the same listener. Default
when `protocols` is omitted is `[http1]` (HTTP/1.1 only). Without TLS,
`[http1, http2]` serves HTTP/1.1 and prior-knowledge HTTP/2 (h2c) on one
port, told apart by the HTTP/2 connection preface.

## Serving gRPC

A `{grpc, Services, Opts}` route (`arizona_roadrunner_router`) serves gRPC
services beside the Arizona routes, on the same listener and port:

```erlang
arizona_roadrunner_server:start(arizona_http, #{
    routes => [
        {grpc, [chat_service], #{health => true, reflection => true}},
        {live, ~"/", home_view, #{}},
        {ws, ~"/ws", #{}}
    ],
    proto_opts => #{protocols => [http1, http2]}
}).
```

- gRPC needs HTTP/2 or HTTP/3: a listener with a gRPC route and neither in
  `protocols` refuses to start (`grpc_requires_http2`).
- A gRPC route answers POST only, and routes match in order, so list it
  first. An earlier route answering POST on every path of a service (`/:a/:b`,
  `/*rest`, `/package.Service/:method`) makes the listener refuse to start
  (`unreachable_route`); one answering POST on only some of them (a literal
  `/package.Service/Method`, `/:a/Method`) silently takes those methods; one
  answering GET only leaves the calls to the gRPC route.
- `body_buffering` is a listener option. Under the default `auto`, unary and
  server-streaming calls work, a client or bidirectional stream sees its
  requests only once the client has sent them all, and a call whose requests
  total more than the listener's `max_content_length` is answered HTTP `413`.
  `proto_opts => #{body_buffering => manual}` streams them as they arrive,
  with no cap on a call's total by default (`max_message_size` still bounds
  each message; the route's `max_content_length` option caps the total), and
  makes every Arizona route on the listener read its request body as it
  arrives too.
- A gRPC route's `middlewares` are roadrunner middlewares (modules exporting
  `call/3`, run before each call, which may refuse it with
  `roadrunner_grpc:reject/3`), not the Arizona steps and transforms the other
  route kinds take there. Any other entry stops the listener at start
  (`invalid_middleware`).
- The services are written against `roadrunner_grpc` (see roadrunner's gRPC
  guide); a method reaches live views through `arizona_pubsub`.
""".

%% --------------------------------------------------------------------
%% API function exports
%% --------------------------------------------------------------------

-ifdef(ARIZONA).
-behaviour(arizona_server).
-endif.

-export([start/2]).
-export([stop/1]).
-export([drain/2]).
-export([notify_drain/2]).
-export([recompile_routes/0]).
-export([capabilities/0]).
-export([format_error/2]).

%% --------------------------------------------------------------------
%% Ignore xref warnings
%% --------------------------------------------------------------------

-ignore_xref([start/2, stop/1]).
-ignore_xref([format_error/2]).

%% --------------------------------------------------------------------
%% Macros
%% --------------------------------------------------------------------

-define(ROUTES_KEY, arizona_roadrunner_routes).

%% --------------------------------------------------------------------
%% API Functions
%% --------------------------------------------------------------------

-doc """
Starts a roadrunner listener named `Name` configured with Arizona
routes from `Opts`.
""".
-spec start(Name, Opts) -> {ok, pid()} | {error, term()} when
    Name :: atom(),
    Opts :: map().
start(Name, Opts) ->
    without_args(fun() -> start_unless_running(Name, Opts) end).

-doc """
Stops the listener named `Name` and clears its persistent terms.
Returns `{error, not_found}` if `Name` is not a running listener.
""".
-spec stop(Name) -> ok | {error, not_found} when
    Name :: atom().
stop(Name) ->
    persistent_term:erase({?ROUTES_KEY, Name}),
    ok = arizona_roadrunner_router:forget_routes(Name),
    ok = arizona_server_registry:listener_down(Name),
    roadrunner:stop_listener(Name).

-doc """
Drains the listener named `Name`, then stops it like `stop/1`. The listen socket
closes, every connection and WebSocket session is told to wind down -- a live view
runs `handle_drain/2` and closes `1001`, which clients reconnect from -- and the
call waits up to `Timeout` milliseconds for them before the listener exits;
sessions still open then are killed. Returns `{error, not_found}` if `Name` is not
a running listener.
""".
-spec drain(Name, Timeout) -> ok | {error, not_found} when
    Name :: atom(),
    Timeout :: non_neg_integer().
drain(Name, Timeout) ->
    case whereis(Name) of
        undefined ->
            {error, not_found};
        _Pid ->
            case roadrunner_listener:drain(Name, Timeout) of
                {ok, drained} -> ok;
                {timeout, _Remaining} -> ok
            end,
            stop(Name)
    end.

-doc """
Tells every connection and WebSocket session of the listener `Name` to wind
down, as `drain/2` does, while the listener keeps accepting. Returns
`{error, not_found}` if `Name` is not a running listener.
""".
-spec notify_drain(Name, Timeout) -> ok | {error, not_found} when
    Name :: atom(),
    Timeout :: non_neg_integer().
notify_drain(Name, Timeout) ->
    case whereis(Name) of
        undefined ->
            {error, not_found};
        _Pid ->
            roadrunner_listener:notify_drain(Name, erlang:monotonic_time(millisecond) + Timeout)
    end.

-doc """
Recompiles every Arizona-managed dispatch by walking persistent
terms. Called by the dev hot reloader after a successful recompile.

Refreshes two tables in lockstep:

- `{arizona_roadrunner_dispatch, Name}` (read by
  `arizona_roadrunner_req:resolve_route/3` on WS navigate), and
- the listener's own compiled route table (read by roadrunner on
  every incoming HTTP request).

Both must move together — otherwise WS navigate sees new routes
while a fresh HTTP request still 404s against the listener's stale
table. A stashed listener that is no longer running is skipped, so it
cannot stop the others from reloading. A listener whose routes fail to
rebuild (a gRPC service or a listener middleware the reload broke) keeps
both tables as they were, and the failure is logged: the other listeners
still reload, and so does the page.
""".
-spec recompile_routes() -> ok.
recompile_routes() ->
    Terms = persistent_term:get(),
    lists:foreach(
        fun
            ({{?ROUTES_KEY, Name}, {Routes, BuildOpts}}) ->
                recompile_listener(Name, Routes, BuildOpts);
            (_) ->
                ok
        end,
        Terms
    ).

-doc "Roadrunner serves every route and reply kind.".
-spec capabilities() -> #{routes := [mcp | reload], replies := [stream | sendfile | loop]}.
capabilities() ->
    #{routes => [mcp, reload], replies => [stream, sendfile, loop]}.

-doc """
Formats runtime errors raised with an `error_info` annotation pointing at
this module. Picked up by `erl_error:format_exception/3`.
""".
-spec format_error(Reason, Stacktrace) -> ErrorInfo when
    Reason :: term(),
    Stacktrace :: [tuple()],
    ErrorInfo :: #{general := iolist()}.
format_error(options_not_a_map, _ST) ->
    #{general => "the listener options must be a map"};
format_error(transport_opts_not_a_list, _ST) ->
    #{general => "transport_opts must be a list"};
format_error(missing_routes, _ST) ->
    #{general => "the listener options have no routes => [...]"};
format_error(proto_opts_not_a_map, _ST) ->
    #{general => "proto_opts must be a map"};
format_error(https_requires_tls, [{_M, _F, _Args, _Info} | _]) ->
    #{general => "scheme => https requires tls => [...] in opts or proto_opts.tls => [...]"};
format_error(tls_with_http_scheme, [{_M, _F, _Args, _Info} | _]) ->
    #{
        general =>
            "tls => [...] implies https; drop scheme => http (or drop tls) "
            "instead of serving the configured certs' traffic in cleartext"
    };
format_error({grpc_requires_http2, Protocols}, _ST) ->
    #{
        general =>
            io_lib:format(
                "a {grpc, ...} route needs HTTP/2 or HTTP/3, but the listener serves "
                "~0tp: add http2 to proto_opts.protocols ([http1, http2] serves both "
                "on one port). Over HTTP/1.1 every gRPC call is answered 505.",
                [Protocols]
            )
    };
format_error({unsupported_transport_opt, Opt}, _ST) ->
    #{
        general =>
            io_lib:format(
                "transport_opts accepts only {port, Port}; ~tp would be silently "
                "dropped. Roadrunner takes listener/socket options (ip, "
                "socket_backlog, ...) directly in proto_opts, which is merged "
                "into the listener opts wholesale.",
                [Opt]
            )
    }.

%% --------------------------------------------------------------------
%% Internal functions
%% --------------------------------------------------------------------

%% The options may hold a TLS key and its password. Whoever starts a listener logs what
%% this raises with its stack trace, whose first entry can hold the arguments of the call
%% that raised, so each is cut to its arity: the reason and the line still say what is
%% wrong.
without_args(Fun) ->
    try
        Fun()
    catch
        Class:Reason:Stacktrace ->
            erlang:raise(Class, Reason, arizona_roadrunner_crash:without_args(Stacktrace))
    end.

start_unless_running(_Name, Opts) when not is_map(Opts) ->
    erlang:error(options_not_a_map, none, [{error_info, #{module => ?MODULE}}]);
start_unless_running(_Name, Opts) when not is_map_key(routes, Opts) ->
    erlang:error(missing_routes, none, [{error_info, #{module => ?MODULE}}]);
start_unless_running(Name, Opts0) ->
    %% A running listener of the same name owns the route stash its WS upgrades
    %% read: a clash is refused before anything is built or written, or they
    %% would resolve against the rejected routes until roadrunner refused it.
    case whereis(Name) of
        undefined ->
            start_new(Name, Opts0);
        Pid ->
            {error, {already_started, Pid}}
    end.

start_new(_Name, #{proto_opts := ProtoOpts}) when not is_map(ProtoOpts) ->
    %% Without them: a TLS key and its password may be in there.
    erlang:error(proto_opts_not_a_map, none, [{error_info, #{module => ?MODULE}}]);
start_new(Name, Opts0) ->
    %% Arizona does not list roadrunner as an application (a server-less consumer
    %% never boots it), so the adapter starts it on its first listener.
    {ok, _} = application:ensure_all_started(roadrunner),
    %% Resolve `{env, ...}` references (port, tls paths, proto_opts, ...) before
    %% reading any option. `resolve/1` leaves the route tuples untouched, so
    %% `Routes` is unchanged; it is idempotent, so a caller that already resolved
    %% loses nothing.
    #{routes := Routes} = Opts = arizona_config:resolve(Opts0),
    %% The listener option set (compress, error_template, the reload route's URL) is
    %% core's, baked into each live route's state (read back by `arizona_http` on
    %% a render crash) rather than a single global term two listeners would
    %% fight over.
    BuildOpts = arizona_route:build_opts(Routes, Opts),
    Port = port_from_opts(Opts),
    UserProtoOpts = arizona_roadrunner_crash:around(
        show_crashes_as_arizona(maps:get(proto_opts, Opts, #{}))
    ),
    %% Build the route table and validate (and inject) TLS before any
    %% persistent_term write, so a misconfig crashes cleanly instead of leaving
    %% a half-written dispatch behind.
    ListenerOpts = maybe_inject_tls(
        UserProtoOpts#{
            port => Port,
            routes => arizona_roadrunner_router:routes(Routes, BuildOpts)
        },
        Opts
    ),
    ok = check_grpc_protocols(Routes, maps:get(protocols, ListenerOpts, [http1])),
    start_listener(Name, ListenerOpts, {Routes, BuildOpts}).

%% Roadrunner hides the values in the log of a crash. When Arizona's logs show them, by its
%% `log` env or with the dev reloader on, this one does too, unless the listener's `log` says
%% otherwise.
show_crashes_as_arizona(ProtoOpts) ->
    case {arizona_error:shows_values(), ProtoOpts} of
        {true, #{log := #{} = Log}} -> ProtoOpts#{log := maps:merge(#{redact => false}, Log)};
        {true, #{log := _}} -> ProtoOpts;
        {true, #{}} -> ProtoOpts#{log => #{redact => false}};
        {_, _} -> ProtoOpts
    end.

%% gRPC runs over HTTP/2 or HTTP/3 only: over HTTP/1.1 every call would be
%% answered `505`, so a listener that serves neither refuses a gRPC route.
check_grpc_protocols(Routes, Protocols) ->
    case
        lists:any(fun(Route) -> element(1, Route) =:= grpc end, Routes) andalso
            not lists:any(fun carries_grpc/1, Protocols)
    of
        true ->
            erlang:error(
                {grpc_requires_http2, Protocols},
                [Routes, Protocols],
                [{error_info, #{module => ?MODULE}}]
            );
        false ->
            ok
    end.

carries_grpc({Protocol, _Opts}) -> carries_grpc(Protocol);
carries_grpc(Protocol) -> Protocol =:= http2 orelse Protocol =:= http3.

%% The routes are written BEFORE the listener starts so its first WS upgrade
%% already resolves, which is also why a failed start must put back whatever
%% was there: a stash for a listener that never came up sends
%% `recompile_routes/0` to a dead process. The registry hears of the listener
%% only once it is up, so a failed start never turns dev mode on.
start_listener(Name, ListenerOpts, {Routes, _BuildOpts} = Stash) ->
    Previous = persistent_term:get({?ROUTES_KEY, Name}, undefined),
    ok = put_routes(Name, Stash),
    case roadrunner:start_listener(Name, ListenerOpts) of
        {ok, _Pid} = Ok ->
            ok = arizona_server_registry:listener_up(?MODULE, Name, Routes),
            Ok;
        {error, _Reason} = Error ->
            ok = restore_routes(Name, Previous),
            Error
    end.

%% Store this listener's WS dispatch under its own `{dispatch, Name}` key so a
%% second listener does not overwrite it, and stash {Routes, BuildOpts}
%% together so `recompile_routes/0` can replay the user's original build-time
%% choices (e.g. `compress => false`) on hot reload.
put_routes(Name, {Routes, BuildOpts} = Stash) ->
    ok = arizona_roadrunner_router:compile_routes(Routes, BuildOpts, Name),
    persistent_term:put({?ROUTES_KEY, Name}, Stash).

restore_routes(Name, undefined) ->
    true = persistent_term:erase({?ROUTES_KEY, Name}),
    arizona_roadrunner_router:forget_routes(Name);
restore_routes(Name, Previous) ->
    put_routes(Name, Previous).

%% A listener can be gone while its stash survives (stopped behind
%% `stop/1`'s back, or its supervisor gave up on it); one such listener must
%% not abort the reload for every listener after it.
%% Rebuilding the routes runs the app's own code (a gRPC service's `rpcs/0`
%% through roadrunner's `init_route`, a listener middleware's `init/1`), so an
%% edit can break it mid-session. That listener keeps its tables and the
%% failure is logged, rather than the raise stopping the other listeners'
%% reload and the reloader's broadcast. The dispatch is stored only once the
%% listener took its new table, so the two never disagree.
recompile_listener(Name, Routes, BuildOpts) ->
    try
        Dispatch = arizona_roadrunner_router:dispatch(Routes, BuildOpts),
        ListenerRoutes = arizona_roadrunner_router:routes(Routes, BuildOpts),
        ok = reload_listener_routes(Name, ListenerRoutes),
        ok = arizona_roadrunner_router:put_dispatch(Name, Dispatch)
    catch
        Class:Reason:Stacktrace ->
            logger:error(
                "listener ~p keeps its routes: rebuilding them failed~n~ts",
                [Name, erl_error:format_exception(Class, Reason, Stacktrace)]
            )
    end.

reload_listener_routes(Name, ListenerRoutes) ->
    try
        roadrunner_listener:reload_routes(Name, ListenerRoutes)
    catch
        exit:{noproc, _} -> ok
    end.

%% The listen port, by deliberate precedence: `transport_opts`'s `{port, Port}`
%% (the explicit sugar) wins, then `proto_opts.port`, then the 4040 default -- a
%% present-but-portless `transport_opts` no longer silently clobbers
%% `proto_opts.port`. `transport_opts` accepts ONLY `{port, Port}`: roadrunner
%% takes every other listener/socket option (`ip`, `socket_backlog`, ...)
%% directly in its flat listener-opts map, which `proto_opts` already merges
%% into wholesale -- so any other entry here would be silently dropped, and
%% errors up front instead (before any persistent_term is written).
port_from_opts(Opts) ->
    TransportOpts = maps:get(transport_opts, Opts, []),
    ok = check_transport_opts(TransportOpts),
    case lists:keyfind(port, 1, TransportOpts) of
        {port, Port} ->
            Port;
        false ->
            ProtoOpts = maps:get(proto_opts, Opts, #{}),
            maps:get(port, ProtoOpts, 4040)
    end.

check_transport_opts([]) ->
    ok;
check_transport_opts([{port, _Port} | Rest]) ->
    check_transport_opts(Rest);
%% Its name alone: a TLS `password` ends up here by mistake.
check_transport_opts([Opt | _Rest]) ->
    erlang:error(
        {unsupported_transport_opt, option_name(Opt)}, none, [{error_info, #{module => ?MODULE}}]
    );
check_transport_opts(_NoList) ->
    erlang:error(transport_opts_not_a_list, none, [{error_info, #{module => ?MODULE}}]).

option_name(Opt) when is_atom(Opt) -> Opt;
option_name(Opt) when is_tuple(Opt), is_atom(element(1, Opt)) -> element(1, Opt);
option_name(_Opt) -> unknown.

%% Translate the `scheme => https` shorthand into roadrunner's
%% `tls => [...]` listener opt. Top-level `tls` overrides
%% `proto_opts.tls` (which has already flowed into `ListenerOpts`).
%% Roadrunner turns TLS on from the `tls` listener opt alone, so `tls`
%% with no `scheme` means https; dropping it (the old behaviour) served
%% the configured certs' traffic in cleartext on the same port, the same
%% silent-downgrade footgun as `scheme => https` with no certs. Both
%% halves of the contradiction now fail loudly instead: no certs for
%% https, and an explicit `scheme => http` beside certs.
maybe_inject_tls(ListenerOpts, #{scheme := https, tls := Tls}) ->
    ListenerOpts#{tls => Tls};
maybe_inject_tls(#{tls := _} = ListenerOpts, #{scheme := https}) ->
    ListenerOpts;
maybe_inject_tls(_ListenerOpts, #{scheme := https}) ->
    erlang:error(https_requires_tls, none, [{error_info, #{module => ?MODULE}}]);
maybe_inject_tls(_ListenerOpts, #{scheme := http, tls := _}) ->
    erlang:error(tls_with_http_scheme, none, [{error_info, #{module => ?MODULE}}]);
maybe_inject_tls(ListenerOpts, #{tls := Tls}) ->
    ListenerOpts#{tls => Tls};
maybe_inject_tls(ListenerOpts, _Opts) ->
    ListenerOpts.
