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
  """
end
