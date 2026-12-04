defmodule Columba.AuthorizationTest do
  use ExUnit.Case, async: true

  import Columba.Eventually
  import ExUnit.CaptureLog

  alias Columba.Authorization

  setup context do
    registry = Module.concat(context.module, context.test)
    start_supervised!({Registry, keys: :unique, name: registry})
    tasks = start_supervised!(Task.Supervisor)
    test = self()

    source = fn ->
      send(test, {:source, self()})

      receive do
        {:answer, answer} -> answer
        :crash -> raise "the source crashed"
      end
    end

    config = %{
      registry: registry,
      tasks: tasks,
      source: source,
      source_timeout: 5_000,
      backoff_min: 10,
      backoff_max: 40
    }

    %{registry: registry, config: config}
  end

  defp from_now(ms), do: System.monotonic_time(:millisecond) + ms

  defp next_source do
    assert_receive {:source, task}, 2_000

    task
  end

  defp answer(answer) do
    task = next_source()
    send(task, {:answer, answer})

    System.monotonic_time(:millisecond)
  end

  defp published(registry), do: Authorization.current(registry)

  defp replaced?(registry, crashed) do
    match?([{pid, _value}] when pid != crashed, Registry.lookup(registry, :authorization))
  end

  defp waiting?(authorization) do
    {_state, data} = :sys.get_state(authorization)

    MapSet.size(data.waiters) > 0
  end

  defp mailbox(pid) do
    wait_until(fn -> Process.info(pid, :message_queue_len) != {:message_queue_len, 0} end)
    {:messages, messages} = Process.info(pid, :messages)

    inspect(messages, limit: :infinity, printable_limit: :infinity)
  end

  defp queued?(authorization) do
    {:message_queue_len, queued} = Process.info(authorization, :message_queue_len)

    queued > 0
  end

  test "publishes the source's authorization for lock-free reads", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, config})

    answer({:ok, "bearer first", 60_000})

    wait_until(fn -> published(registry) == {:ok, "bearer first"} end)
    assert Authorization.fetch(registry, from_now(0)) == {:ok, "bearer first"}
  end

  test "receives the source's answer with the authorization out of view", context do
    %{registry: registry, config: config} = context
    authorization = start_supervised!({Authorization, config})
    :ok = :sys.log(authorization, true)

    answer({:ok, "bearer header-marker", 60_000})
    wait_until(fn -> published(registry) == {:ok, "bearer header-marker"} end)
    {:ok, events} = :sys.log(authorization, :get)

    assert [_event | _events] = events
    refute inspect(events, limit: :infinity, printable_limit: :infinity) =~ "header-marker"
  end

  describe "a restarted process" do
    test "keeps the authorization its predecessor published", context do
      %{registry: registry, config: config} = context
      start_supervised!({Authorization, config})
      answer({:ok, "bearer first", 60_000})
      wait_until(fn -> published(registry) == {:ok, "bearer first"} end)
      crashed = authorization(registry)

      Process.exit(crashed, :kill)
      wait_until(fn -> replaced?(registry, crashed) end)

      assert Authorization.fetch(registry, from_now(0)) == {:ok, "bearer first"}
      refute_receive {:source, _task}, 100
    end

    test "asks the source again at its predecessor's refresh time", context do
      %{registry: registry, config: config} = context
      start_supervised!({Authorization, config})
      first_at = answer({:ok, "bearer first", 600})
      wait_until(fn -> published(registry) == {:ok, "bearer first"} end)
      crashed = authorization(registry)

      Process.exit(crashed, :kill)
      second_at = answer({:ok, "bearer second", 60_000})

      assert second_at - first_at >= 495
      wait_until(fn -> published(registry) == {:ok, "bearer second"} end)
    end

    test "clears its predecessor's authorization when the lifetime ends", context do
      %{registry: registry, config: config} = context
      start_supervised!({Authorization, config})
      first_at = answer({:ok, "bearer first", 600})
      wait_until(fn -> published(registry) == {:ok, "bearer first"} end)
      crashed = authorization(registry)

      Process.exit(crashed, :kill)
      wait_until(fn -> replaced?(registry, crashed) end)

      assert published(registry) == {:ok, "bearer first"}

      answer({:error, :unreachable})
      _unanswered = next_source()
      wait_until(fn -> published(registry) == :error end)

      assert System.monotonic_time(:millisecond) - first_at >= 595
    end
  end

  test "fetch/2 waits for the first authorization", %{registry: registry, config: config} do
    start_supervised!({Authorization, config})
    task = next_source()
    waiting = Task.async(fn -> Authorization.fetch(registry, from_now(2_000)) end)

    refute Task.yield(waiting, 50)

    send(task, {:answer, {:ok, "bearer first", 60_000}})

    assert Task.await(waiting) == {:ok, "bearer first"}
  end

  test "fetch/2 receives the first authorization inside a function", context do
    %{registry: registry, config: config} = context
    started = start_supervised!({Authorization, config})
    task = next_source()
    waiting = Task.async(fn -> Authorization.fetch(registry, from_now(5_000)) end)
    wait_until(fn -> waiting?(started) end)
    true = :erlang.suspend_process(waiting.pid)

    send(task, {:answer, {:ok, "bearer header-marker", 60_000}})
    shown = mailbox(waiting.pid)
    true = :erlang.resume_process(waiting.pid)

    refute shown =~ "header-marker"
    assert Task.await(waiting) == {:ok, "bearer header-marker"}
  end

  test "fetch/2 receives a published authorization inside a function", context do
    %{registry: registry, config: config} = context
    started = start_supervised!({Authorization, config})
    _unanswered = next_source()
    :ok = :sys.suspend(started)
    fetch = Task.async(fn -> Authorization.fetch(registry, from_now(5_000)) end)
    wait_until(fn -> queued?(started) end)
    true = :erlang.suspend_process(fetch.pid)
    later = from_now(60_000)
    :ok = Registry.put_meta(registry, :authorization, {"bearer header-marker", later, later})
    :ok = :sys.resume(started)
    shown = mailbox(fetch.pid)
    true = :erlang.resume_process(fetch.pid)

    refute shown =~ "header-marker"
    assert Task.await(fetch) == {:ok, "bearer header-marker"}
  end

  test "fetch/2 answers every waiting caller", %{registry: registry, config: config} do
    start_supervised!({Authorization, config})
    task = next_source()

    waiting =
      for _caller <- 1..5 do
        Task.async(fn -> Authorization.fetch(registry, from_now(2_000)) end)
      end

    wait_until(fn ->
      {_state, data} = registry |> authorization() |> :sys.get_state()

      MapSet.size(data.waiters) == 5
    end)

    send(task, {:answer, {:ok, "bearer first", 60_000}})

    assert Task.await_many(waiting) == List.duplicate({:ok, "bearer first"}, 5)
  end

  test "fetch/2 returns the deadline error when no authorization arrives in time", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, config})
    _unanswered = next_source()

    assert Authorization.fetch(registry, from_now(50)) == {:error, {:deadline, nil}}
  end

  test "fetch/2 reports the source's last failure at the deadline", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, config})
    refusal = {:token_endpoint, 400, ~s({"error":"invalid_grant"})}

    answer({:error, refusal})
    _unanswered = next_source()

    assert Authorization.fetch(registry, from_now(50)) == {:error, {:deadline, refusal}}
  end

  test "fetch/2 reports a crashed source by the names in its exit", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, config})
    task = next_source()

    send(task, :crash)
    _unanswered = next_source()

    assert {:error, {:deadline, {:exit, names}}} = Authorization.fetch(registry, from_now(50))
    assert {RuntimeError, {Columba.AuthorizationTest, _function, _arity}} = names
  end

  test "keeps what a source crashed with out of its state and events", context do
    %{registry: registry, config: config} = context
    events = [[:columba, :authorization, :error]]
    telemetry = :telemetry_test.attach_event_handlers(self(), events)
    on_exit(fn -> :telemetry.detach(telemetry) end)
    authorization = start_supervised!({Authorization, config})
    task = next_source()

    send(task, :crash)

    assert_receive {[:columba, :authorization, :error], ^telemetry, _measurements,
                    %{pool: ^registry, reason: reason}},
                   1_000

    backing_off = :sys.get_state(authorization)
    shown = inspect({reason, backing_off}, limit: :infinity, printable_limit: :infinity)

    assert {:exit, {RuntimeError, {Columba.AuthorizationTest, _function, _arity}}} = reason
    refute shown =~ "the source crashed"
  end

  test "leaves the crash report of a source to its task", %{config: config} do
    log =
      capture_log(fn ->
        start_supervised!({Authorization, config})
        task = next_source()
        monitor = Process.monitor(task)
        send(task, :crash)

        assert_receive {:DOWN, ^monitor, :process, ^task, _reason}, 1_000
      end)

    assert log =~ "the source crashed"
  end

  test "fetch/2 reports a stopped source as a source timeout", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, %{config | source_timeout: 30}})
    _stopped = next_source()
    _unanswered = next_source()

    assert Authorization.fetch(registry, from_now(10)) == {:error, {:deadline, :source_timeout}}
  end

  test "fetch/2 reports an answer outside the source contract without its content", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, config})

    answer({:ok, "Bearer without-a-lifetime"})
    _unanswered = next_source()

    assert Authorization.fetch(registry, from_now(50)) == {:error, {:deadline, :bad_return}}
  end

  test "fetch/2 reports a header with a line feed as an answer outside the contract", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, config})

    answer({:ok, "Bearer read-from-a-file\n", 60_000})
    _unanswered = next_source()

    assert Authorization.fetch(registry, from_now(50)) == {:error, {:deadline, :bad_return}}
    assert published(registry) == :error
  end

  test "fetch/2 reports a lifetime that ends after the runtime's last timer", context do
    %{registry: registry, config: config} = context
    started = start_supervised!({Authorization, config})

    answer({:ok, "bearer first", 10 ** 15})
    _unanswered = next_source()

    assert Authorization.fetch(registry, from_now(50)) == {:error, {:deadline, :bad_return}}
    assert authorization(registry) == started
  end

  test "forgets the last failure once the source succeeds", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, config})

    answer({:error, :unreachable})
    answer({:ok, "bearer second", 150})
    wait_until(fn -> published(registry) == {:ok, "bearer second"} end)
    _unanswered = next_source()
    wait_until(fn -> published(registry) == :error end)

    assert Authorization.fetch(registry, from_now(20)) == {:error, {:deadline, nil}}
  end

  test "fetch/2 returns the down error when no authorization process runs", context do
    assert Authorization.fetch(context.registry, from_now(50)) == {:error, :down}
  end

  test "fetch/2 returns the down error when the process exits under a waiting caller",
       context do
    %{registry: registry, config: config} = context
    started = start_supervised!({Authorization, config})
    _unanswered = next_source()
    fetch = Task.async(fn -> Authorization.fetch(registry, from_now(5_000)) end)
    wait_until(fn -> waiting?(started) end)

    Process.exit(started, :kill)

    assert Task.await(fetch) == {:error, :down}
  end

  test "fetch/2 stops waiting one second after the deadline of a process that gives no answer",
       context do
    %{registry: registry, config: config} = context
    started = start_supervised!({Authorization, config})
    _unanswered = next_source()
    :ok = :sys.suspend(started)
    asked_at = System.monotonic_time(:millisecond)

    assert Authorization.fetch(registry, from_now(50)) == {:error, {:deadline, nil}}

    waited = System.monotonic_time(:millisecond) - asked_at
    assert waited >= 1_050
    assert waited < 2_000
    :ok = :sys.resume(started)
  end

  test "fetch/2 answers a caller whose request arrives after the authorization", context do
    %{registry: registry, config: config} = context
    started = start_supervised!({Authorization, config})
    _unanswered = next_source()
    :ok = :sys.suspend(started)
    fetch = Task.async(fn -> Authorization.fetch(registry, from_now(5_000)) end)
    wait_until(fn -> queued?(started) end)
    later = from_now(60_000)
    :ok = Registry.put_meta(registry, :authorization, {"bearer first", later, later})
    :ok = :sys.resume(started)

    assert Task.await(fetch) == {:ok, "bearer first"}
  end

  test "ignores a message it has no use for", context do
    %{registry: registry, config: config} = context
    started = start_supervised!({Authorization, config})
    send(started, :stray)
    answer({:ok, "bearer first", 60_000})

    wait_until(fn -> published(registry) == {:ok, "bearer first"} end)
    assert authorization(registry) == started
  end

  test "asks the source again after five sixths of the lifetime", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, config})

    first_at = answer({:ok, "bearer first", 240})
    second_at = answer({:ok, "bearer second", 60_000})

    assert second_at - first_at >= 195
    wait_until(fn -> published(registry) == {:ok, "bearer second"} end)
  end

  test "keeps the authorization through a failed refresh and clears it when its lifetime ends",
       %{registry: registry, config: config} do
    start_supervised!({Authorization, config})
    first_at = answer({:ok, "bearer first", 600})
    wait_until(fn -> published(registry) == {:ok, "bearer first"} end)

    answer({:error, :unreachable})

    assert published(registry) == {:ok, "bearer first"}

    _unanswered = next_source()
    wait_until(fn -> published(registry) == :error end)

    assert System.monotonic_time(:millisecond) - first_at >= 595
    assert Authorization.fetch(registry, from_now(20)) == {:error, {:deadline, :unreachable}}
  end

  test "asks a failing source again, waiting longer each time", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, config})

    first_at = answer({:error, :unreachable})
    second_at = answer({:error, :unreachable})
    third_at = answer({:error, :unreachable})
    answer({:ok, "bearer fourth", 60_000})

    assert third_at - second_at >= 5
    assert second_at >= first_at
    wait_until(fn -> published(registry) == {:ok, "bearer fourth"} end)
  end

  test "asks again when the source crashes", %{registry: registry, config: config} do
    start_supervised!({Authorization, config})
    task = next_source()

    send(task, :crash)
    answer({:ok, "bearer second", 60_000})

    wait_until(fn -> published(registry) == {:ok, "bearer second"} end)
  end

  test "stops a source that outlasts source_timeout and asks again", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, %{config | source_timeout: 50}})
    stuck = next_source()
    monitor = Process.monitor(stuck)

    assert_receive {:DOWN, ^monitor, :process, ^stuck, :killed}, 1_000

    answer({:ok, "bearer second", 60_000})

    wait_until(fn -> published(registry) == {:ok, "bearer second"} end)
  end

  test "treats an answer outside the source contract as a failure", context do
    %{registry: registry, config: config} = context
    start_supervised!({Authorization, config})

    answer({:ok, :not_a_header, 60_000})
    answer({:ok, "bearer second", 60_000})

    wait_until(fn -> published(registry) == {:ok, "bearer second"} end)
  end

  describe "telemetry" do
    setup do
      events =
        for name <- [:refresh, :error, :expired], do: [:columba, :authorization, name]

      telemetry = :telemetry_test.attach_event_handlers(self(), events)
      on_exit(fn -> :telemetry.detach(telemetry) end)

      %{telemetry: telemetry}
    end

    test "reports a refresh with the source's run time and the lifetime", context do
      %{registry: registry, config: config, telemetry: telemetry} = context
      start_supervised!({Authorization, config})

      answer({:ok, "bearer first", 60_000})

      assert_receive {[:columba, :authorization, :refresh], ^telemetry, %{duration: duration},
                      %{pool: ^registry, lifetime: 60_000}}

      assert duration > 0
    end

    test "reports each failed run with the failures in a row", context do
      %{registry: registry, config: config, telemetry: telemetry} = context
      start_supervised!({Authorization, config})

      answer({:error, :unreachable})
      answer({:error, {:token_endpoint, 503, ""}})

      assert_receive {[:columba, :authorization, :error], ^telemetry, %{duration: _, failures: 1},
                      %{pool: ^registry, reason: :unreachable}}

      assert_receive {[:columba, :authorization, :error], ^telemetry, %{duration: _, failures: 2},
                      %{pool: ^registry, reason: {:token_endpoint, 503, ""}}}
    end

    test "reports the authorization reaching the end of its lifetime", context do
      %{registry: registry, config: config, telemetry: telemetry} = context
      start_supervised!({Authorization, config})

      answer({:ok, "bearer first", 120})
      _unanswered = next_source()

      assert_receive {[:columba, :authorization, :expired], ^telemetry, %{}, %{pool: ^registry}},
                     1_000

      assert published(registry) == :error
    end

    test "stays silent about expiry while a refreshed authorization is current", context do
      %{registry: registry, config: config, telemetry: telemetry} = context
      start_supervised!({Authorization, config})

      answer({:ok, "bearer first", 120})
      answer({:ok, "bearer second", 60_000})

      refute_receive {[:columba, :authorization, :expired], ^telemetry, _measurements,
                      %{pool: ^registry}},
                     250
    end
  end

  defp authorization(registry) do
    [{pid, _value}] = Registry.lookup(registry, :authorization)

    pid
  end
end
