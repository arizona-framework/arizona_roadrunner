-module(arizona_roadrunner_request_controller).
-moduledoc """
**TEST FIXTURE.** Answers with what the request holds: the value of the header
that its route's state names, or how reading the body went. Or with a part of this
module's own file.
""".

-export([handle/2]).

-spec handle(Req, Ctx) -> {Reply, Req} when
    Req :: arizona_req:request(),
    Ctx :: arizona_controller:context(),
    Reply :: arizona_controller:reply().
handle(Req, #{state := {header, Name}}) ->
    {#{Name := Value}, Req1} = arizona_req:headers(Req),
    {{200, [], Value}, Req1};
handle(Req, #{state := {file, Status, Headers, Offset, Length}}) ->
    {{sendfile, Status, Headers, {code:which(?MODULE), Offset, Length}}, Req};
handle(Req, #{state := body}) ->
    case arizona_req:body(Req) of
        {ok, Body, Req1} -> {{200, [], Body}, Req1};
        {error, Reason} -> {{200, [], [~"error: ", atom_to_binary(Reason)]}, Req}
    end.
