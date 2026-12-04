defmodule Columba.PoolTest do
  use ExUnit.Case, async: true

  import Columba.Eventually

  alias Columba.Authorization
  alias Columba.Pool
  alias Columba.ScriptedServer

  setup context do
    listener = ScriptedServer.listen()
    name = Module.concat(context.module, context.test)

    config = %{
      name: name,
      service: Columba.APNS,
      service_config: %{},
      authorization: nil,
      size: 3,
      connection: %{
        endpoint: {:http, "localhost", listener.port},
        transport_opts: fn -> [] end,
        connect_timeout: 1_000,
        backoff_min: 10,
        backoff_max: 100,
        drain_timeout: 1_000,
        ping_timeout: 1_000,
        ping_interval: 30_000,
        validate_after: 5_000,
        max_consecutive_timeouts: 3,
        send_timeout: 1_000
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

  test "config/1 returns service config without authorization", %{name: name, config: config} do
    start_supervised!({Pool, config})

    assert Pool.config(name) == %{
             service: Columba.APNS,
             service_config: %{},
             authorized?: false
           }

    assert Registry.lookup(name, :authorization) == []
  end

  test "runs an authorization process when given a credential source", context do
    %{name: name, config: config} = context
    source = fn -> {:ok, "bearer from-source", 60_000} end
    authorization = %{source: source, source_timeout: 1_000}
    start_supervised!({Pool, %{config | authorization: authorization}})

    assert %{authorized?: true} = Pool.config(name)
    assert [{_authorization, nil}] = Registry.lookup(name, :authorization)
    wait_until(fn -> Authorization.current(name) == {:ok, "bearer from-source"} end)
  end

  test "replaces a crashed authorization process and leaves the connections running", context do
    %{listener: listener, name: name, config: config} = context
    source = fn -> {:ok, "bearer from-source", 60_000} end
    authorization = %{source: source, source_timeout: 1_000}
    start_supervised!({Pool, %{config | authorization: authorization}})
    for _slot <- 1..3, do: ScriptedServer.accept(listener)
    wait_until(fn -> length(ready(name)) == 3 end)
    connections = Enum.sort(ready(name))
    [{crashed, nil}] = Registry.lookup(name, :authorization)

    Process.exit(crashed, :kill)

    wait_until(fn ->
      match?(
        [{replacement, nil}] when replacement != crashed,
        Registry.lookup(name, :authorization)
      )
    end)

    assert Enum.sort(ready(name)) == connections
  end

  test "config/1 raises for an unstarted pool" do
    assert_raise ArgumentError, fn -> Pool.config(Columba.PoolTest.NeverStarted) end
  end

  test "replaces a crashed connection in its slot and leaves the others running", context do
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

  test "restarts its connections when the registry crashes", context do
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

  test "two pools run under one supervisor", context do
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
