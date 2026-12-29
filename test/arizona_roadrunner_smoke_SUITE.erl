-module(arizona_roadrunner_smoke_SUITE).
-moduledoc """
Boots a listener through `arizona_roadrunner_server` and serves a controller route. The
adapter's full contract is verified by arizona's conformance suite, which runs
against this package from arizona's test profile.
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0]).
-export([init_per_suite/1]).
-export([end_per_suite/1]).

-export([serves_a_controller_route/1]).
-export([client_files_are_asked_for_again/1]).
-export([answers_unknown_paths_and_methods/1]).
-export([path_is_as_sent/1]).
-export([stops_once/1]).
-export([error_template_is_threaded_only_when_set/1]).
-export([named_report_shows_the_crash/1]).
-export([crashing_template_is_plain_text/1]).
-export([unconfigured_crash_is_plain_text/1]).
-export([configured_template_answers_the_crash/1]).
-export([refused_start_tells_no_secret/1]).
-export([refused_start_returns_no_secret/1]).
-export([each_request_gets_its_own_id/1]).
-export([websocket_crash_tells_no_session/1]).
-export([asset_with_a_cache_ttl_is_served_from_memory/1]).

all() ->
    [
        serves_a_controller_route,
        client_files_are_asked_for_again,
        answers_unknown_paths_and_methods,
        path_is_as_sent,
        stops_once,
        error_template_is_threaded_only_when_set,
        named_report_shows_the_crash,
        crashing_template_is_plain_text,
        unconfigured_crash_is_plain_text,
        configured_template_answers_the_crash,
        refused_start_tells_no_secret,
        refused_start_returns_no_secret,
        each_request_gets_its_own_id,
        websocket_crash_tells_no_session,
        asset_with_a_cache_ttl_is_served_from_memory
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(arizona),
    Port = pick_port(),
    {ok, _} = arizona_roadrunner_server:start(smoke, #{
        transport_opts => [{port, Port}],
        routes => [
            {asset, ~"/client", {priv_dir, arizona, "static/assets/js"}},
            {asset, ~"/own", {priv_dir, arizona, "static/assets/js"}, #{
                cache_control => ~"max-age=5"
            }},
            {asset, ~"/other", {dir, filename:join(code:lib_dir(arizona_roadrunner), "ebin")}},
            {get, ~"/hello", arizona_roadrunner_smoke_controller, #{state => #{body => ~"hi"}}},
            {get, ~"/id", arizona_roadrunner_smoke_controller, #{state => request_id}}
        ]
    }),
    [{port, Port} | Config].

end_per_suite(Config) when is_list(Config) ->
    _ = arizona_roadrunner_server:stop(smoke),
    ok = application:stop(arizona).

%% A browser asks for the client's files at each load, so it has the new ones after an
%% upgrade. A route's own word wins, and other files are left to it.
client_files_are_asked_for_again(Config) ->
    [
        begin
            {200, Head, _Body} = request_head(Config, ~"GET", Path),
            ?assertEqual({Path, Expected}, {Path, cache_control(Head)})
        end
     || {Path, Expected} <- [
            {~"/client/arizona.min.js", ~"no-cache"},
            {~"/own/arizona.min.js", ~"max-age=5"},
            {~"/other/arizona_roadrunner.app", none}
        ]
    ].

cache_control(Head) ->
    case re:run(Head, ~"\r\ncache-control: ([^\r]*)", [{capture, all_but_first, binary}]) of
        {match, [Value]} -> Value;
        nomatch -> none
    end.

serves_a_controller_route(Config) ->
    ?assertMatch({200, <<"hi">>}, request(Config, ~"GET", ~"/hello")).

answers_unknown_paths_and_methods(Config) ->
    ?assertMatch({404, _}, request(Config, ~"GET", ~"/nope")),
    ?assertMatch({405, _}, request(Config, ~"POST", ~"/hello")).

path_is_as_sent(Config) when is_list(Config) ->
    Raw = ~"//%61/./b/",
    Req = arizona_roadrunner_req:new(#{
        method => ~"GET",
        target => Raw,
        path => Raw,
        version => {1, 1},
        headers => [],
        request_id => ~"0123456789abcdef"
    }),
    ?assertEqual(Raw, arizona_req:path(Req)).

stops_once(Config) when is_list(Config) ->
    {ok, _} = arizona_roadrunner_server:start(smoke_stop, #{
        transport_opts => [{port, pick_port()}],
        routes => []
    }),
    ?assertEqual(ok, arizona_roadrunner_server:stop(smoke_stop)),
    ?assertEqual({error, not_found}, arizona_roadrunner_server:stop(smoke_stop)).

%% Core has no default error template, so the listener passes `error_template` on
%% to its live routes only when its config sets one, and `reload_url` when it
%% serves a reload route.
error_template_is_threaded_only_when_set(Config) when is_list(Config) ->
    {ok, _} = arizona_roadrunner_server:start(smoke_no_page, #{
        transport_opts => [{port, pick_port()}],
        routes => []
    }),
    {ok, _} = arizona_roadrunner_server:start(smoke_page, #{
        transport_opts => [{port, pick_port()}],
        routes => [{reload, ~"/arizona/reload", #{}}],
        error_template => {my_error_template, render}
    }),
    try
        ?assertEqual(#{compress => true}, build_opts(smoke_no_page)),
        ?assertEqual(
            #{
                compress => true,
                error_template => {my_error_template, render},
                reload_url => ~"/arizona/reload"
            },
            build_opts(smoke_page)
        )
    after
        ok = arizona_roadrunner_server:stop(smoke_no_page),
        ok = arizona_roadrunner_server:stop(smoke_page)
    end.

%% A listener naming `arizona_error_template` answers an `?html` route's crash
%% with the HTML backend's crash report, naming the request's ID.
named_report_shows_the_crash(Config) when is_list(Config) ->
    Port = pick_port(),
    {ok, _} = arizona_roadrunner_server:start(smoke_report, #{
        transport_opts => [{port, Port}],
        routes => [
            {live, ~"/crash", arizona_roadrunner_smoke_crash, #{}},
            {reload, ~"/arizona/reload", #{}}
        ],
        error_template => {arizona_error_template, render}
    }),
    try
        {Status, Body} = request([{port, Port}], ~"GET", ~"/crash"),
        ?assertEqual(500, Status),
        ?assertNotEqual(nomatch, binary:match(Body, ~"<title>500 -- Server Error</title>")),
        ?assertNotEqual(nomatch, binary:match(Body, ~"crash_on_mount")),
        ?assertNotEqual(nomatch, binary:match(Body, ~"Request ID: "))
    after
        ok = arizona_roadrunner_server:stop(smoke_report)
    end.

%% A listener error template that crashes is answered with plain text naming
%% only the request's ID, never the crash.
crashing_template_is_plain_text(Config) when is_list(Config) ->
    Port = pick_port(),
    {ok, _} = arizona_roadrunner_server:start(smoke_crashing_template, #{
        transport_opts => [{port, Port}],
        routes => [
            {live, ~"/crash", arizona_roadrunner_smoke_crash, #{}},
            {reload, ~"/arizona/reload", #{}}
        ],
        error_template => {arizona_roadrunner_smoke_error_page, crash}
    }),
    try
        {Status, Head, Body} = request_head([{port, Port}], ~"GET", ~"/crash"),
        ?assertEqual(500, Status),
        ?assertNotEqual(nomatch, binary:match(Head, ~"content-type: text/plain")),
        ?assertMatch(
            {match, _}, re:run(Body, ~"^Internal Server Error\nRequest ID: [0-9a-f]{16}\n$")
        )
    after
        ok = arizona_roadrunner_server:stop(smoke_crashing_template)
    end.

%% With no `error_template` there is no page, on a listener serving a reload route
%% too: plain text naming only the request's ID, which the adapter generated,
%% never cached.
unconfigured_crash_is_plain_text(Config) when is_list(Config) ->
    Port = pick_port(),
    {ok, _} = arizona_roadrunner_server:start(smoke_unconfigured, #{
        transport_opts => [{port, Port}],
        routes => [
            {live, ~"/crash", arizona_roadrunner_smoke_crash, #{}},
            {reload, ~"/arizona/reload", #{}}
        ]
    }),
    try
        {Status, Head, Body} = request_head([{port, Port}], ~"GET", ~"/crash"),
        ?assertEqual(500, Status),
        ?assertNotEqual(nomatch, binary:match(Head, ~"content-type: text/plain")),
        ?assertNotEqual(nomatch, binary:match(Head, ~"cache-control: no-store")),
        ?assertMatch(
            {match, _}, re:run(Body, ~"^Internal Server Error\nRequest ID: [0-9a-f]{16}\n$")
        )
    after
        ok = arizona_roadrunner_server:stop(smoke_unconfigured)
    end.

%% The listener's `error_template` answers the crash.
configured_template_answers_the_crash(Config) when is_list(Config) ->
    Port = pick_port(),
    {ok, _} = arizona_roadrunner_server:start(smoke_configured_template, #{
        transport_opts => [{port, Port}],
        routes => [{live, ~"/crash", arizona_roadrunner_smoke_crash, #{}}],
        error_template => {arizona_roadrunner_smoke_error_page, render}
    }),
    try
        {Status, Head, Body} = request_head([{port, Port}], ~"GET", ~"/crash"),
        ?assertEqual(500, Status),
        ?assertNotEqual(nomatch, binary:match(Head, ~"content-type: text/html")),
        %% The page's own markup holds the ID (slot markers sit around it).
        ?assertNotEqual(nomatch, binary:match(Body, ~"Sorry. Request ID: ")),
        ?assertMatch({match, _}, re:run(Body, ~"-->[0-9a-f]{16}<!--")),
        ?assertEqual(nomatch, binary:match(Body, ~"crash_on_mount"))
    after
        ok = arizona_roadrunner_server:stop(smoke_configured_template)
    end.

%% Each request carries roadrunner's own ID, a fresh one per request.
each_request_gets_its_own_id(Config) when is_list(Config) ->
    Ids = [request_id_of(Config) || _ <- lists:seq(1, 3)],
    ?assertEqual(3, length(lists:usort(Ids))),
    [?assertMatch({match, _}, re:run(Id, ~"^[0-9a-f]{16}$")) || Id <- Ids].

request_id_of(Config) ->
    {200, Id} = request(Config, ~"GET", ~"/id"),
    Id.

%% Once served, a file with `cache_ttl_ms` no longer needs the disk; one without does.
asset_with_a_cache_ttl_is_served_from_memory(Config) ->
    Dir = filename:join(?config(priv_dir, Config), "assets"),
    File = filename:join(Dir, "app.js"),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, ~"content"),
    %% A file changed within the last two seconds is not held yet.
    ok = file:change_time(File, {{2026, 1, 1}, {0, 0, 0}}),
    Port = pick_port(),
    {ok, _} = arizona_roadrunner_server:start(smoke_assets, #{
        transport_opts => [{port, Port}],
        routes => [
            {asset, ~"/cached", {dir, Dir}, #{cache_ttl_ms => infinity}},
            {asset, ~"/fresh", {dir, Dir}}
        ]
    }),
    Get = fun(Path) -> request([{port, Port}], ~"GET", Path) end,
    ?assertEqual({200, ~"content"}, Get(~"/cached/app.js")),
    ?assertEqual({200, ~"content"}, Get(~"/fresh/app.js")),
    ok = file:delete(File),
    ?assertEqual({200, ~"content"}, Get(~"/cached/app.js")),
    ?assertMatch({404, _}, Get(~"/fresh/app.js")),
    ok = arizona_roadrunner_server:stop(smoke_assets).

%% The build options a listener's routes were compiled with.
build_opts(Name) ->
    {_Routes, BuildOpts} = persistent_term:get({arizona_roadrunner_routes, Name}),
    BuildOpts.

%% The server logs what this one raises, with the session among the arguments. Arizona's
%% socket catches and logs a crash after it.
websocket_crash_tells_no_session(Config) when is_list(Config) ->
    try arizona_roadrunner_ws:init(#{req => ~"S3CRET"}) of
        Result -> error({no_crash, Result})
    catch
        Class:Reason:Stacktrace ->
            Told = lists:flatten(io_lib:format("~0tp", [{Class, Reason, Stacktrace}])),
            ?assertEqual(nomatch, string:find(Told, "S3CRET")),
            ?assertNotEqual(nomatch, string:find(Told, "arizona_ws"))
    end.

%% A listener's options may hold a TLS key and its password, and an app that starts one
%% itself logs what the start raises, stack trace included.
refused_start_tells_no_secret(Config) when is_list(Config) ->
    Tls = [{key, {'PrivateKeyInfo', ~"S3CRETKEY"}}, {password, "S3CRETPASS"}],
    Https = #{scheme => https, tls => Tls, routes => []},
    [
        try arizona_roadrunner_server:start(refused, Opts) of
            Started -> error({started, Started})
        catch
            error:Reason:Stacktrace ->
                Told = lists:flatten(io_lib:format("~0tp", [{Reason, Stacktrace}])),
                [
                    ?assertEqual({Name, nomatch}, {Name, string:find(Told, Secret)})
                 || Secret <- ["S3CRETKEY", "S3CRETPASS"]
                ],
                %% What is wrong is still told.
                ?assertEqual(Name, error_name(Reason))
        end
     || {Name, Opts} <:- [
            {tls_with_http_scheme, Https#{scheme => http}},
            {https_requires_tls, #{scheme => https, routes => [], proto_opts => #{x => Tls}}},
            {unsupported_transport_opt, #{routes => [], transport_opts => Tls}},
            {transport_opts_not_a_list, #{routes => [], transport_opts => maps:from_list(Tls)}},
            {invalid_grpc_route, Https#{routes => [{grpc, [], Tls}]}},
            {proto_opts_not_a_map, #{routes => [], proto_opts => [{tls, Tls}]}},
            {missing_routes, maps:remove(routes, Https)},
            {options_not_a_map, maps:to_list(Https)}
        ]
    ].

%% Neither what the start returns nor what is logged meanwhile.
refused_start_returns_no_secret(Config) when is_list(Config) ->
    File = code:which(?MODULE),
    Taken = proplists:get_value(port, Config),
    Log = arizona_roadrunner_crash_SUITE,
    ok = logger:add_handler(?MODULE, Log, #{config => self()}),
    try
        [
            begin
                {error, Reason} = arizona_roadrunner_server:start(refused, #{
                    transport_opts => [{port, Port}], tls => Tls, routes => []
                }),
                Text = lists:flatten(io_lib:format("~0tp", [[Reason | logged(Log)]])),
                ?assertEqual({Name, nomatch}, {Name, string:find(Text, "S3CRET")}),
                ?assertNotEqual({Name, nomatch}, {Name, string:find(Text, atom_to_list(Name))})
            end
         || {Name, Port, Tls} <- [
                {eaddrinuse, Taken, [
                    {cert, ~"C"}, {key, {'PrivateKeyInfo', ~"S3CRET"}}, {password, "S3CRET"}
                ]},
                {key, 0, [{certfile, File}, {key, ~"S3CRET"}]},
                {password, 0, [{certfile, File}, {password, {"S3CRET"}}]},
                {keyfile, 0, [{cert, ~"C"}, {keyfile, "S3CRET"}]}
            ]
        ]
    after
        ok = logger:remove_handler(?MODULE)
    end.

logged(Log) ->
    receive
        {Log, Event} -> [Event | logged(Log)]
    after 200 -> []
    end.

error_name(Reason) when is_tuple(Reason) -> element(1, Reason);
error_name(Reason) -> Reason.

%% A port the OS just handed out, so parallel runs do not collide.
pick_port() ->
    {ok, Listen} = gen_tcp:listen(0, [{reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    ok = gen_tcp:close(Listen),
    Port.

%% One HTTP/1.1 request on its own connection; the status and the body after
%% the head (the server closes, so read to the end).
request(Config, Method, Path) ->
    {Status, _Head, Body} = request_head(Config, Method, Path),
    {Status, Body}.

%% As `request/3`, with the head too, lowercased.
request_head(Config, Method, Path) ->
    {ok, Sock} = gen_tcp:connect("localhost", proplists:get_value(port, Config), [
        binary, {active, false}
    ]),
    ok = gen_tcp:send(Sock, [
        Method,
        ~" ",
        Path,
        ~" HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n",
        ~"content-length: 0\r\n\r\n"
    ]),
    Response = recv_all(Sock, <<>>),
    ok = gen_tcp:close(Sock),
    [Head, Body] = binary:split(Response, ~"\r\n\r\n"),
    <<"HTTP/1.1 ", Code:3/binary, _/binary>> = Head,
    {binary_to_integer(Code), string:lowercase(Head), Body}.

recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_all(Sock, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.
