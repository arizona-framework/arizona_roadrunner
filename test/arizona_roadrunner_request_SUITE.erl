-module(arizona_roadrunner_request_SUITE).
-moduledoc """
What arizona's conformance suite does not ask of this adapter: header fields sent
twice, bodies that cannot be read, where the answer with a file ends, and the ways to
turn TLS on.
""".
-include_lib("stdlib/include/assert.hrl").

-export([all/0]).
-export([init_per_suite/1]).
-export([end_per_suite/1]).

-export([a_field_sent_twice_is_one_value/1]).
-export([cookies_sent_apart_are_one_value/1]).
-export([a_body_is_read/1]).
-export([a_body_over_the_limit_is_too_large/1]).
-export([a_body_that_stops_is_a_timeout/1]).
-export([a_malformed_body_is_invalid/1]).
-export([trailers_over_a_limit_are_too_large/1]).
-export([a_file_says_how_long_it_is/1]).
-export([tls_is_on_with_certificates/1]).
-export([a_scheme_that_contradicts_the_certificates_is_refused/1]).
-export([the_port_may_be_a_listener_option/1]).

all() ->
    [
        a_field_sent_twice_is_one_value,
        cookies_sent_apart_are_one_value,
        a_body_is_read,
        a_body_over_the_limit_is_too_large,
        a_body_that_stops_is_a_timeout,
        a_malformed_body_is_invalid,
        trailers_over_a_limit_are_too_large,
        a_file_says_how_long_it_is,
        tls_is_on_with_certificates,
        a_scheme_that_contradicts_the_certificates_is_refused,
        the_port_may_be_a_listener_option
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([arizona, ssl]),
    Port = pick_port(),
    %% The controller reads the body itself, so it is the one to hear what is wrong.
    {ok, _} = arizona_roadrunner_server:start(?MODULE, #{
        transport_opts => [{port, Port}],
        proto_opts => #{
            body_buffering => manual, max_content_length => 1000, request_timeout => 1000
        },
        routes => routes()
    }),
    [{port, Port} | Config].

end_per_suite(Config) when is_list(Config) ->
    ok = arizona_roadrunner_server:stop(?MODULE),
    ok = application:stop(arizona).

routes() ->
    [
        {get, ~"/list", arizona_roadrunner_request_controller, #{state => {header, ~"x-list"}}},
        {get, ~"/cookie", arizona_roadrunner_request_controller, #{state => {header, ~"cookie"}}},
        {get, ~"/file", arizona_roadrunner_request_controller, #{state => {file, 200, [], 1, 20}}},
        {get, ~"/file/wrong", arizona_roadrunner_request_controller, #{
            state => {file, 200, [{~"content-length", ~"10"}], 1, 20}
        }},
        {get, ~"/file/empty", arizona_roadrunner_request_controller, #{
            state => {file, 200, [], 0, 0}
        }},
        {get, ~"/file/none", arizona_roadrunner_request_controller, #{
            state => {file, 204, [], 1, 20}
        }},
        {post, ~"/body", arizona_roadrunner_request_controller, #{state => body}}
    ].

%% ===========================================================================
%% Headers
%% ===========================================================================

a_field_sent_twice_is_one_value(Config) ->
    ?assertEqual(~"a, b, c", get(Config, ~"/list", ~"x-list: a\r\nX-List: b, c\r\n")).

%% A comma would be part of a cookie's value.
cookies_sent_apart_are_one_value(Config) ->
    ?assertEqual(~"a=1; b=2", get(Config, ~"/cookie", ~"cookie: a=1\r\ncookie: b=2\r\n")).

%% ===========================================================================
%% Bodies
%% ===========================================================================

a_body_is_read(Config) ->
    ?assertEqual(~"hello", post(Config, ~"content-length: 5\r\n\r\nhello")),
    ?assertEqual(~"hello", post(Config, chunked(~"2\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n"))).

a_body_over_the_limit_is_too_large(Config) ->
    ?assertEqual(~"error: too_large", post(Config, ~"content-length: 1001\r\n\r\n")).

a_body_that_stops_is_a_timeout(Config) ->
    ?assertEqual(~"error: timeout", post(Config, ~"content-length: 5\r\n\r\nhe")).

a_malformed_body_is_invalid(Config) ->
    ?assertEqual(~"error: invalid", post(Config, chunked(~"no size\r\n"))).

trailers_over_a_limit_are_too_large(Config) ->
    Many = binary:copy(~"x: y\r\n", 1000),
    Long = [~"x: ", binary:copy(~"y", 100000), ~"\r\n"],
    [
        ?assertEqual(
            ~"error: trailers_too_large", post(Config, chunked([~"0\r\n", Trailers, ~"\r\n"]))
        )
     || Trailers <- [Many, Long]
    ].

chunked(Chunks) -> [~"transfer-encoding: chunked\r\n\r\n", Chunks].

%% ===========================================================================
%% Files
%% ===========================================================================

%% Else a client that keeps the connection waits for more. The next answer on it shows
%% that the first one ended. A wrong length of the controller's is not sent.
a_file_says_how_long_it_is(Config) ->
    {ok, <<_, File:20/binary, _/binary>>} = file:read_file(
        code:which(arizona_roadrunner_request_controller)
    ),
    [
        begin
            Two = [
                [~"GET ", Path, ~" HTTP/1.1\r\nhost: localhost\r\n\r\n"],
                request(~"GET", ~"/list", ~"x-list: next\r\n\r\n")
            ],
            [Head, Rest] = binary:split(answer(Config, Two), ~"\r\n\r\n"),
            ?assertEqual(
                Lines, [L || L = <<"content-length", _/binary>> <- lines(Head)], Path
            ),
            <<Body:(byte_size(Body))/binary, Next/binary>> = Rest,
            ?assertEqual(~"next", body(Next))
        end
     || {Path, Lines, Body} <- [
            {~"/file", [~"content-length: 20"], File},
            {~"/file/wrong", [~"content-length: 20"], File},
            {~"/file/empty", [~"content-length: 0"], ~""},
            {~"/file/none", [], ~""}
        ]
    ].

lines(Head) -> binary:split(Head, ~"\r\n", [global]).

%% ===========================================================================
%% TLS and the port
%% ===========================================================================

%% `tls` alone is enough, and it may be among Roadrunner's own options.
tls_is_on_with_certificates(Config) when is_list(Config) ->
    #{server_config := Tls} = certificates(),
    [
        with_listener(Opts, fun(Port) ->
            {ok, Sock} = ssl:connect("localhost", Port, [
                binary, {active, false}, {verify, verify_none}
            ]),
            ok = ssl:send(Sock, request(~"GET", ~"/list", ~"x-list: over TLS\r\n\r\n")),
            ?assertEqual(~"over TLS", body(read(ssl, Sock, [])))
        end)
     || Opts <- [
            #{tls => Tls},
            #{scheme => https, tls => Tls},
            #{scheme => https, proto_opts => #{tls => Tls}}
        ]
    ].

%% Rather than served in the clear, or not at all.
a_scheme_that_contradicts_the_certificates_is_refused(Config) when is_list(Config) ->
    #{server_config := Tls} = certificates(),
    None = fun(_Port) -> ok end,
    ?assertError(https_requires_tls, with_listener(#{scheme => https}, None)),
    ?assertError(tls_with_http_scheme, with_listener(#{scheme => http, tls => Tls}, None)),
    ?assertEqual({error, not_found}, arizona_roadrunner_server:stop(request_other)).

the_port_may_be_a_listener_option(Config) when is_list(Config) ->
    Port = pick_port(),
    {ok, _} = arizona_roadrunner_server:start(request_other, #{
        proto_opts => #{port => Port}, routes => routes()
    }),
    try
        ?assertEqual(~"a", get([{port, Port}], ~"/list", ~"x-list: a\r\n"))
    after
        ok = arizona_roadrunner_server:stop(request_other)
    end.

%% ===========================================================================
%% Helpers
%% ===========================================================================

%% `Fun` with the port of a listener of its own.
with_listener(Opts, Fun) ->
    Port = pick_port(),
    {ok, _} = arizona_roadrunner_server:start(request_other, Opts#{
        transport_opts => [{port, Port}], routes => routes()
    }),
    try
        Fun(Port)
    after
        ok = arizona_roadrunner_server:stop(request_other)
    end.

certificates() ->
    Cert = [{key, {rsa, 2048, 65537}}, {digest, sha256}],
    public_key:pkix_test_data(#{
        server_chain => #{root => Cert, intermediates => [], peer => Cert},
        client_chain => #{root => Cert, intermediates => [], peer => Cert}
    }).

pick_port() ->
    {ok, Listen} = gen_tcp:listen(0, [{reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    ok = gen_tcp:close(Listen),
    Port.

get(Config, Path, Fields) -> send(Config, request(~"GET", Path, [Fields, ~"\r\n"])).

%% The fields, the empty line after them and the body.
post(Config, Rest) -> send(Config, request(~"POST", ~"/body", Rest)).

request(Method, Path, Rest) ->
    [Method, ~" ", Path, ~" HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n", Rest].

%% The body of the answer to one request on a connection of its own.
send(Config, Request) -> body(answer(Config, Request)).

answer(Config, Request) ->
    {ok, Sock} = gen_tcp:connect("localhost", proplists:get_value(port, Config), [
        binary, {active, false}
    ]),
    ok = gen_tcp:send(Sock, Request),
    read(gen_tcp, Sock, []).

%% Until the server closes.
read(Transport, Sock, Acc) ->
    case Transport:recv(Sock, 0, 5000) of
        {ok, Data} -> read(Transport, Sock, [Acc | Data]);
        {error, _Closed} -> iolist_to_binary(Acc)
    end.

body(<<"HTTP/1.1 200", _/binary>> = Answer) ->
    [_Head, Body] = binary:split(Answer, ~"\r\n\r\n"),
    Body.
