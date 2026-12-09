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
  is that error, and `nil` after a delivery.

  `:attempts` counts the rounds the push took, the first one included. A round
  ends with a verdict, with a request no connection sent, or with no
  connection or authorization to use.

  `:attempts` is `0` for a notification the service has no request for.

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
      finish and the requests handed back unsent. Metadata `:reason` and
      `:detail`.
    * `[:columba, :connection, :down]` - a socket that was up closed.
      Measurements `:in_flight` and `:queued`, the requests it failed.
      Metadata `:reason`.

  The `:reason` of a dial error is the transport's error. A socket option
  `:ssl` refuses is `{:options, name}`, with the option's value left out. A
  certificate or key file `:ssl` fails to read is `{:options, {name, path,
  {:error, posix}}}`.

  A dial that crashed is `{kind, names}`. `kind` is `:exit`, `:error` or
  `:throw`. `names` are the tags, the exception module, the first stack
  frame and the call its reason names, with every other value left out.

  The `:reason` of a drain is `:goaway` after the server's GOAWAY and
  `:recycling` after `:max_consecutive_timeouts` unanswered requests.

  The `:detail` of a drain is `{:server_closed_connection, error_code,
  debug_data}` after a GOAWAY with an error code, and `nil` after every
  other drain.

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

  ## Logging

  `attach_default_logger/0` logs the connection and authorization events,
  except the PINGs. Each line is a fixed message, and its values are Logger
  metadata:

    * `[Columba] connection up` - `pool`, `slot`, `host`, `port` and
      `duration_ms`
    * `[Columba] dial failed` - `pool`, `slot`, `host`, `port`, `duration_ms`,
      `failures` and `reason`
    * `[Columba] connection draining` - `pool`, `slot`, `host`, `port`,
      `reason`, `in_flight`, `queued` and the drain's `detail` when it has one
    * `[Columba] connection down` - `pool`, `slot`, `host`, `port`, `reason`,
      `in_flight` and `queued`
    * `[Columba] authorization refreshed` - `pool`, `duration_ms` and
      `lifetime_s`
    * `[Columba] authorization failed` - `pool`, `duration_ms`, `failures`
      and `reason`
    * `[Columba] authorization expired` - `pool`

  `pool`, `reason` and `detail` are inspected text. A formatter prints the
  keys its `:metadata` setting lists.
  """

  require Logger

  @logged [
    [:columba, :connection, :up],
    [:columba, :connection, :dial_error],
    [:columba, :connection, :drain],
    [:columba, :connection, :down],
    [:columba, :authorization, :refresh],
    [:columba, :authorization, :error],
    [:columba, :authorization, :expired]
  ]

  @reason_limit 500

  @doc """
  Attaches a handler that logs connection and authorization events.

  A connection coming up, a drain, an authorization refresh and a connection
  a GOAWAY closed with no failed requests are logged at `:info`.

  A failed dial, any other connection going down, a failed credential source
  and an expired authorization are logged at `:warning`.
  """
  @spec attach_default_logger() :: :ok | {:error, :already_exists}
  def attach_default_logger do
    :telemetry.attach_many(__MODULE__, @logged, &__MODULE__.log/4, nil)
  end

  @doc """
  Detaches the handler `attach_default_logger/0` attached.
  """
  @spec detach_default_logger() :: :ok | {:error, :not_found}
  def detach_default_logger, do: :telemetry.detach(__MODULE__)

  @doc false
  @spec log([atom()], map(), map(), term()) :: :ok
  def log([:columba, :connection, :up], %{duration: duration}, metadata, _config) do
    duration_ms = ms(duration)
    fields = connection(metadata, duration_ms: duration_ms)

    Logger.info("[Columba] connection up", fields)
  end

  def log([:columba, :connection, :dial_error], measurements, metadata, _config) do
    duration_ms = ms(measurements.duration)
    reason = reason(metadata)
    failed = [duration_ms: duration_ms, failures: measurements.failures, reason: reason]
    fields = connection(metadata, failed)

    Logger.warning("[Columba] dial failed", fields)
  end

  def log([:columba, :connection, :drain], measurements, metadata, _config) do
    fields =
      measurements
      |> closing(metadata)
      |> detailed(metadata)

    Logger.info("[Columba] connection draining", fields)
  end

  def log(
        [:columba, :connection, :down],
        %{in_flight: 0, queued: 0} = measurements,
        %{reason: :goaway} = metadata,
        _config
      ) do
    fields = closing(measurements, metadata)

    Logger.info("[Columba] connection down", fields)
  end

  def log([:columba, :connection, :down], measurements, metadata, _config) do
    fields = closing(measurements, metadata)

    Logger.warning("[Columba] connection down", fields)
  end

  def log([:columba, :authorization, :refresh], %{duration: duration}, metadata, _config) do
    duration_ms = ms(duration)
    lifetime_s = div(metadata.lifetime, 1_000)
    fields = authorization(metadata, duration_ms: duration_ms, lifetime_s: lifetime_s)

    Logger.info("[Columba] authorization refreshed", fields)
  end

  def log([:columba, :authorization, :error], measurements, metadata, _config) do
    duration_ms = ms(measurements.duration)
    reason = reason(metadata)
    failed = [duration_ms: duration_ms, failures: measurements.failures, reason: reason]
    fields = authorization(metadata, failed)

    Logger.warning("[Columba] authorization failed", fields)
  end

  def log([:columba, :authorization, :expired], _measurements, metadata, _config) do
    fields = authorization(metadata, [])

    Logger.warning("[Columba] authorization expired", fields)
  end

  defp closing(%{in_flight: in_flight, queued: queued}, metadata) do
    reason = reason(metadata)

    connection(metadata, reason: reason, in_flight: in_flight, queued: queued)
  end

  defp detailed(fields, %{detail: detail}) when detail != nil do
    text = inspect(detail, printable_limit: @reason_limit)

    [{:detail, text} | fields]
  end

  defp detailed(fields, _undetailed), do: fields

  defp connection(%{pool: pool, slot: slot, endpoint: {_scheme, host, port}}, measured) do
    name = inspect(pool)

    [pool: name, slot: slot, host: host, port: port] ++ measured
  end

  defp authorization(%{pool: pool}, measured) do
    name = inspect(pool)

    [{:pool, name} | measured]
  end

  defp reason(%{reason: reason}), do: inspect(reason, printable_limit: @reason_limit)

  defp ms(native), do: System.convert_time_unit(native, :native, :millisecond)
end
