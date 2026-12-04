defmodule Columba.ConnectionTest do
  use ExUnit.Case, async: true

  import Columba.Eventually
  import ExUnit.CaptureLog

  alias Columba.Connection
  alias Columba.Relay
  alias Columba.ScriptedServer
  alias Columba.TestPKI

  defp config(context, overrides) do
    context
    |> unsealed(overrides)
    |> Map.update!(:transport_opts, &sealed/1)
  end

  defp sealed(socket), do: fn -> socket end

  defp unsealed(context, overrides) do
    Map.merge(
      %{
        endpoint: {:http, "localhost", context.listener.port},
        registry: context.registry,
        slot: 1,
        tasks: context.tasks,
        transport_opts: [],
        connect_timeout: 1_000,
        backoff_min: 10,
        backoff_max: 100,
        drain_timeout: 1_000,
        ping_timeout: 1_000,
        ping_interval: 30_000,
        validate_after: 5_000,
        max_consecutive_timeouts: 3,
        send_timeout: 1_000
      },
      Map.new(overrides)
    )
  end

  defp start_connection(context, overrides \\ []) do
    spec = {Connection, config(context, overrides)}

    start_supervised!(spec)
  end

  defp from_now(ms), do: System.monotonic_time(:millisecond) + ms

  defp async_request(connection, path, opts \\ []) do
    send_by = Keyword.get(opts, :send_by, 2_000)
    reply_by = Keyword.get(opts, :reply_by, 2_000)
    headers = Keyword.get(opts, :headers, [])
    body = Keyword.get(opts, :body, "{}")

    Task.async(fn ->
      Connection.request(
        connection,
        {path, headers, body},
        from_now(send_by),
        from_now(reply_by)
      )
    end)
  end

  setup context do
    listener = ScriptedServer.listen()
    tasks = start_supervised!(Task.Supervisor)
    registry = Module.concat(context.module, context.test)
    start_supervised!({Registry, keys: :unique, name: registry})

    %{listener: listener, tasks: tasks, registry: registry}
  end

  describe "request/4 on a served connection" do
    test "posts the request and replies with the response", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)

      call =
        async_request(connection, "/3/device/aa",
          headers: [{"apns-topic", "com.example.MyApp"}],
          body: ~s({"aps":{"alert":"Hello"}})
        )

      request = ScriptedServer.request(peer)

      assert {":method", "POST"} in request.headers
      assert {":path", "/3/device/aa"} in request.headers
      assert {"apns-topic", "com.example.MyApp"} in request.headers
      assert request.body == ~s({"aps":{"alert":"Hello"}})

      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")

      assert Task.await(call) == {:ok, 200, [{"apns-id", "id-1"}], ""}
    end

    test "serves a request after a message it has no use for", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      wait_until(fn -> state(connection) == :ready end)

      send(connection, :stray)
      call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")

      assert Task.await(call) == {:ok, 200, [{"apns-id", "id-1"}], ""}
    end

    test "replies with the status and body of a refusal", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)

      :ok =
        ScriptedServer.respond(
          peer,
          request.stream,
          400,
          [{"apns-id", "id-2"}],
          ~s({"reason":"BadDeviceToken"})
        )

      assert Task.await(call) ==
               {:ok, 400, [{"apns-id", "id-2"}], ~s({"reason":"BadDeviceToken"})}
    end

    test "carries concurrent requests on one connection", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)

      calls =
        for path <- ["/3/device/aa", "/3/device/bb", "/3/device/cc"], into: %{} do
          {path, async_request(connection, path)}
        end

      requests =
        for _call <- calls do
          request = ScriptedServer.request(peer)
          {":path", path} = List.keyfind(request.headers, ":path", 0)

          {path, request.stream}
        end

      for {path, stream} <- Enum.reverse(requests) do
        :ok = ScriptedServer.respond(peer, stream, 200, [{"apns-id", path}], "")
      end

      for {path, call} <- calls do
        assert Task.await(call) == {:ok, 200, [{"apns-id", path}], ""}
      end
    end
  end

  describe "a request with a header value that is no string" do
    test "is answered rejected and leaves the requests in flight", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      innocent = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)
      headers = [{"apns-topic", "com.example.MyApp"}, {"apns-collapse-id", 42}]
      malformed = {"/3/device/bb", headers, "{}"}
      deadline = from_now(1_000)

      assert Connection.request(connection, malformed, deadline, deadline) ==
               {:error, :rejected, {:invalid_header, "apns-collapse-id"}}

      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")

      assert Task.await(innocent) == {:ok, 200, [{"apns-id", "id-1"}], ""}
    end
  end

  describe "a new connection" do
    test "announces that it takes no pushed streams", context do
      _connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)

      assert {:enable_push, 0} in ScriptedServer.next(peer, :settings)
    end

    test "keeps requests queued until the server acknowledges its first ping", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, auto_pong: false)
      call = async_request(connection, "/3/device/aa")

      opaque = ScriptedServer.next(peer, :ping)

      refute ScriptedServer.next?(peer, :request, 100)

      :ok = ScriptedServer.pong(peer, opaque)
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)
    end
  end

  describe "deadlines" do
    test "a request still queued at send_by is answered not_sent", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, auto_pong: false)
      opaque = ScriptedServer.next(peer, :ping)

      call = async_request(connection, "/3/device/aa", send_by: 50)

      assert Task.await(call) == {:error, :not_sent, :deadline}

      :ok = ScriptedServer.pong(peer, opaque)

      refute ScriptedServer.next?(peer, :request, 100)
    end

    test "a request whose send_by has passed on arrival is answered not_sent", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      warm = async_request(connection, "/3/device/warm")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")
      {:ok, 200, [], ""} = Task.await(warm)

      late = from_now(-1)

      assert Connection.request(connection, {"/3/device/aa", [], "{}"}, late, late) ==
               {:error, :not_sent, :deadline}

      refute ScriptedServer.next?(peer, :request, 100)
    end

    test "a request still in flight at reply_by is cancelled and answered unconfirmed", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/aa", reply_by: 100)
      request = ScriptedServer.request(peer)

      assert Task.await(call) == {:error, :unconfirmed, :deadline}
      assert ScriptedServer.next(peer, :reset) == {request.stream, :cancel}
    end

    test "a response to a cancelled request is dropped and the connection keeps serving",
         context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/aa", reply_by: 100)
      cancelled = ScriptedServer.request(peer)
      {:error, :unconfirmed, :deadline} = Task.await(call)
      {_stream, :cancel} = ScriptedServer.next(peer, :reset)

      :ok = ScriptedServer.respond(peer, cancelled.stream, 200, [{"apns-id", "late"}], "")

      call = async_request(connection, "/3/device/bb")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-2"}], "")

      assert Task.await(call) == {:ok, 200, [{"apns-id", "id-2"}], ""}
    end

    test "a response before reply_by leaves the stream uncancelled", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/aa", reply_by: 500)
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)
      refute ScriptedServer.next?(peer, :reset, 600)
    end
  end

  describe "request/4 against a failing connection process" do
    test "answers unconfirmed when the connection exits", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/aa")
      _request = ScriptedServer.request(peer)

      Process.exit(connection, :kill)

      assert Task.await(call) == {:error, :unconfirmed, {:connection_down, :killed}}
    end

    test "answers not_sent when the connection had exited before the request", context do
      connection = start_connection(context)
      :ok = stop_supervised!({Connection, 1})
      deadline = from_now(1_000)

      assert Connection.request(connection, {"/3/device/aa", [], "{}"}, deadline, deadline) ==
               {:error, :not_sent, {:connection_down, :noproc}}
    end

    test "answers unconfirmed one grace period after reply_by when no reply comes", context do
      connection = start_connection(context)
      _peer = ScriptedServer.accept(context.listener)
      :ok = :sys.suspend(connection)
      soon = from_now(20)

      assert Connection.request(connection, {"/3/device/aa", [], "{}"}, soon, soon) ==
               {:error, :unconfirmed, :unresponsive}

      :ok = :sys.resume(connection)

      refute_receive {_alias, {:error, _class, _reason}}, 100
    end
  end

  describe "connecting" do
    test "retries a refused connection and posts the requests queued meanwhile", context do
      %{socket: socket, port: port} = context.listener
      :ok = :gen_tcp.close(socket)
      connection = start_connection(context, backoff_min: 20, backoff_max: 40)
      call = async_request(connection, "/3/device/aa")
      wait_until(fn -> data(connection).failures > 0 end)

      listener = ScriptedServer.listen(port)
      peer = ScriptedServer.accept(listener, timeout: 2_000)
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)
    end

    test "answers a request that reaches send_by with the failure of its last dial", context do
      :ok = :gen_tcp.close(context.listener.socket)
      connection = start_connection(context, backoff_min: 5_000, backoff_max: 5_000)
      wait_until(fn -> data(connection).failures >= 2 end)
      call = async_request(connection, "/3/device/aa", send_by: 50)

      assert Task.await(call) == {:error, :not_sent, {:deadline, :econnrefused}}
    end

    test "answers a request that reaches send_by with the loss it is dialing after", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      wait_until(fn -> state(connection) == :ready end)
      :ok = ScriptedServer.close(peer)
      wait_until(fn -> state(connection) == :validating end)
      call = async_request(connection, "/3/device/aa", send_by: 50)

      assert Task.await(call) == {:error, :not_sent, {:deadline, :closed}}
    end

    test "answers with the deadline alone once a dial has succeeded", context do
      %{socket: socket, port: port} = context.listener
      :ok = :gen_tcp.close(socket)
      connection = start_connection(context, backoff_min: 20, backoff_max: 40)
      wait_until(fn -> data(connection).failures > 0 end)
      listener = ScriptedServer.listen(port)
      accept = [timeout: 2_000, settings: [max_concurrent_streams: 1]]
      peer = ScriptedServer.accept(listener, accept)
      _first = async_request(connection, "/3/device/aa")
      _request = ScriptedServer.request(peer)
      second = async_request(connection, "/3/device/bb", send_by: 50)

      assert Task.await(second) == {:error, :not_sent, :deadline}
    end

    test "waits longer after each consecutive failure", context do
      _connection = start_connection(context, backoff_min: 100, backoff_max: 400)

      accepted_at =
        for _attempt <- 1..4 do
          {:ok, socket} = :gen_tcp.accept(context.listener.socket, 2_000)
          :ok = :gen_tcp.close(socket)

          System.monotonic_time(:millisecond)
        end

      [_first, second, third, fourth] = accepted_at

      assert third - second >= 50
      assert fourth - third >= 100
    end

    test "dials again when the handshake times out", context do
      endpoint = {:https, "localhost", context.listener.port}

      _connection =
        start_connection(context, endpoint: endpoint, connect_timeout: 50, backoff_min: 10)

      assert {:ok, _first} = :gen_tcp.accept(context.listener.socket, 1_000)
      assert {:ok, _second} = :gen_tcp.accept(context.listener.socket, 1_000)
    end

    test "dials again when the dialing task dies", context do
      endpoint = {:https, "localhost", context.listener.port}

      _connection =
        start_connection(context, endpoint: endpoint, connect_timeout: 5_000, backoff_min: 10)

      {:ok, _first} = :gen_tcp.accept(context.listener.socket, 1_000)
      [dialing] = Task.Supervisor.children(context.tasks)
      Process.exit(dialing, :kill)

      assert {:ok, _second} = :gen_tcp.accept(context.listener.socket, 1_000)
      assert [redialing] = Task.Supervisor.children(context.tasks)
      assert redialing != dialing
    end

    test "reports the tag of the exit that ended the dialing task", context do
      %{registry: registry} = context
      events = [[:columba, :connection, :dial_error]]
      telemetry = :telemetry_test.attach_event_handlers(self(), events)
      on_exit(fn -> :telemetry.detach(telemetry) end)
      endpoint = {:https, "localhost", context.listener.port}

      _connection =
        start_connection(context, endpoint: endpoint, connect_timeout: 5_000, backoff_min: 10)

      {:ok, _first} = :gen_tcp.accept(context.listener.socket, 1_000)
      [dialing] = Task.Supervisor.children(context.tasks)
      Process.exit(dialing, {:shutdown, "key-marker"})

      assert_receive {[:columba, :connection, :dial_error], ^telemetry, _measurements,
                      %{pool: ^registry, reason: reason}},
                     1_000

      assert reason == {:exit, :shutdown}
    end
  end

  describe "a dropped connection" do
    test "is replaced by a new one", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      :ok = ScriptedServer.close(peer)

      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)
    end

    test "is replaced at once after staying up for backoff_max", context do
      connection = start_connection(context, backoff_min: 300, backoff_max: 300)
      first = ScriptedServer.accept(context.listener)
      wait_until(fn -> state(connection) == :ready end)
      :ok = ScriptedServer.close(first)
      second = ScriptedServer.accept(context.listener)
      wait_until(fn -> state(connection) == :ready end)

      Process.sleep(350)
      :ok = ScriptedServer.close(second)

      assert {:ok, _third} = :gen_tcp.accept(context.listener.socket, 100)
    end

    test "is replaced after a wait when lost sooner, twice in a row", context do
      connection = start_connection(context, backoff_min: 300, backoff_max: 300)
      first = ScriptedServer.accept(context.listener)
      wait_until(fn -> state(connection) == :ready end)
      :ok = ScriptedServer.close(first)
      second = ScriptedServer.accept(context.listener)
      wait_until(fn -> state(connection) == :ready end)

      :ok = ScriptedServer.close(second)

      assert {:error, :timeout} = :gen_tcp.accept(context.listener.socket, 100)
      assert {:ok, _third} = :gen_tcp.accept(context.listener.socket, 1_000)
    end

    test "answers unconfirmed for the requests in flight", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/aa")
      _request = ScriptedServer.request(peer)

      :ok = ScriptedServer.close(peer)

      assert Task.await(call) == {:error, :unconfirmed, {:connection_lost, :closed}}
    end

    test "answers not_sent for the requests still queued", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, auto_pong: false)
      _opaque = ScriptedServer.next(peer, :ping)
      call = async_request(connection, "/3/device/aa")
      wait_until(fn -> map_size(data(connection).queued) == 1 end)

      :ok = ScriptedServer.close(peer)

      assert Task.await(call) == {:error, :not_sent, {:connection_lost, :closed}}
    end

    test "answers not_sent for a request whose send fails", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      warm = async_request(connection, "/3/device/warm")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")
      {:ok, 200, [], ""} = Task.await(warm)
      socket = Mint.HTTP2.get_socket(data(connection).mint)

      :ok = :sys.suspend(connection)
      call = async_request(connection, "/3/device/aa")
      :ok = ScriptedServer.close(peer)
      wait_until(fn -> :erlang.port_info(socket, :connected) == :undefined end)
      :ok = :sys.resume(connection)

      assert Task.await(call) == {:error, :not_sent, {:send_failed, :closed}}

      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/bb")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)
    end

    test "answers not_sent for queued requests when a cancellation finds the socket closed",
         context do
      connection = start_connection(context)
      settings = [max_concurrent_streams: 1]
      peer = ScriptedServer.accept(context.listener, settings: settings, replenish: false)
      wait_until(fn -> entry(context, 1) == {connection, {:ready, 0, 1}} end)
      in_flight = async_request(connection, "/3/device/aa", reply_by: 100)
      _request = ScriptedServer.request(peer)
      queued = async_request(connection, "/3/device/bb")
      wait_until(fn -> map_size(data(connection).queued) == 1 end)
      socket = Mint.HTTP2.get_socket(data(connection).mint)

      :ok = :sys.suspend(connection)

      wait_until(fn ->
        Process.info(connection, :message_queue_len) == {:message_queue_len, 1}
      end)

      :ok = ScriptedServer.close(peer)
      wait_until(fn -> :erlang.port_info(socket, :connected) == :undefined end)
      :ok = :sys.resume(connection)

      assert Task.await(in_flight) == {:error, :unconfirmed, :deadline}
      assert Task.await(queued) == {:error, :not_sent, {:connection_lost, :closed}}

      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/cc")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)
    end
  end

  describe "a peer that stops reading" do
    @large_body_bytes 4_000_000

    defp stalled_peer(listener) do
      peer = ScriptedServer.accept(listener, settings: [initial_window_size: @large_body_bytes])
      :ok = ScriptedServer.window_update(peer, 0, @large_body_bytes)
      :ok = ScriptedServer.ping(peer, "windowed")
      "windowed" = ScriptedServer.next(peer, :pong)
      :ok = ScriptedServer.pause(peer)

      peer
    end

    defp fill_socket(connection) do
      body = String.duplicate("a", @large_body_bytes)
      call = async_request(connection, "/3/device/large", body: body, reply_by: 5_000)
      wait_until(fn -> map_size(data(connection).streams) == 1 end)

      call
    end

    test "fails the write blocked for send_timeout and dials again", context do
      listener = ScriptedServer.listen(0, recbuf: 4_096)
      endpoint = {:http, "localhost", listener.port}
      tuned = [endpoint: endpoint, send_timeout: 100, transport_opts: [sndbuf: 4_096]]
      connection = start_connection(context, tuned)
      _stalled = stalled_peer(listener)
      in_flight = fill_socket(connection)
      blocked = async_request(connection, "/3/device/aa")

      assert Task.await(blocked) == {:error, :not_sent, {:send_failed, :timeout}}
      assert Task.await(in_flight) == {:error, :unconfirmed, {:connection_lost, :timeout}}

      peer = ScriptedServer.accept(listener)
      call = async_request(connection, "/3/device/bb")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)
    end

    test "fails the write blocked for send_timeout over TLS", context do
      pki = TestPKI.generate()
      listener = ScriptedServer.listen(0, tls: pki.server, recbuf: 4_096)
      endpoint = {:https, "localhost", listener.port}
      transport_opts = Keyword.put(pki.client, :sndbuf, 4_096)
      tuned = [endpoint: endpoint, send_timeout: 100, transport_opts: transport_opts]
      connection = start_connection(context, tuned)
      _stalled = stalled_peer(listener)
      in_flight = fill_socket(connection)
      blocked = async_request(connection, "/3/device/aa")

      assert Task.await(blocked) == {:error, :not_sent, {:send_failed, :timeout}}
      assert Task.await(in_flight) == {:error, :unconfirmed, {:connection_lost, :timeout}}

      _redialed = ScriptedServer.accept(listener)
    end
  end

  describe "GOAWAY" do
    setup context do
      connection =
        start_connection(context, drain_timeout: Map.get(context, :drain_timeout, 1_000))

      peer = ScriptedServer.accept(context.listener)

      %{connection: connection, peer: peer}
    end

    test "answers not_sent for streams above the last stream id and lets the rest finish",
         %{connection: connection, peer: peer} do
      first = async_request(connection, "/3/device/aa")
      %{stream: first_stream} = ScriptedServer.request(peer)
      second = async_request(connection, "/3/device/bb")
      %{stream: _second_stream} = ScriptedServer.request(peer)

      :ok = ScriptedServer.goaway(peer, first_stream, :no_error, ~s({"reason":"Shutdown"}))

      assert Task.await(second) == {:error, :not_sent, :goaway}

      :ok = ScriptedServer.respond(peer, first_stream, 200, [{"apns-id", "id-1"}], "")

      assert Task.await(first) == {:ok, 200, [{"apns-id", "id-1"}], ""}
    end

    test "closes once its streams finish and dials a new connection", context do
      %{connection: connection, peer: peer, listener: listener} = context
      call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.goaway(peer, request.stream, :no_error)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")
      {:ok, 200, [], ""} = Task.await(call)

      assert ScriptedServer.next(peer, :closed) == nil

      peer = ScriptedServer.accept(listener)
      call = async_request(connection, "/3/device/bb")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-2"}], "")

      assert Task.await(call) == {:ok, 200, [{"apns-id", "id-2"}], ""}
    end

    test "answers not_sent at once for a request arriving while streams finish", context do
      %{connection: connection, peer: peer} = context
      first = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.goaway(peer, request.stream, :no_error)
      wait_until(fn -> state(connection) == :draining end)

      late = from_now(2_000)

      assert Connection.request(connection, {"/3/device/bb", [], "{}"}, late, late) ==
               {:error, :not_sent, :draining}

      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(first)
    end

    @tag drain_timeout: 100
    test "answers unconfirmed for streams unfinished at the drain timeout", context do
      %{connection: connection, peer: peer, listener: listener} = context
      call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)

      :ok = ScriptedServer.goaway(peer, request.stream, :no_error)

      assert Task.await(call) == {:error, :unconfirmed, :drain_timeout}
      assert ScriptedServer.next(peer, :closed) == nil
      assert is_pid(ScriptedServer.accept(listener))
    end

    test "with an error code still lets streams up to the last stream id finish", context do
      %{connection: connection, peer: peer, listener: listener} = context
      call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)

      :ok = ScriptedServer.goaway(peer, request.stream, :enhance_your_calm, "too_many_pings")
      wait_until(fn -> state(connection) == :draining end)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")

      assert Task.await(call) == {:ok, 200, [{"apns-id", "id-1"}], ""}
      assert is_pid(ScriptedServer.accept(listener))
    end

    test "a stream cancelled at reply_by while draining completes the drain", context do
      %{connection: connection, peer: peer, listener: listener} = context
      call = async_request(connection, "/3/device/aa", reply_by: 100)
      request = ScriptedServer.request(peer)

      :ok = ScriptedServer.goaway(peer, request.stream, :no_error)

      assert Task.await(call) == {:error, :unconfirmed, :deadline}
      assert is_pid(ScriptedServer.accept(listener))
    end
  end

  describe "GOAWAY before the first ping is acknowledged" do
    test "answers not_sent for the queued requests and dials again", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, auto_pong: false)
      call = async_request(connection, "/3/device/aa")
      wait_until(fn -> map_size(data(connection).queued) == 1 end)

      :ok = ScriptedServer.goaway(peer, 0, :no_error, ~s({"reason":"BadCertificateEnvironment"}))

      assert Task.await(call) == {:error, :not_sent, :goaway}
      assert is_pid(ScriptedServer.accept(context.listener))
    end
  end

  describe "a stream the server resets" do
    setup context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)

      %{connection: connection, peer: peer}
    end

    test "with REFUSED_STREAM is answered not_sent", %{connection: connection, peer: peer} do
      call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)

      :ok = ScriptedServer.reset(peer, request.stream, :refused_stream)

      assert Task.await(call) == {:error, :not_sent, :refused_stream}
    end

    test "with another code is answered unconfirmed", %{connection: connection, peer: peer} do
      call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)

      :ok = ScriptedServer.reset(peer, request.stream, :internal_error)

      assert Task.await(call) ==
               {:error, :unconfirmed, {:stream_error, {:server_closed_request, :internal_error}}}
    end

    test "leaves the connection serving", %{connection: connection, peer: peer} do
      call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.reset(peer, request.stream, :refused_stream)
      {:error, :not_sent, :refused_stream} = Task.await(call)

      call = async_request(connection, "/3/device/bb")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)
    end
  end

  describe "the server's stream limit" do
    test "keeps further requests queued until a stream finishes", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, settings: [max_concurrent_streams: 1])
      first = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)
      second = async_request(connection, "/3/device/bb")

      refute ScriptedServer.next?(peer, :request, 100)

      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")
      request = ScriptedServer.request(peer)

      assert {":path", "/3/device/bb"} in request.headers

      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-2"}], "")

      assert Task.await(first) == {:ok, 200, [{"apns-id", "id-1"}], ""}
      assert Task.await(second) == {:ok, 200, [{"apns-id", "id-2"}], ""}
    end

    test "releases queued requests in order when the server raises it", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, settings: [max_concurrent_streams: 1])
      _first = async_request(connection, "/3/device/aa")
      _request = ScriptedServer.request(peer)
      _second = async_request(connection, "/3/device/bb")
      wait_until(fn -> map_size(data(connection).queued) == 1 end)
      _third = async_request(connection, "/3/device/cc")
      wait_until(fn -> map_size(data(connection).queued) == 2 end)

      :ok = ScriptedServer.settings(peer, max_concurrent_streams: 1_000)

      assert {":path", "/3/device/bb"} in ScriptedServer.request(peer).headers
      assert {":path", "/3/device/cc"} in ScriptedServer.request(peer).headers
    end

    test "answers not_sent when a queued request reaches send_by", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, settings: [max_concurrent_streams: 1])
      _first = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)
      second = async_request(connection, "/3/device/bb", send_by: 50)

      assert Task.await(second) == {:error, :not_sent, :deadline}

      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      refute ScriptedServer.next?(peer, :request, 100)
    end
  end

  describe "flow control" do
    test "keeps a request queued until the connection window reopens", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, replenish: false)
      body = String.duplicate("a", 40_000)
      _first = async_request(connection, "/3/device/aa", body: body)
      %{body: ^body} = ScriptedServer.request(peer)
      _second = async_request(connection, "/3/device/bb", body: body)

      refute ScriptedServer.next?(peer, :request, 100)

      :ok = ScriptedServer.window_update(peer, 0, 40_000)

      assert %{body: ^body} = ScriptedServer.request(peer)
    end

    test "rejects a body larger than the server's stream window", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, settings: [initial_window_size: 10])
      call = async_request(connection, "/3/device/aa", body: String.duplicate("a", 100))

      assert Task.await(call) == {:error, :rejected, {:exceeds_window_size, :request, 10}}
      refute ScriptedServer.next?(peer, :request, 100)
    end
  end

  describe "the first ping" do
    test "unanswered for ping_timeout drops the connection and answers not_sent", context do
      connection = start_connection(context, ping_timeout: 100)
      peer = ScriptedServer.accept(context.listener, auto_pong: false)
      call = async_request(connection, "/3/device/aa")

      assert Task.await(call) == {:error, :not_sent, {:connection_lost, :ping_timeout}}
      assert ScriptedServer.next(peer, :closed) == nil
      assert is_pid(ScriptedServer.accept(context.listener))
    end
  end

  describe "a connection silent for validate_after" do
    setup context do
      overrides = [validate_after: 50, ping_timeout: Map.get(context, :ping_timeout, 1_000)]
      connection = start_connection(context, overrides)
      peer = ScriptedServer.accept(context.listener)
      _first = ScriptedServer.next(peer, :ping)
      wait_until(fn -> state(connection) == :idle end)

      %{connection: connection, peer: peer}
    end

    test "pings before posting the next request", %{connection: connection, peer: peer} do
      :ok = ScriptedServer.auto_pong(peer, false)
      call = async_request(connection, "/3/device/aa")
      opaque = ScriptedServer.next(peer, :ping)

      refute ScriptedServer.next?(peer, :request, 100)

      :ok = ScriptedServer.pong(peer, opaque)
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)
    end

    test "pings when a request in flight reaches reply_by", %{connection: connection, peer: peer} do
      :ok = ScriptedServer.ping(peer, "abcdefgh")
      wait_until(fn -> state(connection) == :ready end)
      call = async_request(connection, "/3/device/aa", reply_by: 150)
      _request = ScriptedServer.request(peer)
      :ok = ScriptedServer.auto_pong(peer, false)

      assert Task.await(call) == {:error, :unconfirmed, :deadline}

      opaque = ScriptedServer.next(peer, :ping)

      assert state(connection) == :validating

      :ok = ScriptedServer.pong(peer, opaque)
      wait_until(fn -> state(connection) == :ready end)
    end

    @tag ping_timeout: 100
    test "answers not_sent and redials when that ping goes unanswered", context do
      %{connection: connection, peer: peer, listener: listener} = context
      :ok = ScriptedServer.auto_pong(peer, false)
      call = async_request(connection, "/3/device/aa")

      assert Task.await(call) == {:error, :not_sent, {:connection_lost, :ping_timeout}}
      assert is_pid(ScriptedServer.accept(listener))
    end
  end

  describe "a silent connection" do
    test "returns to ready on any frame from the server", context do
      connection = start_connection(context, validate_after: 300)
      peer = ScriptedServer.accept(context.listener)
      wait_until(fn -> state(connection) == :idle end)

      :ok = ScriptedServer.ping(peer, "abcdefgh")
      _pong = ScriptedServer.next(peer, :pong)

      assert state(connection) == :ready
    end
  end

  describe "a connection within validate_after of its last frame" do
    test "posts a request without pinging first", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      _first = ScriptedServer.next(peer, :ping)
      _call = async_request(connection, "/3/device/aa")
      _request = ScriptedServer.request(peer)

      refute ScriptedServer.next?(peer, :ping, 50)
    end
  end

  describe "a connection with a validate_after of 0" do
    test "pings before each request", context do
      connection = start_connection(context, validate_after: 0)
      peer = ScriptedServer.accept(context.listener)
      _first = ScriptedServer.next(peer, :ping)
      wait_until(fn -> state(connection) == :idle end)
      :ok = ScriptedServer.auto_pong(peer, false)

      for path <- ["/3/device/aa", "/3/device/bb"] do
        call = async_request(connection, path)
        opaque = ScriptedServer.next(peer, :ping)

        refute ScriptedServer.next?(peer, :request, 100)

        :ok = ScriptedServer.pong(peer, opaque)
        request = ScriptedServer.request(peer)
        :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

        assert {:ok, 200, [], ""} = Task.await(call)
      end
    end
  end

  describe "keepalive" do
    test "pings a connection silent for ping_interval, again and again", context do
      _connection = start_connection(context, ping_interval: 60)
      peer = ScriptedServer.accept(context.listener)

      pings = for _ping <- 1..3, do: ScriptedServer.next(peer, :ping)

      assert pings |> Enum.uniq() |> length() == 3
    end

    test "drops a connection whose ping goes unanswered", context do
      connection = start_connection(context, ping_interval: 60, ping_timeout: 100)
      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/aa")
      _request = ScriptedServer.request(peer)
      :ok = ScriptedServer.auto_pong(peer, false)

      assert Task.await(call) == {:error, :unconfirmed, {:connection_lost, :ping_timeout}}
      assert is_pid(ScriptedServer.accept(context.listener))
    end
  end

  describe "consecutive requests reaching reply_by" do
    test "recycle the connection at max_consecutive_timeouts", context do
      connection = start_connection(context, max_consecutive_timeouts: 2)
      peer = ScriptedServer.accept(context.listener)

      for path <- ["/3/device/aa", "/3/device/bb"] do
        call = async_request(connection, path, reply_by: 50)
        _request = ScriptedServer.request(peer)

        assert Task.await(call) == {:error, :unconfirmed, :deadline}
      end

      assert ScriptedServer.next(peer, :closed) == nil

      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/cc")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)
    end

    test "start over after a completed response", context do
      connection = start_connection(context, max_consecutive_timeouts: 2)
      peer = ScriptedServer.accept(context.listener)

      late = async_request(connection, "/3/device/aa", reply_by: 50)
      _request = ScriptedServer.request(peer)
      {:error, :unconfirmed, :deadline} = Task.await(late)

      served = async_request(connection, "/3/device/bb")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")
      {:ok, 200, [], ""} = Task.await(served)

      late = async_request(connection, "/3/device/cc", reply_by: 50)
      _request = ScriptedServer.request(peer)
      {:error, :unconfirmed, :deadline} = Task.await(late)

      refute ScriptedServer.next?(peer, :closed, 100)
      assert data(connection).timeouts == 1
    end

    test "let the other streams finish before the connection closes", context do
      connection = start_connection(context, max_consecutive_timeouts: 1)
      peer = ScriptedServer.accept(context.listener)
      slow = async_request(connection, "/3/device/aa")
      %{stream: slow_stream} = ScriptedServer.request(peer)
      late = async_request(connection, "/3/device/bb", reply_by: 50)
      _request = ScriptedServer.request(peer)

      assert Task.await(late) == {:error, :unconfirmed, :deadline}
      assert state(connection) == :draining

      turned_away = from_now(2_000)

      assert Connection.request(connection, {"/3/device/cc", [], "{}"}, turned_away, turned_away) ==
               {:error, :not_sent, :draining}

      :ok = ScriptedServer.respond(peer, slow_stream, 200, [{"apns-id", "id-1"}], "")

      assert Task.await(slow) == {:ok, 200, [{"apns-id", "id-1"}], ""}
      assert ScriptedServer.next(peer, :closed) == nil
      assert is_pid(ScriptedServer.accept(context.listener))
    end
  end

  describe "the registry entry" do
    test "carries the status, load and stream capacity under the connection's slot", context do
      connection = start_connection(context, slot: 3)
      _peer = ScriptedServer.accept(context.listener, settings: [max_concurrent_streams: 7])

      wait_until(fn -> entry(context, 3) == {connection, {:ready, 0, 7}} end)
    end

    test "counts queued and in-flight requests as load", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, settings: [max_concurrent_streams: 1])
      _first = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)
      _second = async_request(connection, "/3/device/bb")

      wait_until(fn -> entry(context, 1) == {connection, {:ready, 2, 1}} end)

      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      wait_until(fn -> entry(context, 1) == {connection, {:ready, 0, 1}} end)
    end

    test "follows a capacity the server raises", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener, settings: [max_concurrent_streams: 1])
      wait_until(fn -> entry(context, 1) == {connection, {:ready, 0, 1}} end)

      :ok = ScriptedServer.settings(peer, max_concurrent_streams: 1_000)

      wait_until(fn -> entry(context, 1) == {connection, {:ready, 0, 1_000}} end)
    end

    test "shows a connection without a socket as connecting or backing off", context do
      :ok = :gen_tcp.close(context.listener.socket)
      connection = start_connection(context, backoff_min: 500, backoff_max: 500)

      wait_until(fn -> entry(context, 1) == {connection, {:backoff, 0, 0}} end)
    end

    test "shows an unacknowledged first ping as validating", context do
      connection = start_connection(context)
      _peer = ScriptedServer.accept(context.listener, auto_pong: false)

      wait_until(fn -> entry(context, 1) == {connection, {:validating, 0, 100}} end)
    end

    test "shows a silent connection as idle", context do
      connection = start_connection(context, validate_after: 50)
      _peer = ScriptedServer.accept(context.listener)

      wait_until(fn -> entry(context, 1) == {connection, {:idle, 0, 100}} end)
    end

    test "shows a connection finishing its streams as draining", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      _call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)

      :ok = ScriptedServer.goaway(peer, request.stream, :no_error)

      wait_until(fn -> entry(context, 1) == {connection, {:draining, 1, 100}} end)
    end
  end

  defp entry(context, slot) do
    case Registry.lookup(context.registry, {:connection, slot}) do
      [found] -> found
      [] -> nil
    end
  end

  defp state(connection) do
    {state, _data} = :sys.get_state(connection)

    state
  end

  defp data(connection) do
    {_state, data} = :sys.get_state(connection)

    data
  end

  describe "the state of a connection" do
    test "shows no socket option value", context do
      endpoint = {:https, "localhost", context.listener.port}
      socket = [password: "socket-marker"]
      connection = start_connection(context, endpoint: endpoint, transport_opts: socket)

      shown =
        connection
        |> :sys.get_state()
        |> inspect(limit: :infinity, printable_limit: :infinity)

      refute shown =~ "socket-marker"
    end

    test "shows nothing of a queued request", context do
      connection = start_connection(context)
      _call = async_request(connection, "/3/device/path-marker", marked())
      wait_until(fn -> map_size(data(connection).queued) == 1 end)

      shown =
        connection
        |> :sys.get_state()
        |> inspect(limit: :infinity, printable_limit: :infinity)

      refute shown =~ "marker"
    end

    test "shows no authorization, path or body of a request it posted", context do
      connection = start_connection(context)
      peer = ScriptedServer.accept(context.listener)
      call = async_request(connection, "/3/device/path-marker", marked())
      request = ScriptedServer.request(peer)

      in_flight =
        connection
        |> :sys.get_state()
        |> inspect(limit: :infinity, printable_limit: :infinity)

      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, 200, [], ""} = Task.await(call)

      answered =
        connection
        |> :sys.get_state()
        |> inspect(limit: :infinity, printable_limit: :infinity)

      assert {"authorization", "bearer header-marker"} in request.headers
      refute in_flight =~ "marker"
      refute answered =~ "marker"
    end
  end

  describe "a connection that crashes" do
    test "logs nothing of the request it was handling", context do
      connection = start_connection(context)
      _peer = ScriptedServer.accept(context.listener)
      wait_until(fn -> state(connection) == :ready end)
      :sys.replace_state(connection, fn {state, data} -> {state, %{data | queue: nil}} end)

      log =
        capture_log(fn ->
          call = async_request(connection, "/3/device/path-marker", marked())

          assert {:error, :unconfirmed, {:connection_down, _reason}} = Task.await(call)
        end)

      assert log =~ "terminating"
      refute log =~ "marker"
    end

    test "answers a waiting caller with the names in its exit reason", context do
      connection = start_connection(context)
      _peer = ScriptedServer.accept(context.listener)
      wait_until(fn -> state(connection) == :ready end)

      :sys.replace_state(connection, fn {state, data} ->
        {state, %{data | queue: "state-marker"}}
      end)

      {result, log} =
        with_log(fn ->
          connection
          |> async_request("/3/device/path-marker", marked())
          |> Task.await()
        end)

      assert log =~ "state-marker"

      assert result ==
               {:error, :unconfirmed, {:connection_down, {:badarg, {:queue, :in, 2}}}}
    end
  end

  defp marked do
    [
      headers: [{"authorization", "bearer header-marker"}],
      body: ~s({"aps":{"alert":"body-marker"}})
    ]
  end

  describe "telemetry" do
    setup do
      events =
        for name <- [:up, :down, :drain, :dial_error, :ping], do: [:columba, :connection, name]

      telemetry = :telemetry_test.attach_event_handlers(self(), events)
      on_exit(fn -> :telemetry.detach(telemetry) end)

      %{telemetry: telemetry}
    end

    test "reports the first ping and the connection as up", context do
      %{registry: registry, telemetry: telemetry, listener: listener} = context
      endpoint = {:http, "localhost", listener.port}
      _connection = start_connection(context)
      _peer = ScriptedServer.accept(listener)

      assert_receive {[:columba, :connection, :ping], ^telemetry, %{duration: round_trip},
                      %{pool: ^registry, slot: 1, endpoint: ^endpoint}}

      assert_receive {[:columba, :connection, :up], ^telemetry, %{duration: dial},
                      %{pool: ^registry, slot: 1, endpoint: ^endpoint}}

      assert round_trip > 0
      assert dial >= round_trip
    end

    test "reports a lost connection with its open and queued requests", context do
      %{registry: registry, telemetry: telemetry, listener: listener} = context
      connection = start_connection(context)
      peer = ScriptedServer.accept(listener)
      call = async_request(connection, "/3/device/aa")
      _request = ScriptedServer.request(peer)
      :ok = ScriptedServer.close(peer)

      assert Task.await(call) == {:error, :unconfirmed, {:connection_lost, :closed}}

      assert_receive {[:columba, :connection, :down], ^telemetry, %{in_flight: 1, queued: 0},
                      %{pool: ^registry, slot: 1, reason: :closed}}
    end

    test "reports a refused dial with the failures in a row", context do
      %{registry: registry, telemetry: telemetry, listener: listener} = context
      :ok = :gen_tcp.close(listener.socket)
      _connection = start_connection(context)

      assert_receive {[:columba, :connection, :dial_error], ^telemetry,
                      %{duration: _, failures: 1},
                      %{pool: ^registry, slot: 1, reason: :econnrefused}}

      assert_receive {[:columba, :connection, :dial_error], ^telemetry,
                      %{duration: _, failures: 2},
                      %{pool: ^registry, slot: 1, reason: :econnrefused}}

      refute_received {[:columba, :connection, :down], ^telemetry, _measurements,
                       %{pool: ^registry}}
    end

    test "reports a first ping left unanswered as a dial error", context do
      %{registry: registry, telemetry: telemetry, listener: listener} = context
      _connection = start_connection(context, ping_timeout: 50)
      _peer = ScriptedServer.accept(listener, auto_pong: false)

      assert_receive {[:columba, :connection, :dial_error], ^telemetry,
                      %{duration: _, failures: 1},
                      %{pool: ^registry, slot: 1, reason: :ping_timeout}}

      refute_received {[:columba, :connection, :up], ^telemetry, _measurements,
                       %{pool: ^registry}}
    end

    test "reports a drain after GOAWAY and the connection going down", context do
      %{registry: registry, telemetry: telemetry, listener: listener} = context
      connection = start_connection(context)
      peer = ScriptedServer.accept(listener, settings: [max_concurrent_streams: 1])
      first = async_request(connection, "/3/device/aa")
      %{stream: stream} = ScriptedServer.request(peer)
      queued = async_request(connection, "/3/device/bb")
      wait_until(fn -> entry(context, 1) == {connection, {:ready, 2, 1}} end)
      :ok = ScriptedServer.goaway(peer, stream, :no_error)

      assert_receive {[:columba, :connection, :drain], ^telemetry, %{in_flight: 1, queued: 1},
                      %{pool: ^registry, slot: 1, reason: :goaway, detail: nil}}

      :ok = ScriptedServer.respond(peer, stream, 200, [], "")

      assert {:ok, 200, _headers, _body} = Task.await(first)
      assert {:error, :not_sent, :goaway} = Task.await(queued)

      assert_receive {[:columba, :connection, :down], ^telemetry, %{in_flight: 0, queued: 0},
                      %{pool: ^registry, slot: 1, reason: :goaway}}
    end

    test "reports the error code and debug data of a GOAWAY that has them", context do
      %{registry: registry, telemetry: telemetry, listener: listener} = context
      connection = start_connection(context)
      peer = ScriptedServer.accept(listener)
      _call = async_request(connection, "/3/device/aa")
      %{stream: stream} = ScriptedServer.request(peer)

      :ok = ScriptedServer.goaway(peer, stream, :enhance_your_calm, "too_many_pings")

      assert_receive {[:columba, :connection, :drain], ^telemetry, %{in_flight: 1, queued: 0},
                      %{
                        pool: ^registry,
                        slot: 1,
                        reason: :goaway,
                        detail: {:server_closed_connection, :enhance_your_calm, "too_many_pings"}
                      }}
    end

    test "reports a recycled connection as a drain", context do
      %{registry: registry, telemetry: telemetry, listener: listener} = context
      connection = start_connection(context, max_consecutive_timeouts: 1)
      peer = ScriptedServer.accept(listener)
      call = async_request(connection, "/3/device/aa", reply_by: 50)
      _unanswered = ScriptedServer.request(peer)

      assert Task.await(call) == {:error, :unconfirmed, :deadline}

      assert_receive {[:columba, :connection, :drain], ^telemetry, %{in_flight: 0, queued: 0},
                      %{pool: ^registry, slot: 1, reason: :recycling}}

      assert_receive {[:columba, :connection, :down], ^telemetry, _measurements,
                      %{pool: ^registry, slot: 1, reason: :recycling}}
    end

    test "reports every keepalive ping", context do
      %{registry: registry, telemetry: telemetry, listener: listener} = context
      _connection = start_connection(context, ping_interval: 60)
      _peer = ScriptedServer.accept(listener)

      for _ping <- 1..3 do
        assert_receive {[:columba, :connection, :ping], ^telemetry, %{duration: _},
                        %{pool: ^registry, slot: 1}},
                       1_000
      end
    end
  end

  describe "a TLS peer that falls silent" do
    setup context do
      pki = TestPKI.generate()
      listener = ScriptedServer.listen(0, tls: pki.server)
      relay = start_supervised!({Relay, listener.port})
      port = Relay.port(relay)

      connection =
        start_connection(context,
          endpoint: {:https, "localhost", port},
          transport_opts: pki.client,
          validate_after: 50,
          ping_timeout: 200
        )

      _peer = ScriptedServer.accept(listener)
      wait_until(fn -> state(connection) == :idle end)
      :ok = Relay.freeze(relay)

      %{connection: connection, listener: listener}
    end

    test "answers the request that waited on its ping as not_sent", context do
      call = async_request(context.connection, "/3/device/aa")

      assert Task.await(call) == {:error, :not_sent, {:connection_lost, :ping_timeout}}
    end

    test "dials again when the ping times out", context do
      %{connection: connection, listener: listener} = context
      _call = async_request(connection, "/3/device/aa")

      assert is_pid(ScriptedServer.accept(listener, timeout: 1_000))
    end

    test "shows the connection as backing off or connecting once the ping times out", context do
      %{connection: connection} = context
      _call = async_request(connection, "/3/device/aa")
      wait_until(fn -> match?({_pid, {:validating, 1, _capacity}}, entry(context, 1)) end)

      wait_until(
        fn -> match?({_pid, {status, 0, _}} when status != :validating, entry(context, 1)) end,
        200
      )
    end
  end

  describe "a dial that crashes" do
    setup do
      events = [[:columba, :connection, :dial_error]]
      telemetry = :telemetry_test.attach_event_handlers(self(), events)
      on_exit(fn -> :telemetry.detach(telemetry) end)

      %{telemetry: telemetry}
    end

    test "reports the names in its exit reason and none of the values", context do
      %{telemetry: telemetry, registry: registry} = context
      stack = [{:ssl_config, :init_private_key, 3, [file: ~c"ssl_config.erl", line: 100]}]
      call = {:gen_statem, :call, [self(), {:start, 10_000}, :infinity]}
      reason = {{{:badmatch, {:error, "key-marker"}}, stack}, call}
      outline = {{:badmatch, {:ssl_config, :init_private_key, 3}}, {:gen_statem, :call, 3}}

      config =
        context
        |> unsealed([])
        |> Map.put(:transport_opts, fn -> exit(reason) end)

      log =
        capture_log(fn ->
          connection = start_supervised!({Connection, config})

          assert_receive {[:columba, :connection, :dial_error], ^telemetry, _measurements,
                          %{pool: ^registry, reason: {:exit, ^outline}}},
                         1_000

          request = {"/3/device/aa", [], "{}"}
          send_by = from_now(50)

          assert Connection.request(connection, request, send_by, send_by) ==
                   {:error, :not_sent, {:deadline, {:exit, outline}}}

          dialing = :sys.get_state(connection)
          refute inspect(dialing, limit: :infinity, printable_limit: :infinity) =~ "key-marker"
        end)

      refute log =~ "key-marker"
    end

    test "reports an exception by its module and the frame that raised it", context do
      %{telemetry: telemetry, registry: registry} = context

      config =
        context
        |> unsealed([])
        |> Map.put(:transport_opts, fn -> raise ArgumentError, "got: key-marker" end)

      log =
        capture_log(fn ->
          _connection = start_supervised!({Connection, config})

          assert_receive {[:columba, :connection, :dial_error], ^telemetry, _measurements,
                          %{pool: ^registry, reason: {:error, {ArgumentError, frame}}}},
                         1_000

          assert {Columba.ConnectionTest, _function, 0} = frame
        end)

      refute log =~ "key-marker"
    end

    test "reports a crash inside :ssl and none of the key it crashed on", context do
      %{telemetry: telemetry, registry: registry} = context
      pki = TestPKI.generate()
      listener = ScriptedServer.listen(0, tls: pki.server)
      {:ECPrivateKey, der} = pki.client[:key]
      transport_opts = Keyword.put(pki.client, :key, {:RSAPrivateKey, der})

      scalar =
        :ECPrivateKey
        |> :public_key.der_decode(der)
        |> elem(2)
        |> binary_part(0, 6)
        |> :binary.bin_to_list()

      spaced = Enum.join(scalar, ", ")
      packed = Enum.join(scalar, ",")

      log =
        capture_log(fn ->
          endpoint = {:https, "localhost", listener.port}
          opts = [endpoint: endpoint, transport_opts: transport_opts]
          connection = start_connection(context, opts)

          assert_receive {[:columba, :connection, :dial_error], ^telemetry, _measurements,
                          %{pool: ^registry, reason: {:exit, names}}},
                         1_000

          request = {"/3/device/aa", [], "{}"}
          send_by = from_now(50)
          answer = Connection.request(connection, request, send_by, send_by)
          dialing = :sys.get_state(connection)
          shown = inspect({names, answer, dialing}, limit: :infinity, printable_limit: :infinity)

          assert {:error, :not_sent, {:deadline, {:exit, ^names}}} = answer
          refute shown =~ spaced
        end)

      refute log =~ spaced
      refute log =~ packed
    end
  end

  describe "a dial that :ssl refuses for its options" do
    setup do
      pki = TestPKI.generate()
      listener = ScriptedServer.listen(0, tls: pki.server)
      events = [[:columba, :connection, :dial_error]]
      telemetry = :telemetry_test.attach_event_handlers(self(), events)
      on_exit(fn -> :telemetry.detach(telemetry) end)

      %{pki: pki, listener: listener, telemetry: telemetry}
    end

    defp refusal(context, transport_opts) do
      %{listener: listener, telemetry: telemetry, registry: registry} = context
      endpoint = {:https, "localhost", listener.port}
      _connection = start_connection(context, endpoint: endpoint, transport_opts: transport_opts)

      assert_receive {[:columba, :connection, :dial_error], ^telemetry, _measurements,
                      %{pool: ^registry, reason: reason}},
                     1_000

      reason
    end

    defp pem(der), do: :public_key.pem_encode([{:PrivateKeyInfo, der, :not_encrypted}])

    test "names a refused key option and leaves its value out", context do
      transport_opts = Keyword.put(context.pki.client, :key, pem("first private key"))

      assert refusal(context, transport_opts) == {:options, :key}
    end

    test "names a refused key among certs_keys and leaves its value out", context do
      %{pki: pki} = context
      pair = %{cert: pki.client[:cert], key: pem("first private key")}

      transport_opts =
        pki.client
        |> Keyword.drop([:cert, :key])
        |> Keyword.put(:certs_keys, [pair])

      assert refusal(context, transport_opts) == {:options, :key}
    end

    @tag :tmp_dir
    test "names a key file with two keys and leaves their bytes out", context do
      %{pki: pki, tmp_dir: tmp_dir} = context
      keyfile = Path.join(tmp_dir, "two-keys.pem")
      File.write!(keyfile, pem("first private key") <> pem("second private key"))

      transport_opts =
        pki.client
        |> Keyword.delete(:key)
        |> Keyword.put(:keyfile, keyfile)

      assert refusal(context, transport_opts) == {:options, :keyfile}
    end

    @tag :tmp_dir
    test "reports a missing key file with its path and POSIX error", context do
      %{pki: pki, tmp_dir: tmp_dir} = context
      keyfile = Path.join(tmp_dir, "absent.pem")
      path = String.to_charlist(keyfile)

      transport_opts =
        pki.client
        |> Keyword.delete(:key)
        |> Keyword.put(:keyfile, keyfile)

      assert refusal(context, transport_opts) == {:options, {:keyfile, path, {:error, :enoent}}}
    end

    test "names an engine key without an id and leaves the key out", context do
      transport_opts =
        Keyword.put(context.pki.client, :key, %{algorithm: :ecdsa, engine: "secret"})

      assert refusal(context, transport_opts) == {:options, :key}
    end
  end

  describe "a TLS endpoint" do
    setup do
      pki = TestPKI.generate()
      listener = ScriptedServer.listen(0, tls: pki.server)

      %{pki: pki, listener: listener, endpoint: {:https, "localhost", listener.port}}
    end

    test "is dialed with h2 and the configured client certificate", context do
      %{pki: pki, listener: listener, endpoint: endpoint} = context
      connection = start_connection(context, endpoint: endpoint, transport_opts: pki.client)
      peer = ScriptedServer.accept(listener)
      call = async_request(connection, "/3/device/aa")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")

      assert Task.await(call) == {:ok, 200, [{"apns-id", "id-1"}], ""}
      assert ScriptedServer.tls(peer) == %{protocol: "h2", certificate: pki.client[:cert]}
    end

    test "is dialed when a wildcard in its certificate covers the server name", context do
      %{pki: pki, listener: listener, endpoint: endpoint} = context
      transport_opts = Keyword.put(pki.client, :server_name_indication, ~c"fcm.columba.test")
      connection = start_connection(context, endpoint: endpoint, transport_opts: transport_opts)
      peer = ScriptedServer.accept(listener)
      call = async_request(connection, "/v1/projects/myproject-b5ae1/messages:send")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "{}")

      assert Task.await(call) == {:ok, 200, [], "{}"}
    end

    test "stays undialed when no name in its certificate covers the server name", context do
      %{pki: pki, listener: listener, endpoint: endpoint} = context
      transport_opts = Keyword.put(pki.client, :server_name_indication, ~c"fcm.elsewhere.test")
      connection = start_connection(context, endpoint: endpoint, transport_opts: transport_opts)

      assert is_atom(ScriptedServer.failed_handshake(listener))
      wait_until(fn -> data(connection).failures > 0 end)
      assert state(connection) in [:backoff, :connecting]
    end

    test "stays undialed when its certificate chains to no trusted root", context do
      %{listener: listener, endpoint: endpoint} = context
      connection = start_connection(context, endpoint: endpoint, transport_opts: [])

      assert ScriptedServer.failed_handshake(listener) == :unknown_ca
      wait_until(fn -> data(connection).failures > 0 end)
      assert state(connection) in [:backoff, :connecting]
    end

    test "stays undialed when its certificate names another host", context do
      %{pki: pki, listener: listener} = context
      endpoint = {:https, "127.0.0.1", listener.port}
      connection = start_connection(context, endpoint: endpoint, transport_opts: pki.client)

      assert is_atom(ScriptedServer.failed_handshake(listener))
      wait_until(fn -> data(connection).failures > 0 end)
      assert state(connection) in [:backoff, :connecting]
    end
  end
end
