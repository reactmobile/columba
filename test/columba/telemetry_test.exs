defmodule Columba.TelemetryTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Columba.Telemetry

  @connection %{pool: MyApp.APNS, slot: 2, endpoint: {:https, "api.push.apple.com", 443}}
  @dialed "pool=MyApp.APNS slot=2 host=api.push.apple.com port=443"

  @keys [
    :pool,
    :slot,
    :host,
    :port,
    :duration_ms,
    :failures,
    :reason,
    :detail,
    :in_flight,
    :queued,
    :lifetime_s
  ]

  setup do
    :ok = Telemetry.attach_default_logger()
    on_exit(&Telemetry.detach_default_logger/0)
  end

  defp native(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  defp logged(event, measurements, metadata) do
    capture_log([format: "[$level] $message $metadata\n", metadata: @keys], fn ->
      :telemetry.execute(event, measurements, metadata)
    end)
  end

  test "logs a connection coming up with its dial time" do
    log = logged([:columba, :connection, :up], %{duration: native(153)}, @connection)

    assert log =~ "[info] [Columba] connection up " <> @dialed <> " duration_ms=153"
  end

  test "logs a failed dial as a warning" do
    measurements = %{duration: native(10_000), failures: 3}
    metadata = Map.put(@connection, :reason, :timeout)
    log = logged([:columba, :connection, :dial_error], measurements, metadata)

    assert log =~
             "[warning] [Columba] dial failed " <>
               @dialed <> " duration_ms=10000 failures=3 reason=:timeout"
  end

  test "logs a drain with its in-flight and queued counts" do
    metadata = Map.put(@connection, :reason, :goaway)
    log = logged([:columba, :connection, :drain], %{in_flight: 4, queued: 2}, metadata)

    assert log =~
             "[info] [Columba] connection draining " <>
               @dialed <> " reason=:goaway in_flight=4 queued=2"
  end

  test "logs drain detail when present" do
    detail = {:server_closed_connection, :enhance_your_calm, "too_many_pings"}
    metadata = Map.merge(@connection, %{reason: :goaway, detail: detail})
    log = logged([:columba, :connection, :drain], %{in_flight: 0, queued: 0}, metadata)

    assert log =~
             "[info] [Columba] connection draining " <>
               @dialed <>
               " reason=:goaway detail=" <> inspect(detail) <> " in_flight=0 queued=0"
  end

  test "omits drain detail when nil" do
    metadata = Map.merge(@connection, %{reason: :recycling, detail: nil})
    log = logged([:columba, :connection, :drain], %{in_flight: 2, queued: 0}, metadata)

    assert log =~
             "[info] [Columba] connection draining " <>
               @dialed <> " reason=:recycling in_flight=2 queued=0"
  end

  test "logs a connection going down as a warning" do
    metadata = Map.put(@connection, :reason, :closed)
    log = logged([:columba, :connection, :down], %{in_flight: 1, queued: 0}, metadata)

    assert log =~
             "[warning] [Columba] connection down " <>
               @dialed <> " reason=:closed in_flight=1 queued=0"
  end

  test "logs a connection a GOAWAY closed without failed requests at info" do
    metadata = Map.put(@connection, :reason, :goaway)
    log = logged([:columba, :connection, :down], %{in_flight: 0, queued: 0}, metadata)

    assert log =~
             "[info] [Columba] connection down " <>
               @dialed <> " reason=:goaway in_flight=0 queued=0"
  end

  test "logs a connection a GOAWAY closed with failed requests as a warning" do
    metadata = Map.put(@connection, :reason, :goaway)
    log = logged([:columba, :connection, :down], %{in_flight: 0, queued: 3}, metadata)

    assert log =~
             "[warning] [Columba] connection down " <>
               @dialed <> " reason=:goaway in_flight=0 queued=3"
  end

  test "logs an authorization refresh with its lifetime" do
    metadata = %{pool: MyApp.FCM, lifetime: 3_600_000}
    log = logged([:columba, :authorization, :refresh], %{duration: native(212)}, metadata)

    assert log =~
             "[info] [Columba] authorization refreshed pool=MyApp.FCM duration_ms=212 lifetime_s=3600"
  end

  test "logs an authorization failure as a warning" do
    reason = {:token_endpoint, 400, ~s({"error":"invalid_grant"})}
    measurements = %{duration: native(80), failures: 2}
    metadata = %{pool: MyApp.FCM, reason: reason}
    log = logged([:columba, :authorization, :error], measurements, metadata)

    assert log =~
             "[warning] [Columba] authorization failed pool=MyApp.FCM duration_ms=80 failures=2 reason=" <>
               inspect(reason)
  end

  test "logs an expired authorization as a warning" do
    log = logged([:columba, :authorization, :expired], %{}, %{pool: MyApp.FCM})

    assert log =~ "[warning] [Columba] authorization expired pool=MyApp.FCM"
  end

  test "omits metadata from the log message" do
    plain =
      capture_log([format: "$message\n", metadata: []], fn ->
        :telemetry.execute([:columba, :connection, :up], %{duration: native(153)}, @connection)
      end)

    assert plain == "[Columba] connection up\n"
  end

  test "ignores ping and push events" do
    ping = logged([:columba, :connection, :ping], %{duration: native(12)}, @connection)

    stop =
      logged([:columba, :push, :stop], %{duration: native(40)}, %{
        pool: MyApp.APNS,
        service: Columba.APNS,
        outcome: :ok,
        error: nil,
        attempts: 1
      })

    refute ping =~ "Columba"
    refute stop =~ "Columba"
  end

  test "attach_default_logger/0 returns an error on a second attachment" do
    assert Telemetry.attach_default_logger() == {:error, :already_exists}
  end

  test "detach_default_logger/0 stops logging" do
    assert Telemetry.detach_default_logger() == :ok
    assert logged([:columba, :connection, :up], %{duration: native(1)}, @connection) == ""
    assert Telemetry.detach_default_logger() == {:error, :not_found}
  end
end
