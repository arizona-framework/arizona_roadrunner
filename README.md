# arizona_roadrunner

Roadrunner HTTP/WebSocket server adapter for the
[Arizona](https://github.com/arizona-framework/arizona) real-time web framework.

It implements Arizona's `arizona_server` and `arizona_req` behaviours on
[Roadrunner](https://github.com/arizona-framework/roadrunner). The contract it meets, and the conformance
suite that verifies it, are described in Arizona's
[adapter guide](https://github.com/arizona-framework/arizona/blob/main/docs/adapters.md).

## Requirements

- Erlang/OTP 28 or newer
- [Arizona](https://github.com/arizona-framework/arizona) 0.6 or newer

## Installation

Depend on both Arizona and the adapter: the adapter does not pull Arizona in
itself (Arizona's own test suites depend on it, and a dependency back would be
a cycle).

```erlang
{deps, [
    arizona,
    arizona_roadrunner
]}.
```

and list both in your application's `applications`, the adapter first:

```erlang
{applications, [kernel, stdlib, arizona_roadrunner, arizona]}.
```

The order matters in a release. Arizona starts its listener as it boots, which
starts Roadrunner when it is not running yet, but only as a `temporary`
application: should Roadrunner then fail for good, the node would stay up with
nothing serving instead of going down to be restarted. Listed first, the release
starts it `permanent`, as it does the rest.

## Configuration

Name the adapter in the `arizona` server env; Arizona has no default:

```erlang
[{arizona, [
    {server, #{
        adapter => arizona_roadrunner_server,
        transport_opts => [{port, 4040}],
        routes => [
            {live, ~"/", my_page, #{layouts => [{my_layout, render}]}},
            {ws, ~"/ws", #{}},
            {asset, ~"/assets", {priv_dir, my_app, "static/assets"}}
        ]
    }}
]}].
```

Roadrunner speaks HTTP/1.1, HTTP/2 and HTTP/3; set `scheme => https` with a
`tls` list for TLS. Roadrunner's own listener options go in `proto_opts`.

## Files kept in memory

An `asset` route with `cache_ttl_ms` keeps its small files in memory for that many milliseconds
(`infinity`: until the listener restarts), so that a request for one does not go to the disk:

```erlang
{asset, ~"/assets", {priv_dir, my_app, "static/assets"}, #{cache_ttl_ms => 60000}}
```

Use it for files that do not change while the node runs, not in development. Files over 64 KB, those
reached through a symlink, and more than 32 MB in all are read from the disk as before. See
"Files in memory" in
[`roadrunner_static`](https://hexdocs.pm/roadrunner/roadrunner_static.html).

## Guarding pages

Do not guard Arizona pages with a listener-wide roadrunner middleware (`proto_opts`) that checks
the request path. A WebSocket upgrade names its page in the query and a live navigate names it in
a frame, so the middleware never sees that page's path; and `//admin/` matches the route `/admin`.
Put the check in each route's `middlewares`, which run on the page request, the upgrade and
every navigate or patch. See
[Guarding a page](https://github.com/arizona-framework/arizona/blob/main/docs/architecture.md#guarding-a-page).

## gRPC

A `{grpc, Services, Opts}` route serves gRPC services on the same listener and
port as the Arizona routes. It is this adapter's own route: other adapters
refuse it.

```erlang
{server, #{
    adapter => arizona_roadrunner_server,
    proto_opts => #{protocols => [http1, http2]},
    routes => [
        {grpc, [chat_service], #{health => true, reflection => true}},
        {live, ~"/", my_page, #{}},
        {ws, ~"/ws", #{}}
    ]
}}
```

`Services` are `roadrunner_grpc_service` modules (see Roadrunner's
[gRPC guide](https://github.com/arizona-framework/roadrunner/blob/main/docs/grpc.md)),
and `Opts` takes the other `roadrunner_grpc:routes/1` options; its
`middlewares` are roadrunner middlewares run around each call, not Arizona
steps. The listener
needs `http2` (or `http3`) in `protocols`; `[http1, http2]` serves both on one
port, with or without TLS. `arizona_roadrunner_server`'s documentation covers
route order and `body_buffering`.

## Modules

| Module | Purpose |
| ------ | ------- |
| `arizona_roadrunner_server` | The `arizona_server` adapter: boots, drains and stops listeners |
| `arizona_roadrunner_router` | Compiles Arizona routes into roadrunner's route table |
| `arizona_roadrunner_http` | Renders a live page (server-side render) |
| `arizona_roadrunner_ws` | Bridges a WebSocket to `arizona_socket` |
| `arizona_roadrunner_controller` | Runs controller, MCP and dev reload routes |
| `arizona_roadrunner_req` | The `arizona_req` adapter |

## Development

```bash
make precommit         # fmt, compile, checks, tests
make test-conformance  # Arizona's conformance suite against this checkout
make ci                # everything CI runs
make publish           # publish to Hex, docs included (maintainers)
```

`make test-conformance` clones Arizona (`ARIZONA_REF`, default its `main`)
and runs its conformance suite with this checkout linked in through
`_checkouts`.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Apache-2.0. See [LICENSE.md](LICENSE.md).
