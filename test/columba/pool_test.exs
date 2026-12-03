defmodule Columba.PoolTest do
  use ExUnit.Case, async: true

  import Columba.Eventually

  alias Columba.Pool
  alias Columba.ScriptedServer

  setup context do
    listener = ScriptedServer.listen()
    name = Module.concat(context.module, context.test)

    config = %{
      name: name,
      service: Columba.APNS,
      service_config: %{},
      size: 3,
      connection: %{
        endpoint: {:http, "localhost", listener.port},
        transport_opts: [],
        connect_timeout: 1_000,
        backoff_min: 10,
        backoff_max: 100,
        drain_timeout: 1_000,
        ping_timeout: 1_000,
        ping_interval: 30_000,
        validate_after: 5_000,
        max_consecutive_timeouts: 3
      }
    }

    %{listener: listener, name: name, config: config}
  end

  defp ready(name) do
    for {connection, {:ready, _load, _capacity}} <- Pool.connections(name), do: connection
  end

  defp slot(name, slot) do
    [{connection, _entry}] = Registry.lookup(name, {:connection, slot})

    connection
  end

  test "starts one connection per slot", %{listener: listener, name: name, config: config} do
    start_supervised!({Pool, config})

    for _slot <- 1..3, do: ScriptedServer.accept(listener)

    wait_until(fn -> length(ready(name)) == 3 end)

    assert Enum.sort(ready(name)) == Enum.sort(for slot <- 1..3, do: slot(name, slot))
  end

  test "config/1 returns the pool's service", %{name: name, config: config} do
    start_supervised!({Pool, config})

    assert %{service: Columba.APNS, service_config: %{}} = Pool.config(name)
  end

  test "config/1 raises for a pool that was never started" do
    assert_raise ArgumentError, fn -> Pool.config(Columba.PoolTest.NeverStarted) end
  end

  test "replaces a crashed connection in its slot and leaves the others", context do
    %{listener: listener, name: name, config: config} = context
    start_supervised!({Pool, config})
    for _slot <- 1..3, do: ScriptedServer.accept(listener)
    wait_until(fn -> length(ready(name)) == 3 end)
    [crashed, second, third] = for slot <- 1..3, do: slot(name, slot)

    Process.exit(crashed, :kill)
    _peer = ScriptedServer.accept(listener)
    wait_until(fn -> length(ready(name)) == 3 end)

    assert slot(name, 1) != crashed
    assert slot(name, 2) == second
    assert slot(name, 3) == third
  end

  test "restarts its connections when the registry dies", context do
    %{listener: listener, name: name, config: config} = context
    start_supervised!({Pool, config})
    for _slot <- 1..3, do: ScriptedServer.accept(listener)
    wait_until(fn -> length(ready(name)) == 3 end)
    before = ready(name)
    registry = Process.whereis(name)

    Process.exit(registry, :kill)
    for _slot <- 1..3, do: ScriptedServer.accept(listener)

    wait_until(fn ->
      Process.whereis(name) not in [nil, registry] and length(ready(name)) == 3
    end)

    assert Enum.all?(ready(name), &(&1 not in before))
  end

  test "two pools run side by side under one supervisor", context do
    %{listener: listener, name: name, config: config} = context
    other = Module.concat(name, Other)

    children = [{Pool, %{config | size: 1}}, {Pool, %{config | name: other, size: 1}}]

    start_supervised!(%{
      id: :pools,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
    })

    for _pool <- 1..2, do: ScriptedServer.accept(listener)

    wait_until(fn -> length(ready(name)) == 1 and length(ready(other)) == 1 end)
  end
end
