-module(arizona_roadrunner_page_SUITE).
-moduledoc """
The process a page is rendered in. Over HTTP/1.1 all requests of a connection run in its process,
behind a proxy those of different visitors, so what a page leaves there must not reach the event
stream of the next one.
""".
-include_lib("stdlib/include/assert.hrl").

-export([all/0]).
-export([init_per_suite/1]).
-export([end_per_suite/1]).

-export([event_stream_gets_nothing_of_the_last_page/1]).
-export([page_keeps_what_belongs_to_the_connection/1]).
-export([page_has_the_connections_process_without_a_controller/1]).
-export([crashed_page_is_answered_as_ever/1]).
-export([page_ends_with_its_connection/1]).
-export([refused_upgrade_ends_the_connection/1]).
-export([page_reads_a_body_that_is_still_to_come/1]).

all() ->
    [
        event_stream_gets_nothing_of_the_last_page,
        page_keeps_what_belongs_to_the_connection,
        page_has_the_connections_process_without_a_controller,
        crashed_page_is_answered_as_ever,
        page_ends_with_its_connection,
        refused_upgrade_ends_the_connection,
        page_reads_a_body_that_is_still_to_come
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(arizona),
    Config.

end_per_suite(Config) when is_list(Config) ->
    ok = application:stop(arizona).

event_stream_gets_nothing_of_the_last_page(Config) when is_list(Config) ->
    [gets_nothing_of_the_last_page(Action) || Action <- [handle, streams]].

gets_nothing_of_the_last_page(Action) ->
    with_listener([events(Action)], fun(Sock) ->
        <<"HTTP/1.1 200", _/binary>> = get(Sock, ~"/page"),
        ok = ask(Sock, ~"/events"),
        ok = await_bob(100),
        %% The timer and the late answer have come by then.
        timer:sleep(400),
        ok = arizona_pubsub:broadcast(alice, ~"alice's message"),
        lists:foreach(
            fun(Pid) -> Pid ! ~"alice's group" end, pg:get_members(arizona_pubsub, {alice, group})
        ),
        ok = arizona_pubsub:broadcast(bob, ~"last"),
        Stream = until(Sock, ~"last", <<>>),
        ?assertEqual({Stream, nomatch}, {Stream, binary:match(Stream, ~"alice")})
    end).

%% The dictionary a middleware of the listener wrote to, and the logger's metadata after it.
page_keeps_what_belongs_to_the_connection(Config) when is_list(Config) ->
    with_listener([events()], fun(Sock) ->
        Page = get(Sock, ~"/page"),
        ?assertNotEqual(nomatch, binary:match(Page, ~"from the middleware")),
        Id = header(~"x-request-id", Page),
        ?assertEqual({Page, Id}, {Page, header(~"x-logged-id", Page)}),
        ?assertNotEqual(pid(Page), pid(get(Sock, ~"/page")))
    end).

page_has_the_connections_process_without_a_controller(Config) when is_list(Config) ->
    with_listener([], fun(Sock) ->
        ?assertEqual(pid(get(Sock, ~"/page")), pid(get(Sock, ~"/page")))
    end).

%% In a process of its own and in the connection's: the same answer, and the connection serves on.
crashed_page_is_answered_as_ever(Config) when is_list(Config) ->
    [Own, Shared] = [
        with_listener(Routes, fun(Sock) ->
            [Head, Body] = binary:split(get(Sock, ~"/crash", ~"Request ID: "), ~"\r\n\r\n"),
            <<"HTTP/1.1 500", _/binary>> = Head,
            <<"HTTP/1.1 200", _/binary>> = get(Sock, ~"/page"),
            [Text, _Id] = binary:split(Body, ~"Request ID: "),
            Text
        end)
     || Routes <- [[events()], []]
    ],
    ?assertEqual(Shared, Own).

%% As the connection's process did: whoever kills one, by a drain's deadline for one, ends both.
page_ends_with_its_connection(Config) when is_list(Config) ->
    true = register(waits_for_page, self()),
    ok = with_listener([events()], fun(Sock) ->
        ok = ask(Sock, ~"/waits"),
        Page =
            receive
                {waits, Pid} -> Pid
            after 5000 -> ct:fail(no_page)
            end,
        {links, [Connection]} = process_info(Page, links),
        Monitor = monitor(process, Page),
        exit(Connection, kill),
        receive
            {'DOWN', Monitor, process, Page, killed} -> ok
        after 5000 -> ct:fail(page_goes_on)
        end
    end),
    true = unregister(waits_for_page).

%% The page's middlewares run in its process, and leave there what the next visitor would get.
refused_upgrade_ends_the_connection(Config) when is_list(Config) ->
    [
        with_listener([events()], fun(Sock) ->
            ok = gen_tcp:send(Sock, [
                ~"GET /ws?_az_path=",
                Path,
                ~" HTTP/1.1\r\nhost: localhost\r\nconnection: Upgrade\r\nupgrade: websocket\r\n",
                ~"sec-websocket-version: 13\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
            ]),
            Answer = to_the_end(Sock, <<>>),
            ?assertEqual({Path, Status}, {Path, binary:part(Answer, 9, 3)})
        end)
     || {Path, Status} <- [{~"/refused", ~"302"}, {~"/crashed", ~"500"}, {~"/nowhere", ~"404"}]
    ].

%% With `{active, N}` it comes as messages to the connection's process.
page_reads_a_body_that_is_still_to_come(Config) when is_list(Config) ->
    ProtoOpts = #{body_buffering => manual, protocols => [{http1, #{active => 10}}]},
    with_listener([events()], ProtoOpts, fun(Sock) ->
        Half = binary:copy(~"x", 15000),
        ok = gen_tcp:send(Sock, [
            ~"GET /reads HTTP/1.1\r\nhost: localhost\r\ncontent-length: 30000\r\n\r\n", Half
        ]),
        timer:sleep(100),
        ok = gen_tcp:send(Sock, Half),
        ?assertMatch(<<"HTTP/1.1 200", _/binary>>, to_the_end(Sock, <<>>))
    end).

to_the_end(Sock, Read) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, More} -> to_the_end(Sock, <<Read/binary, More/binary>>);
        {error, closed} -> Read
    end.

events() ->
    events(handle).

events(Action) ->
    {get, ~"/events", arizona_roadrunner_leaving, #{state => events, action => Action}}.

with_listener(Routes, Test) ->
    with_listener(Routes, #{}, Test).

with_listener(Routes, ProtoOpts, Test) ->
    Port = pick_port(),
    C = arizona_roadrunner_leaving,
    {ok, _} = arizona_roadrunner_server:start(?MODULE, #{
        transport_opts => [{port, Port}],
        proto_opts => ProtoOpts#{middlewares => [arizona_roadrunner_leaving]},
        routes => [
            {live, ~"/page", arizona_roadrunner_leaving, #{}},
            {live, ~"/crash", arizona_roadrunner_leaving, #{bindings => #{does => crash}}},
            {live, ~"/refused", arizona_roadrunner_leaving, #{middlewares => [{C, refuse}]}},
            {live, ~"/crashed", arizona_roadrunner_leaving, #{middlewares => [{C, crash}]}},
            {live, ~"/reads", arizona_roadrunner_leaving, #{middlewares => [{C, read}]}},
            {live, ~"/waits", arizona_roadrunner_leaving, #{bindings => #{does => wait}}},
            {ws, ~"/ws", #{}}
            | Routes
        ]
    }),
    {ok, Sock} = gen_tcp:connect("localhost", Port, [binary, {active, false}]),
    try
        Test(Sock)
    after
        gen_tcp:close(Sock),
        ok = arizona_roadrunner_server:stop(?MODULE)
    end.

pick_port() ->
    {ok, Listen} = gen_tcp:listen(0, []),
    {ok, Port} = inet:port(Listen),
    ok = gen_tcp:close(Listen),
    Port.

ask(Sock, Path) ->
    gen_tcp:send(Sock, [~"GET ", Path, ~" HTTP/1.1\r\nhost: localhost\r\n\r\n"]).

get(Sock, Path) ->
    get(Sock, Path, ~";end").

get(Sock, Path, Last) ->
    ok = ask(Sock, Path),
    until(Sock, Last, <<>>).

until(Sock, Last, Read) ->
    case binary:match(Read, Last) of
        nomatch ->
            {ok, More} = gen_tcp:recv(Sock, 0, 5000),
            until(Sock, Last, <<Read/binary, More/binary>>);
        _ ->
            Read
    end.

header(Name, Answer) ->
    {match, [Value]} = re:run(Answer, [~"\r\n", Name, ~": ([^\r]*)"], [{capture, [1], binary}]),
    Value.

pid(Answer) ->
    %% A page has the marker of the slot before it.
    {match, [Pid]} = re:run(Answer, "pid=(?:<!--[^>]*-->)?([0-9.]+)", [{capture, [1], binary}]),
    Pid.

await_bob(Tries) when Tries > 0 ->
    case arizona_pubsub:subscribers(bob) of
        [_Pid] ->
            ok;
        [] ->
            timer:sleep(20),
            await_bob(Tries - 1)
    end.
