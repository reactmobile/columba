# Columba

Push notification delivery to APNs and FCM over HTTP/2, built on Mint.

Columba keeps a pool of HTTP/2 connections for each push credential, routes
every notification to the healthiest connection, and returns the service's
verdict under a deadline the caller sets.

## Installation

Columba lives in the private GitHub repository `reactmobile/columba`. Add it
to `mix.exs` as a git dependency:

```elixir
def deps do
  [
    {:columba, git: "git@github.com:reactmobile/columba.git", branch: "mvp/apns-fcm"}
  ]
end
```

`mix deps.get` clones over SSH, so the machine running it needs an SSH key
with read access to the repository. `mix.lock` pins the commit.
`mix deps.update columba` moves it to the branch tip. A read-only deploy key on
the repository gives CI that access.

Columba needs Elixir 1.20 or later on OTP 27 or later. It depends on `mint`, `hpax`,
`telemetry` and `nimble_options`. JSON, JWT signing and TLS come from Elixir
and OTP.

## Starting a pool

A pool is a supervisor. Add one to the application's supervision tree for
each APNs key or certificate and for each Firebase project.

```elixir
children = [
  {Columba.APNS,
   name: MyApp.APNS,
   environment: :production,
   authentication:
     {:token,
      key: File.read!("/run/secrets/AuthKey_ABC123DEFG.p8"),
      key_id: "ABC123DEFG",
      team_id: "DEF123GHIJ"}},
  {Columba.FCM,
   name: MyApp.FCM,
   authentication: {:service_account, File.read!("/run/secrets/service-account.json")}}
]

Supervisor.start_link(children, strategy: :one_for_one)
```

### APNs authentication

| Value | Effect |
|---|---|
| `{:token, key: pem, key_id: id, team_id: id}` | Signs an ES256 provider token from the `.p8` key and sends it as `authorization: bearer …`. The pool replaces the token every 41 minutes 40 seconds. |
| `{:certificate, ssl_options}` | Presents a TLS client certificate. `ssl_options` contains `:certfile` and `:keyfile`, `:cert` and `:key`, or `:certs_keys`, as `:ssl` takes them. PEM files go under `:certfile` and `:keyfile`. `:cert` takes one DER certificate or a list of them, and `:key` takes `{type, der}`. A `{type, der}` key whose DER fails to decode as `type` raises `ArgumentError` at start. |

`environment: :development` dials `api.sandbox.push.apple.com`. `:endpoint`
takes `{:https, host, port}` and replaces the host, for example
`{:https, "api.push.apple.com", 2197}`.

### FCM authentication

| Value | Effect |
|---|---|
| `{:service_account, account}` | `account` is the service account key file, as JSON text or as a decoded map. The pool signs an RS256 assertion, exchanges it at the account's `token_uri` and replaces the access token at five sixths of its lifetime. |
| `{:source, fun}` | `fun` is a zero-arity function that returns `{:ok, "Bearer " <> token, lifetime_ms}` or `{:error, reason}`. The pool calls it for each token. A header with a line break or a NUL in it, or with a space or tab at either end, counts as a failed run. |

`:project` names the Firebase project. With a service account it defaults to
the account's `project_id`.

### Pool options

Both services take these.

| Option | Default | Meaning |
|---|---|---|
| `:name` | required | The atom `Columba.push/3` reaches the pool by. |
| `:pool_size` | `2` | Connections kept open. |
| `:connect_timeout` | `10_000` | Milliseconds a dial has for the TCP and TLS handshakes. |
| `:send_timeout` | `5_000` | Milliseconds a write may wait for the socket to take it. At the limit the connection closes and dials again. |
| `:validate_after` | `10_000` | Milliseconds of silence after which a connection counts as idle. An idle connection keeps its next request queued until a PING is answered. |
| `:ping_interval` | `60_000` | Milliseconds of silence after which a connection sends a PING unprompted. |
| `:ping_timeout` | `5_000` | Milliseconds a PING may stay unanswered. At the limit the connection closes and dials again. |
| `:max_consecutive_timeouts` | `3` | Requests in a row that may pass their deadline unanswered before the connection is replaced. |
| `:drain_timeout` | `30_000` | Milliseconds a connection waits for its open requests after GOAWAY. |
| `:backoff_min` | `500` | Ceiling of the wait before the second dial in a row, in milliseconds. It doubles with each further failure. |
| `:backoff_max` | `30_000` | Largest ceiling of that wait. |
| `:source_timeout` | `10_000` | Milliseconds one run of the credential source may take. |
| `:transport_opts` | `[]` | Socket options, passed to Mint. `nodelay: true` is set unless given. A `{type, der}` key whose DER fails to decode as `type` raises `ArgumentError` at start. |

`:ping_interval` and `:validate_after` take `:infinity`. With
`validate_after: 0` every request waits for a PING answer. Every duration is
`4_294_967_295` milliseconds at most, the longest wait `receive` takes.

Connections verify the server's certificate against the operating system's
trust store, read with `:public_key.cacerts_get/0`. `cacertfile:` or
`cacerts:` under `:transport_opts` names another. The FCM token exchange
dials with the same `:transport_opts`.

## Sending

```elixir
notification =
  device_token
  |> Columba.APNS.Notification.new("com.example.MyApp")
  |> Columba.APNS.Notification.put_aps("alert", %{"title" => "Door", "body" => "Front door opened"})
  |> Columba.APNS.Notification.put_aps("sound", "default")
  |> Columba.APNS.Notification.put_custom("door_id", 17)

case Columba.push(MyApp.APNS, notification, timeout: 5_000) do
  {:ok, %Columba.Receipt{id: apns_id}} ->
    {:sent, apns_id}

  {:error, %Columba.Error{class: :invalid_token}} ->
    forget(device_token)

  {:error, %Columba.Error{class: :unavailable, retry_after_ms: wait}} ->
    {:retry, wait}

  {:error, %Columba.Error{class: :unconfirmed}} ->
    :possibly_delivered

  {:error, %Columba.Error{class: :rejected} = error} ->
    {:rejected, error.reason}
end
```

The other fields of `%Columba.APNS.Notification{}` set the request headers:
`push_type`, `id`, `expiration`, `priority` and `collapse_id`. A `nil` field
leaves its header out. The device token is percent-encoded into the request
path.

An FCM message names its target and carries the remaining `Message` fields
under their JSON names:

```elixir
message =
  Columba.FCM.Notification.new({:token, registration_token}, %{
    "notification" => %{"title" => "Door", "body" => "Front door opened"},
    "data" => %{"door_id" => "17"},
    "android" => %{"priority" => "HIGH"}
  })

Columba.push(MyApp.FCM, message)
```

Targets are `{:token, token}`, `{:fid, id}`, `{:topic, name}` and
`{:condition, expression}`.

A notification the pool's service has no request for returns
`{:error, %Columba.Error{class: :rejected, reason: :invalid_notification}}`
from `push/3` and `push_many/3`, and nothing is sent. The
`:invalid_notification` row under Results lists the cases. A field of the
right type goes to the service as given, and the service answers for it.

`Columba.push_many/3` sends a list side by side and returns one result for
each notification, in their order:

```elixir
results = Columba.push_many(MyApp.APNS, notifications, timeout: 10_000, max_concurrency: 500)
```

### Push options

| Option | Default | Meaning |
|---|---|---|
| `:timeout` | `10_000` | The whole budget in milliseconds, `4_294_962_295` at most. `push_many/3` runs every notification under one budget counted from the call. |
| `:attempt_timeout` | a third of `:timeout` | Milliseconds one connection has to send the request. |
| `:delivery` | `:at_most_once` | `:at_most_once` or `:at_least_once`. |
| `:max_concurrency` | `1_000` | `push_many/3` only. Notifications under way at once. |

An option outside this table, or a value outside its type, raises
`NimbleOptions.ValidationError`.

## Results

`{:ok, %Columba.Receipt{id: id}}` means the service accepted the
notification. `id` is the `apns-id` header for APNs and the message `name`
for FCM.

`{:error, %Columba.Error{}}` carries a `class` that names what the sender
does next:

| Class | Meaning | Sender |
|---|---|---|
| `:invalid_token` | The service reports the device token as invalid or unregistered. | Drops the token. |
| `:rejected` | The service refused the notification or the credentials, or the pool's service has no request for the notification. | Fixes the input. The same input fails the same way. |
| `:unavailable` | The service did not process the notification. | Sends again later. `retry_after_ms` is the wait from an FCM response's `retry-after` header, in seconds or as an HTTP-date, or from the service's documentation. |
| `:unconfirmed` | The request went out and no verdict came back. | Decides whether a duplicate is acceptable. The device may still receive it. |

`reason` is the service's error in snake case (`:bad_device_token`,
`:unregistered`, `:quota_exceeded`, …) or a local cause:

| Reason | Class | Cause |
|---|---|---|
| `:deadline` | `:unavailable` | No connection sent the request within the budget. `detail` is `{:deadline, failure}` when the connection it waited on had no socket: `failure` is the error of its last dial, or the loss it was dialing after. |
| `:deadline` | `:unconfirmed` | The request was sent and no reply arrived by its deadline. |
| `:connection_lost` | `:unavailable` | The connection closed with the request queued. `detail` is `{:connection_lost, cause}`. |
| `:connection_lost` | `:unconfirmed` | The connection closed with the request in flight. |
| `:no_connection` | `:unavailable` | The pool has no connection registered. |
| `:no_authorization` | `:unavailable` | The credential source produced no authorization within the budget. `detail` is its last failure. A source that crashed is `{:exit, names}`, with the values of what it crashed with left out. |
| `:goaway` | `:unavailable` | The server's GOAWAY left the request unprocessed. |
| `:draining`, `:recycling` | `:unavailable` | The connection was closing and handed the request back unsent. |
| `:refused_stream` | `:unavailable` | The server refused the stream before processing it. |
| `:send_failed` | `:unavailable` | The socket failed while the request was written. |
| `:stream_error` | `:unconfirmed` | The server reset the stream after the request went out. |
| `:drain_timeout` | `:unconfirmed` | The request was in flight when a draining connection closed at `:drain_timeout`. |
| `:connection_down`, `:unresponsive` | `:unconfirmed` | The connection process exited, or gave no answer by the deadline. After an exit, `detail` is `{:connection_down, names}`: the tags and the first stack frame of the exit reason. |
| `:connection_down` | `:unavailable` | The connection process had exited before the request reached it. |
| `:max_header_list_size_exceeded`, `:exceeds_window_size` | `:rejected` | The request is larger than the server's HTTP/2 settings admit. |
| `:invalid_notification` | `:rejected` | The pool's service has no request for the notification, and nothing is sent. `detail` is `{:invalid_notification, field}`. `field` names a field the struct lacks, a field whose value has another type than the request takes, an APNs header field with a NUL, LF or CR in it or with a space or tab at either end, or the payload or message without a JSON encoding. It is `nil` for a notification of another service. `Columba.APNS.request/2` and `Columba.FCM.request/2` list the types. |
| `:exit` | `:unconfirmed` | A `push_many/3` task exited. `detail` is what it exited with. |
| `:unrecognized` | by HTTP status | The service answered with an error outside its documented table. |

`invalidated_at` is the time APNs confirmed a token invalid, from the
`timestamp` of a 410 response. `id` is the `apns-id` header of an APNs error
response.

## Delivery

Within the budget, `push/3` repeats what is safe to repeat:

- A request that no connection sent goes to another connection.
- An `:unavailable` verdict with `retry_after_ms` is waited out and the
  request posted again, when the wait fits the remaining budget. Each further
  wait is at least twice the one before it, lengthened by up to a quarter at
  random.
- With `delivery: :at_most_once`, a request that was sent is never sent
  again. A missing reply returns `:unconfirmed` at `:timeout`.
- With `delivery: :at_least_once`, a sent request with no reply at
  `:attempt_timeout` is cancelled and sent on another connection. The device
  may receive the notification more than once. An `apns-collapse-id` or an
  FCM `collapse_key` lets the device merge duplicates. Once one of its
  requests was sent, the push returns that request's `:unconfirmed` error in
  place of a later `:unavailable` one.

## Connections

Each connection is a state machine over one Mint HTTP/2 socket.

- **Dial.** The TCP and TLS handshakes run in a task. The connection keeps
  answering deadlines while it dials. Its SETTINGS turn server push off.
- **Validate.** A new socket serves requests once the server acknowledges a
  PING. A connection silent for `:validate_after` pings again before its next
  request.
- **Route.** Every connection publishes its state, its queued plus in-flight
  requests and the server's stream limit to the pool's `Registry`. A push
  takes a ready connection with spare stream capacity first, then an idle
  or validating one, then a saturated one, then one that is dialing, backing
  off or draining. Within a state the least loaded wins. Connections the push
  already tried are passed over while another is registered.
- **Deadlines.** `send_by` bounds the time a request waits to be written.
  `reply_by` bounds the wait for its response. A request past `reply_by` is
  cancelled with RST_STREAM.
- **GOAWAY.** The connection hands queued requests back unsent, lets the
  streams the server accepted finish and dials again.
- **Recycle.** `:max_consecutive_timeouts` unanswered requests in a row
  replace the connection.
- **Writes.** A write the socket leaves blocked for `:send_timeout` closes
  the connection. The request being written returns `:send_failed`.
- **Loss.** A lost connection answers its requests and dials again at once.
  Its socket is closed from a task, which waits for the peer's TLS close
  alert in the connection's place.
- **Backoff.** The first dial after a loss follows at once. Each later dial
  waits a random time in the upper half of a ceiling that doubles from
  `:backoff_min` to `:backoff_max`. A completed response resets the count,
  and so does a connection that stayed up for `:backoff_max`.

```
Columba.APNS / Columba.FCM (Supervisor, rest_for_one)
├── Registry                     names, connection states, authorization header
├── Task.Supervisor              dials, socket closes, credential source runs, push_many tasks
└── Supervisor (one_for_one)
    ├── Columba.Authorization
    └── Supervisor (one_for_one)
        ├── Columba.Connection   slot 1
        └── Columba.Connection   slot 2 … pool_size
```

A pool with certificate authentication has no credential source. Its
connections supervisor runs directly under the pool.

The registry keeps the authorization header with its refresh and expiry
times. A restarted authorization process resumes them, and the connections
keep sending the same header.

A push reads the authorization header and the connection table from ETS and
talks to one connection process.

## Reports

Supervisor and crash reports print child specs, process state and queued
messages. The socket options, each request and the authorization header
cross between a pool's processes as functions, which print without their
contents. A pool's child spec, the state of its processes and their message
queues show no private key, authorization header, device token or
notification body.

A connection's state includes Mint's header compression tables. They keep
the first value the connection sent under each of `apns-id`,
`apns-push-type`, `apns-expiration`, `apns-priority`, `apns-topic` and
`apns-collapse-id`, and the response header values the server marked for
indexing.

A dial that crashes is reported as `{kind, names}`: the tags, the exception
module, the first stack frame and the call in what it crashed with. The
dial of a service account's token exchange is reported the same way. A
credential source that crashes is reported as `{:exit, names}`, and its
task logs a crash report with the terms the source crashed on. A
connection process that exits is reported to the pushes waiting on it as
`{:connection_down, names}`, and logs its own crash report.

A push that crashes is reported with the terms it crashed on. `push/3`
raises in its caller. A `push_many/3` task logs a crash report and returns
an `:exit` error with the exit reason in `detail`. The
`[:columba, :push, :exception]` event carries the reason and the stack
trace.

`:ssl` receives `:transport_opts` and the options of
`{:certificate, ssl_options}` as given, and logs the crash reports of its
own processes.

Options that are no keyword list, and an `:authentication` or
`:transport_opts` value refused at start, raise `ArgumentError` with a
message that leaves the value out. An FCM pool without a project raises
`ArgumentError` too. A value NimbleOptions refuses raises
`NimbleOptions.ValidationError`, which keeps that value in its `:value`
field.

## Telemetry

`Columba.Telemetry` documents every event:

| Event | When |
|---|---|
| `[:columba, :push, :start \| :stop \| :exception]` | Around every notification. The stop event carries `:outcome`, `:error` and `:attempts`. |
| `[:columba, :connection, :up]` | A new socket's first PING was acknowledged. |
| `[:columba, :connection, :dial_error]` | A dial failed, or its first PING went unanswered. |
| `[:columba, :connection, :ping]` | A PING was acknowledged. `:duration` is the round trip. |
| `[:columba, :connection, :drain]` | A connection stopped taking requests after GOAWAY or for recycling. `:detail` carries the error code and debug data of a GOAWAY that has an error code. |
| `[:columba, :connection, :down]` | A socket that was up closed. |
| `[:columba, :authorization, :refresh]` | The credential source returned an authorization. |
| `[:columba, :authorization, :error]` | A run of the credential source failed. |
| `[:columba, :authorization, :expired]` | An authorization reached the end of its lifetime with no successor. |

`Columba.Telemetry.attach_default_logger/0` logs the connection and
authorization events. Each line is a fixed message such as
`[Columba] connection down`, and its values (`pool`, `slot`, `host`, `port`,
`reason`, `duration_ms`, …) are Logger metadata.

## Development

```sh
mix verify
```

`mix verify` runs the formatter check, the compiler with warnings as errors,
`mix comments`, `mix credo --strict`, Dialyzer and the tests.

The tests exchange real HTTP/2 frames with `Columba.ScriptedServer`
(`test/support`), a server whose every frame the test scripts, over
cleartext and over TLS. `Columba.TokenEndpoint` serves the OAuth exchange and
`Columba.TestPKI` generates certificates.
