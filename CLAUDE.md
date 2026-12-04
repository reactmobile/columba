# CLAUDE.md — Columba

Push notification delivery to APNs and FCM over HTTP/2, built on Mint, written
to replace Pigeon and Kadabra in `reactmobile-alert-api`. `README.md` is the
user-facing description: options, results, delivery, connections, telemetry.
The rules in `/home/tory/work/CLAUDE.md` and
`/home/tory/work/reactmobile/CLAUDE.md` apply in full.

- **State:** no notification has been delivered through live APNs or FCM.
  `mix test --only live` reaches the APNs sandbox and FCM with throwaway
  credentials and reads their refusals. Fixtures are transcribed from vendor
  documentation, except those refusals. reactmobile-alert-api-elixir PR #713
  moves alert-api's pushes onto v0.1.0.
- **Toolchain:** `mix.exs` requires Elixir `~> 1.20`. alert-api's develop
  branch runs Elixir 1.20.5 on OTP 29.
- **Branch:** remote `reactmobile/columba` (private). `mvp/apns-fcm` holds
  the MVP and is the default branch. Topic branches open PRs against it.
- **Releases:** annotated tags `vX.Y.Z` on `mvp/apns-fcm`, each with a GitHub
  release. The tag matches `version` in `mix.exs`.
- **Gate:** `mix verify` (test env), then `mix docs` (dev env) with zero
  warnings. A public `@spec` names public types only, and docs link only
  modules that have a `@moduledoc`.

## Modules

Internal modules are `@moduledoc false`. Their roles:

| Module | Role |
|---|---|
| `Columba` | `push/3`, `push_many/3`: the delivery loop, run in the caller's process |
| `Columba.Pool` | supervision tree and the registry reads (`config/1`, `connections/1`, `tasks/1`) |
| `Columba.Connection` | `:gen_statem` over one Mint HTTP/2 socket |
| `Columba.Router` | picks a connection from the registry entries |
| `Columba.Authorization` | `:gen_statem` that runs the credential source and publishes the header |
| `Columba.Service` | behaviour (`request/2`, `response/3`) that `Columba.APNS` and `Columba.FCM` implement, and `encode/1` for their JSON bodies |
| `Columba.Options` | tuning schema shared by both services, `validate!/2` for a service's options, and the pool config they build |
| `Columba.Backoff`, `Columba.RetryAfter`, `Columba.JWS`, `Columba.Dial`, `Columba.Crash`, `Columba.FieldValue` | pure functions |

## Invariants

- **Reply contract.** `Connection.request/4` answers `{:ok, status, headers,
  body}` or `{:error, :not_sent | :unconfirmed | :rejected, cause}`.
  `:not_sent` means the server did not process the request, so `push/3` posts
  it again under either delivery mode. `:unconfirmed` means it may have.
  Classify every new failure path by whether the server may have processed the
  request.
- **The connection process stays responsive.** Dials, socket closes and
  credential sources run in tasks under the pool's `Task.Supervisor`, socket
  writes end at `send_timeout`, and deadlines are absolute generic timeouts.
  `:ssl.close/1` waits up to five seconds for the peer's close alert.
- **Every Mint call that writes can fail.** Route `{:error, mint, reason}` to
  `lose/3`. Mint marks its conn closed only for a `:closed` transport error.
- **Callers bound their own waits.** `Connection.request/4` and
  `Authorization.fetch/2` monitor through an alias and stop waiting one second
  after the deadline.
- **Reads go to ETS.** A push reads the authorization header from registry
  meta and the connection table from registry entries. The meta is `{header,
  refresh_at, expire_at}`, which a restarted `Authorization` resumes: APNs
  reports an error for a second provider token on one connection within 20
  minutes.
- **Secrets stay out of inspected terms.** Columba writes no key,
  authorization header, device token or notification body into an error
  message, a telemetry event or a log line. Supervisor and crash reports
  print child specs, process state, event queues and the arguments a task
  started with, and a function prints without what it closes over. Five
  values cross as zero-arity functions:
  - each notification handed to a `push_many/3` task;
  - the socket options in the pool config, called by the dial task;
  - the request in the cast of `Connection.request/4`, called when the
    connection posts it;
  - the authorization in the answer of the source task, which also reduces
    any other answer to `{:error, reason}` or `:bad_return`;
  - the authorization in the reply to a caller waiting in
    `Authorization.fetch/2`.

  A push that crashes carries the terms it crashed on into its task's crash
  report, the `[:columba, :push, :exception]` event and the `detail` of the
  `:exit` error `push_many/3` returns. A `function_clause` error carries
  its arguments. `Service.request/2` takes no authorization, and
  `Columba.post/3` adds the header to the built request.

  The crash of a dial, a credential source or a connection reaches state,
  events and errors through `Columba.Crash.names/3`.
  The dial task and the token exchange catch a crash of `connect`,
  `Columba.Authorization` reduces the exit of a source task, and
  `Connection.request/4` the exit of a connection process. The source
  task's own crash report prints what the source crashed with. A source's
  `{:error, reason}` passes through as the source wrote it.

  Mint's header compression tables are part of a connection's state. They
  keep the first value the connection sent under each `apns-*` header
  name and the response header values the server marked for indexing.
  The names of `authorization`, `:path` and `content-type` are in HPACK's
  static table, and Mint stores a value only under a name the table lacks.
- **A notification makes a request or a `:rejected` result.**
  `Service.request/2` is total: it answers `{:error, field}` for a field the
  struct lacks, for a value of the wrong type, for a body `Service.encode/1`
  has no JSON for, and for any other term. A value of the right type goes to
  the service as given. `Columba.deliver/2` builds the request once, before
  the first round, and returns `:invalid_notification` with zero attempts.
- **Field values follow RFC 9113 section 8.2.1.** Mint sends a request's
  field values unchecked. Text from a caller or a credential source passes
  `Columba.FieldValue.valid?/1` before it becomes a header value, and the
  path segments are percent-encoded. A service account's `token_uri`
  passes `URI.new/1` at pool start.
- **Vendor texts are the source of the tables.** `Columba.APNS.response/3` and
  `Columba.FCM.response/3` name the pages their reasons and waits come from.
  Read the page before changing a row.
- **Log lines** are `Logger.<level>("[Columba] fixed message", key: value)`
  with every value in metadata.

## Tests

- `Columba.ScriptedServer` (`test/support`) exchanges real HTTP/2 frames. The
  test scripts every server frame and reads the client's with `request/2` and
  `next/3`. `pause/1` makes it a peer that stopped reading. `Columba.TestPKI`
  generates certificates and `Columba.TokenEndpoint` serves the OAuth exchange.
- `Columba.Relay` sits between a connection and the scripted server.
  `freeze/1` makes the link pass nothing and stay open: a peer silent at the
  TCP level. A paused TLS peer still answers a close alert.
- Order events with `:sys.suspend/1` or `wait_until/1` on observed state
  (`state/1`, `data/1`, `entry/2` in `connection_test.exs`).
- A connection option lives in six places: the schema and `@connection_keys`
  in `Columba.Options`, `Connection.config()`, the hand-built configs in
  `connection_test.exs`, `pool_test.exs` and `columba_test.exs`, the defaults
  assertion in `apns/pool_test.exs`, and the README table. A duration option
  takes the `duration`, `interval` or `silence` validator of
  `Columba.Options`.
- `transport_opts` in a hand-built config is a zero-arity function. The
  `config/2` helper of `connection_test.exs` wraps the keyword list it is given.
- `Columba.RaisingService` (`test/support`) raises for a notification whose
  topic is `"raise"` and is `Columba.APNS` otherwise. A pool configured
  with it crashes a push task on demand.
- A crash report test corrupts the state with `:sys.replace_state/2`, sends
  the event that crashes and reads the report with `capture_log/1`. A state
  test inspects `:sys.get_state/1` with `limit: :infinity`.
- Run a timing-sensitive test file ten times before committing it.
- `test/columba/live_test.exs` is tagged `:live` and excluded by default. It
  sends one request to `api.sandbox.push.apple.com` and one to
  `fcm.googleapis.com`, with a key generated in the test and a sample
  device token.

## Gotchas

- `mix comments` budgets 40 words per doc paragraph and flags words such as
  "never", "cannot", "rather than" and "the reason". A `#` comment directly
  above `@spec` is flagged: place it above the `defp` it explains.
- Duration attributes end in their unit (`_ms`, `_s`).
- Credo flags `list ++ [x]`.
- `format_status/1` changes the state, queue and reason of a `:gen_statem`
  terminate report. The stack trace prints as raised, and a `function_clause`
  frame carries its arguments. Functions keep a value out of all of them.
- `:erlang.start_timer/4` raises for an absolute time after
  `:erlang.system_info(:end_time)`. The raise happens outside the callbacks:
  the process exits with a SASL crash report and logs no terminate report.
- `receive` waits `0xFFFFFFFF` ms at most and raises `:timeout_value` past
  it. The `:timeout` of a push and the duration options stay under it.
- `NimbleOptions.ValidationError` keeps the refused value in its `:value`
  field, under `redact: true` as well. `:authentication` and
  `:transport_opts` are `type: :any`. The service module validates the
  first and `Columba.Options.validate!/2` the second, and both raise
  `ArgumentError` with a fixed message. `validate!/2` first refuses
  options other than a keyword list: `NimbleOptions` and `Keyword` raise
  for them with the options in the error.
- `:public_key.pem_decode/1` raises `function_clause` for PEM text cut off
  before its END line, with the text's base64 lines in the stack frame.
  `Columba.JWS.key/1` rescues every error of the decode and answers
  `:error`.
- A `%Notification{}` pattern matches a struct that lacks a key, and the
  type checker reads the pattern as a map with every key. `lacking/2` in
  `apns_test.exs` and `fcm_test.exs` deletes the key inside a function,
  where the checker infers a plain map.
- `:public_key.pkix_test_data/1` needs `digest: :sha256`.
- `:ssl` returns a refused option with its value (`{:options, {:key, pem}}`)
  and a key file with its decoded entries. `Columba.Dial.reason/1` reports
  the option's name alone. Pass every `connect` error through it, and
  every `connect` crash through `Columba.Crash.names/3`.
- `:ssl.connect/4` exits with the terms its process crashed on. For an
  inline key that fails to decode as its type, they include key bytes. The
  dial task catches every crash and answers `Columba.Crash.names/3`: the
  kind and the names in the reason. `Columba.Dial.keys_decode?/1` runs the
  same decode on the `{:certificate, …}` options and on `:transport_opts`
  at pool start. `:ssl` logs the crash report of its own process for a
  crash during the handshake, such as PEM text under a `:certs_keys` cert.
- `:ssl` reads the last of several `:key` entries.
  `Columba.Dial.keys_decode?/1` checks every entry, and a pool with one
  undecodable `:key` entry among them is refused at start.
- HPAX raises for a non-string header name or value inside the process that
  calls `Mint.HTTP2.request/5`. `Connection.request/4` checks both in the
  caller and answers `:rejected`.
- The driver queue absorbs the first write to a stalled socket. A blocked-write
  test posts a large request, then the one that blocks.
- Mint answers a GOAWAY with `NO_ERROR` as `{:ok, …}` and exposes no accessor
  for its debug data. Only a GOAWAY with an error code reaches the `:drain`
  event's `:detail`.
