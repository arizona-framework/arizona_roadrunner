-module(arizona_roadrunner_crash_SUITE).
-moduledoc """
A crash in the app's code is logged, by Roadrunner and by proc_lib, without the request: no
cookie, header, query or body of the visitor. The metadata of a line is the server's: Roadrunner
puts the path with its query there, crash or not.
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0]).
-export([init_per_suite/1]).
-export([end_per_suite/1]).
-export([init_per_testcase/2]).

-export([crash_is_logged_without_the_request/1]).
-export([upgrade_crash_is_logged_without_the_request/1]).
-export([log_says_what_is_wrong/1]).
-export([older_arizona_shows_only_the_form/1]).
-export([missing_key_is_named/1]).
-export([crash_is_answered_with_500/1]).
-export([dev_reloader_shows_the_crash/1]).
-export([listener_middleware_catches_a_throw_whole/1]).
-export([uncaught_throw_is_logged_without_the_request/1]).

%% logger handler callback
-export([log/2]).

-define(SECRETS, ["S3CRETCOOKIE", "S3CRETAUTH", "S3CRETQUERY", "S3CRETBODY"]).

all() ->
    [
        crash_is_logged_without_the_request,
        upgrade_crash_is_logged_without_the_request,
        log_says_what_is_wrong,
        older_arizona_shows_only_the_form,
        missing_key_is_named,
        crash_is_answered_with_500,
        dev_reloader_shows_the_crash,
        listener_middleware_catches_a_throw_whole,
        uncaught_throw_is_logged_without_the_request
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(arizona),
    Port = pick_port(),
    C = arizona_roadrunner_crash_controller,
    Checked = #{action => fine, middlewares => [{C, check}]},
    {ok, _} = arizona_roadrunner_server:start(crashes, #{
        transport_opts => [{port, Port}],
        routes => [
            {post, <<"/", (atom_to_binary(Action))/binary>>, C, #{action => Action}}
         || Action <- [
                no_clause,
                bad_match,
                thrown,
                linked,
                loop,
                streamed,
                bare_reply,
                text_status,
                bad_header,
                missing_key,
                swapped_reply,
                no_server,
                stream_without_fun
            ]
        ] ++
            [
                {post, ~"/checked", C, Checked},
                {live, ~"/page", C, #{middlewares => [{C, refuse}]}},
                {ws, ~"/ws", #{}}
            ]
    }),
    [{port, Port} | Config].

end_per_suite(Config) when is_list(Config) ->
    ok = arizona_roadrunner_server:stop(crashes),
    ok = application:stop(arizona).

%% Arizona has `arizona_crash` since 0.6.1. Beside an older one the log says less.
init_per_testcase(Case, Config) ->
    IsOlder = code:ensure_loaded(arizona_crash) =/= {module, arizona_crash},
    case lists:member(Case, [log_says_what_is_wrong, missing_key_is_named]) of
        true when IsOlder -> {skip, "beside an older arizona"};
        _ when Case =:= older_arizona_shows_only_the_form, not IsOlder ->
            {skip, "beside a newer one"};
        _ ->
            Config
    end.

crash_is_logged_without_the_request(Config) ->
    [
        logged_without_secrets(Path, fun() -> post(Config, Path) end)
     || Path <- [
            ~"/no_clause",
            ~"/bad_match",
            ~"/thrown",
            ~"/linked",
            ~"/loop",
            ~"/streamed",
            ~"/checked"
        ]
    ].

upgrade_crash_is_logged_without_the_request(Config) ->
    logged_without_secrets(~"/ws", fun() -> upgrade(Config) end).

%% An app may throw an improper list.
-dialyzer({no_improper_lists, older_arizona_shows_only_the_form/1}).
older_arizona_shows_only_the_form(Config) when is_list(Config) ->
    Raised = fun(Class, Reason) ->
        try
            arizona_roadrunner_crash:without_request(fun() -> erlang:raise(Class, Reason, []) end)
        catch
            Class1:Reason1 -> {Class1, Reason1}
        end
    end,
    [
        ?assertEqual({Class, Expected}, Raised(Class, Reason))
     || Class <- [error, exit],
        {Reason, Expected} <- [
            {{badmatch, {error, enoent}}, {badmatch, {error, enoent}}},
            {{badmatch, #{~"password" => ~"secret"}}, {badmatch, redacted}},
            {{told, "secret", [secret], 5511987654321}, {told, redacted, redacted, redacted}},
            {~"secret", redacted},
            {noproc, noproc}
        ]
    ],
    %% What is thrown may be a reply that somebody catches.
    Page = binary:copy(~"<p>taken</p>", 1000),
    [
        ?assertEqual({throw, Reply}, Raised(throw, Reply))
     || Reply <- [{respond, 422, Page}, {halt, 404}, [stop, "text"], {error, {taken, "name"}}]
    ],
    Deep = lists:foldl(fun(_, Acc) -> [Acc] end, 1, lists:seq(1, 700)),
    [
        ?assertEqual({throw, Expected}, Raised(throw, Thrown))
     || {Thrown, Expected} <- [
            {{respond, 302, [{~"set-cookie", ~"secret"}]}, {respond, redacted, redacted}},
            {{respond, 302, [{"Set-Cookie", "secret"}]}, {respond, redacted, redacted}},
            {{refused, {'Cookie', ~"secret"}}, {refused, {'Cookie', redacted}}},
            {{go, ~"/in", #{method => ~"GET"}}, {go, redacted, redacted}},
            {{seen, [a | #{}]}, {seen, redacted}},
            {{deep, Deep}, {deep, redacted}}
        ]
    ].

log_says_what_is_wrong(Config) ->
    [
        begin
            Text = logged_without_secrets(Path, fun() -> post(Config, Path) end),
            [?assertNotEqual({Path, S, nomatch}, {Path, S, string:find(Text, S)}) || S <- Said]
        end
     || {Path, Said} <- [
            {~"/bare_reply", ["{200,[],redacted}"]},
            {~"/text_status", ["bad_reply", "redacted,[],"]},
            {~"/bad_header", ["bad_reply_header", "x-count", "nope"]},
            {~"/swapped_reply", ["bad_reply", "{redacted,200}"]},
            {~"/missing_key", ["missing_binding"]},
            {~"/no_server", ["noproc", "no_such_server"]}
        ]
    ].

%% `erl_error` makes its sentence from these arguments: the missing key, and those there are.
missing_key_is_named(Config) when is_list(Config) ->
    try
        arizona_roadrunner_crash:without_request(fun() ->
            arizona_template:get(nmae, #{name => ~"secret"})
        end)
    catch
        error:missing_binding:Stacktrace ->
            ?assertMatch(
                [{arizona_template, get, [nmae, #{name := Hidden}], _} | _] when is_atom(Hidden),
                Stacktrace
            )
    end.

%% Who develops sees all of a crash, the request too. The listener's own `log` wins.
dev_reloader_shows_the_crash(Config) when is_list(Config) ->
    Listeners = [
        {#{}, true},
        {#{log => #{max_crash_size => 100000}}, true},
        {#{log => #{redact => true}}, false}
    ],
    ok = application:set_env(arizona, reloader, #{enabled => true, rules => []}),
    Seen =
        try
            [{ProtoOpts, shows_the_cookie(ProtoOpts)} || {ProtoOpts, _Shown} <- Listeners]
        after
            ok = application:unset_env(arizona, reloader)
        end,
    ?assertEqual(Listeners, Seen),
    ?assertEqual(false, shows_the_cookie(#{})).

%% An app may answer with what an action throws. That works the same whether the log shows
%% values or not, or who develops would not see the fault.
listener_middleware_catches_a_throw_whole(Config) when is_list(Config) ->
    [
        with_middleware(catches, fun(Listener) ->
            ok = application:set_env(arizona, log, #{redact => Redact}),
            {ok, Login} = post(Listener, ~"/thrown_login"),
            {ok, Redirect} = post(Listener, ~"/thrown_redirect"),
            [
                ?assertMatch({Redact, <<"HTTP/1.1 302", _/binary>>}, {Redact, Answer})
             || Answer <- [Login, Redirect]
            ],
            ?assert(holds(binary_to_list(Login), "s=S3CRETCOOKIE")),
            ?assertNotEqual(nomatch, binary:match(Redirect, ~"location: /in"))
        end)
     || Redact <- [true, false]
    ].

%% A middleware that only looks at the answer, and one that makes an error of a throw.
uncaught_throw_is_logged_without_the_request(Config) when is_list(Config) ->
    Paths = [~"/thrown_login", ~"/thrown_redirect", ~"/thrown", ~"/streamed", ~"/bad_match"],
    [
        with_middleware(State, fun(Listener) ->
            [logged_without_secrets(Path, fun() -> post(Listener, Path) end) || Path <- Paths]
        end)
     || State <- [lets_pass, {raises, error}, {raises, exit}]
    ].

with_middleware(State, Test) ->
    Port = pick_port(),
    C = arizona_roadrunner_crash_controller,
    {ok, _} = arizona_roadrunner_server:start(with_middleware, #{
        transport_opts => [{port, Port}],
        proto_opts => #{middlewares => [{C, State}]},
        routes => [
            {post, <<"/", (atom_to_binary(Action))/binary>>, C, #{action => Action}}
         || Action <- [thrown_login, thrown_redirect, thrown, streamed, bad_match]
        ]
    }),
    try
        Test([{port, Port}])
    after
        ok = application:unset_env(arizona, log),
        ok = arizona_roadrunner_server:stop(with_middleware)
    end.

pick_port() ->
    {ok, Listen} = gen_tcp:listen(0, []),
    {ok, Port} = inet:port(Listen),
    ok = gen_tcp:close(Listen),
    Port.

shows_the_cookie(ProtoOpts) ->
    Port = pick_port(),
    {ok, _} = arizona_roadrunner_server:start(dev_crashes, #{
        transport_opts => [{port, Port}],
        proto_opts => ProtoOpts,
        routes => [
            {post, ~"/bad_match", arizona_roadrunner_crash_controller, #{action => bad_match}}
        ]
    }),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self()}),
    try
        {ok, _Answer} = post([{port, Port}], ~"/bad_match"),
        Text = lists:flatten(io_lib:format("~0tp", [reports()])),
        ?assertNotEqual(nomatch, string:find(Text, "badmatch")),
        holds(Text, "S3CRETCOOKIE")
    after
        ok = logger:remove_handler(?MODULE),
        ok = arizona_roadrunner_server:stop(dev_crashes)
    end.

%% A fault that is known before the status is sent is not a `200` that breaks off.
crash_is_answered_with_500(Config) ->
    [
        ?assertMatch({Path, {ok, <<"HTTP/1.1 500", _/binary>>}}, {Path, post(Config, Path)})
     || Path <- [~"/no_clause", ~"/bare_reply", ~"/no_server", ~"/stream_without_fun", ~"/checked"]
    ].

%% The crash `Request` causes is logged, with the place it happened at and no secret.
logged_without_secrets(Path, Request) ->
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self()}),
    try
        {ok, _Answer} = Request(),
        Text = lists:flatten(io_lib:format("~0tp", [reports()])),
        ?assertNotEqual({Path, nomatch}, {Path, string:find(Text, "arizona_")}),
        [?assertEqual({Path, S, false}, {Path, S, holds(Text, S)}) || S <- ?SECRETS],
        Text
    after
        ok = logger:remove_handler(?MODULE)
    end.

%% As text, or as the numbers of its bytes.
holds(Text, Secret) ->
    Bytes = lists:flatten(lists:join(",", [integer_to_list(C) || C <- Secret])),
    string:find(Text, Secret) =/= nomatch orelse string:find(Text, Bytes) =/= nomatch.

%% Without the `path` Roadrunner adds to the metadata of every line, crash or not: it has
%% the query.
log(#{meta := Meta} = Event, #{config := Pid}) ->
    Pid ! {?MODULE, Event#{meta => maps:remove(path, Meta)}}.

%% Every report until none comes for a while: they come from other processes.
reports() ->
    receive
        {?MODULE, Event} -> [Event | more_reports()]
    after 5000 -> []
    end.

more_reports() ->
    receive
        {?MODULE, Event} -> [Event | more_reports()]
    after 300 -> []
    end.

post(Config, Path) ->
    send(Config, [~"POST ", Path, ~"?q=S3CRETQUERY"], ~"content-length: 12\r\n\r\nb=S3CRETBODY").

upgrade(Config) ->
    send(Config, ~"GET /ws?_az_path=/page&q=S3CRETQUERY", [
        ~"connection: Upgrade\r\nupgrade: websocket\r\nsec-websocket-version: 13\r\n",
        ~"sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    ]).

send(Config, Line, Rest) ->
    {ok, Sock} = gen_tcp:connect("localhost", ?config(port, Config), [binary, {active, false}]),
    ok = gen_tcp:send(Sock, [
        Line,
        ~" HTTP/1.1\r\nhost: localhost\r\ncookie: s=S3CRETCOOKIE\r\n",
        ~"authorization: Bearer S3CRETAUTH\r\n",
        Rest
    ]),
    %% It stays open until the case ends: a server may stop a request whose client is gone before
    %% it has logged the crash.
    gen_tcp:recv(Sock, 0, 5000).
