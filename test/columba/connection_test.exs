defmodule Columba.ConnectionTest do
  use ExUnit.Case, async: true

  alias Columba.Connection
  alias Columba.ScriptedServer

  defp config(context, overrides) do
    Map.merge(
      %{
        endpoint: {:http, "localhost", context.listener.port},
        tasks: context.tasks,
        transport_opts: [],
        connect_timeout: 1_000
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

  setup do
    listener = ScriptedServer.listen()
    tasks = start_supervised!(Task.Supervisor)

    %{listener: listener, tasks: tasks}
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

  describe "a new connection" do
    test "holds requests until the server acknowledges its first ping", context do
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
end
