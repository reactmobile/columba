defmodule Columba.Telemetry do
  @moduledoc """
  The `:telemetry` events Columba emits.

  Durations and monotonic times are in native time units.

  ## Push

  `Columba.push/3` runs its notification inside a span.
  `Columba.push_many/3` runs one span for each notification.

    * `[:columba, :push, :start]` - measurements `:system_time` and
      `:monotonic_time`. Metadata `:pool` and `:service`.
    * `[:columba, :push, :stop]` - measurements `:duration` and
      `:monotonic_time`. Metadata `:pool`, `:service`, `:outcome`, `:error` and
      `:attempts`.
    * `[:columba, :push, :exception]` - measurements `:duration` and
      `:monotonic_time`. Metadata `:pool`, `:service`, `:kind`, `:reason` and
      `:stacktrace`.

  `:pool` is the pool's name and `:service` its service module, `Columba.APNS`
  or `Columba.FCM`.

  `:outcome` is `:ok` or the class of the push's `Columba.Error`. `:error`
  holds that error, and `nil` after a delivery.

  `:attempts` counts the rounds the push took, the first one included. A round
  ends with a verdict, with a request no connection sent, or with no
  connection or authorization to use.

  ## Connection

  Every event carries the metadata `:pool`, `:slot` and `:endpoint`: the
  pool's name, the connection's number within the pool and the
  `{scheme, host, port}` it dials.

    * `[:columba, :connection, :up]` - the server acknowledged the first PING
      of a new socket. Measurement `:duration`, counted from the start of the
      dial.
    * `[:columba, :connection, :dial_error]` - a dial failed, or its first PING
      went unanswered. Measurements `:duration` and `:failures`, the failed
      dials and lost connections in a row. Metadata `:reason`.
    * `[:columba, :connection, :ping]` - the server acknowledged a PING.
      Measurement `:duration`, the round trip.
    * `[:columba, :connection, :drain]` - the connection stopped taking
      requests. Measurements `:in_flight` and `:queued`, the requests left to
      finish and the requests handed back unsent. Metadata `:reason`.
    * `[:columba, :connection, :down]` - a socket that was up closed.
      Measurements `:in_flight` and `:queued`, the requests it failed.
      Metadata `:reason`.

  The `:reason` of a drain is `:goaway` after the server's GOAWAY and
  `:recycling` after `:max_consecutive_timeouts` unanswered requests.

  The `:reason` of a down event is the drain's reason once a drain finishes,
  `:ping_timeout`, `:drain_timeout`, `:closed`, or the transport's error.

  ## Authorization

  A pool with a credential source emits these, each with the pool's name
  under `:pool`.

    * `[:columba, :authorization, :refresh]` - the source returned an
      authorization. Measurement `:duration`, the source's run time. Metadata
      `:lifetime` in milliseconds.
    * `[:columba, :authorization, :error]` - a run of the source failed.
      Measurements `:duration` and `:failures`, the failed runs in a row.
      Metadata `:reason`.
    * `[:columba, :authorization, :expired]` - the authorization reached the
      end of its lifetime with no successor. Pushes wait for the next one.

  The `:reason` of an error is the failure `Columba.Error` reports in the
  `detail` of `:no_authorization`.
  """
end
