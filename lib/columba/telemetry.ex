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

  ## Logging

  `attach_default_logger/0` logs the connection and authorization events,
  except the PINGs.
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

  A connection coming up, a drain and an authorization refresh are logged at
  `:info`. A failed dial, a connection going down, a failed credential source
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
    Logger.info(fn -> [connection(metadata), " is up after ", ms(duration), " ms"] end)
  end

  def log([:columba, :connection, :dial_error], measurements, metadata, _config) do
    %{duration: duration, failures: failures} = measurements

    Logger.warning(fn ->
      [
        connection(metadata),
        " failed to dial after ",
        ms(duration),
        " ms: ",
        reason(metadata),
        " (failure #{failures} in a row)"
      ]
    end)
  end

  def log([:columba, :connection, :drain], measurements, metadata, _config) do
    %{in_flight: in_flight, queued: queued} = measurements

    Logger.info(fn ->
      [
        connection(metadata),
        " is draining: ",
        reason(metadata),
        ", #{in_flight} in flight, #{queued} handed back"
      ]
    end)
  end

  def log([:columba, :connection, :down], measurements, metadata, _config) do
    %{in_flight: in_flight, queued: queued} = measurements

    Logger.warning(fn ->
      [
        connection(metadata),
        " is down: ",
        reason(metadata),
        ", failing #{in_flight} in flight and #{queued} queued"
      ]
    end)
  end

  def log([:columba, :authorization, :refresh], %{duration: duration}, metadata, _config) do
    seconds = div(metadata.lifetime, 1_000)

    Logger.info(fn ->
      [authorization(metadata), " refreshed in ", ms(duration), " ms, held for #{seconds} s"]
    end)
  end

  def log([:columba, :authorization, :error], measurements, metadata, _config) do
    %{duration: duration, failures: failures} = measurements

    Logger.warning(fn ->
      [
        authorization(metadata),
        " failed after ",
        ms(duration),
        " ms: ",
        reason(metadata),
        " (failure #{failures} in a row)"
      ]
    end)
  end

  def log([:columba, :authorization, :expired], _measurements, metadata, _config) do
    Logger.warning(fn -> [authorization(metadata), " expired"] end)
  end

  defp connection(%{pool: pool, slot: slot, endpoint: {_scheme, host, port}}) do
    "Columba #{inspect(pool)} connection #{slot} to #{host}:#{port}"
  end

  defp authorization(%{pool: pool}), do: "Columba #{inspect(pool)} authorization"

  defp reason(%{reason: reason}), do: inspect(reason, printable_limit: @reason_limit)

  defp ms(native) do
    native
    |> System.convert_time_unit(:native, :millisecond)
    |> Integer.to_string()
  end
end
