-module(arizona_roadrunner_smoke_controller).
-moduledoc "**TEST FIXTURE.** A controller answering with its route's `body`, or the request's ID.".

-export([handle/2]).

-spec handle(Req, Ctx) -> {Reply, Req} when
    Req :: arizona_req:request(),
    Ctx :: arizona_controller:context(),
    Reply :: arizona_controller:reply().
handle(Req, #{state := #{body := Body}}) ->
    {{200, [{~"content-type", ~"text/plain"}], Body}, Req};
handle(Req, #{state := request_id}) ->
    {{200, [{~"content-type", ~"text/plain"}], arizona_req:request_id(Req)}, Req}.
