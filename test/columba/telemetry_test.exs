defmodule Columba.TelemetryTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Columba.Telemetry

  @connection %{pool: MyApp.APNS, slot: 2, endpoint: {:https, "api.push.apple.com", 443}}
  @named "Columba MyApp.APNS connection 2 to api.push.apple.com:443"

  setup do
    :ok = Telemetry.attach_default_logger()
    on_exit(&Telemetry.detach_default_logger/0)
  end

  defp native(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  defp logged(event, measurements, metadata) do
    capture_log(fn -> :telemetry.execute(event, measurements, metadata) end)
  end

  test "logs a connection coming up with its dial time" do
    log = logged([:columba, :connection, :up], %{duration: native(153)}, @connection)

    assert log =~ "[info]"
    assert log =~ @named <> " is up after 153 ms"
  end

  test "logs a failed dial as a warning" do
    measurements = %{duration: native(10_000), failures: 3}
    metadata = Map.put(@connection, :reason, :timeout)
    log = logged([:columba, :connection, :dial_error], measurements, metadata)

    assert log =~ "[warning]"
    assert log =~ @named <> " failed to dial after 10000 ms: :timeout (failure 3 in a row)"
  end

  test "logs a drain with the requests it leaves" do
    metadata = Map.put(@connection, :reason, :goaway)
    log = logged([:columba, :connection, :drain], %{in_flight: 4, queued: 2}, metadata)

    assert log =~ "[info]"
    assert log =~ @named <> " is draining: :goaway, 4 in flight, 2 handed back"
  end

  test "logs a connection going down as a warning" do
    metadata = Map.put(@connection, :reason, :closed)
    log = logged([:columba, :connection, :down], %{in_flight: 1, queued: 0}, metadata)

    assert log =~ "[warning]"
    assert log =~ @named <> " is down: :closed, failing 1 in flight and 0 queued"
  end

  test "logs an authorization refresh with its lifetime" do
    metadata = %{pool: MyApp.FCM, lifetime: 3_600_000}
    log = logged([:columba, :authorization, :refresh], %{duration: native(212)}, metadata)

    assert log =~ "[info]"
    assert log =~ "Columba MyApp.FCM authorization refreshed in 212 ms, valid for 3600 s"
  end

  test "logs a failed credential source as a warning" do
    reason = {:token_endpoint, 400, ~s({"error":"invalid_grant"})}
    measurements = %{duration: native(80), failures: 2}
    metadata = %{pool: MyApp.FCM, reason: reason}
    log = logged([:columba, :authorization, :error], measurements, metadata)

    assert log =~ "[warning]"
    assert log =~ "Columba MyApp.FCM authorization failed after 80 ms: " <> inspect(reason)
    assert log =~ "(failure 2 in a row)"
  end

  test "logs an expired authorization as a warning" do
    log = logged([:columba, :authorization, :expired], %{}, %{pool: MyApp.FCM})

    assert log =~ "[warning]"
    assert log =~ "Columba MyApp.FCM authorization expired"
  end

  test "stays silent about pings and pushes" do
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

  test "attach_default_logger/0 reports a second attachment" do
    assert Telemetry.attach_default_logger() == {:error, :already_exists}
  end

  test "detach_default_logger/0 stops the lines" do
    assert Telemetry.detach_default_logger() == :ok
    assert logged([:columba, :connection, :up], %{duration: native(1)}, @connection) == ""
    assert Telemetry.detach_default_logger() == {:error, :not_found}
  end
end
