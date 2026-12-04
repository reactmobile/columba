defmodule ColumbaTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Columba.APNS.Notification
  alias Columba.Error
  alias Columba.Pool
  alias Columba.Receipt
  alias Columba.ScriptedServer

  @device_token "00fc13adff785122b4ad28809a3420982341241421348097878e577c991de8f0"

  defp notification do
    @device_token
    |> Notification.new("com.example.MyApp")
    |> Notification.put_aps("alert", "Hello")
  end

  @fcm_name "projects/myproject-b5ae1/messages/0:1500415314455276%31bd1c9631bd1c96"

  @fcm_unavailable JSON.encode!(%{
                     "error" => %{
                       "code" => 503,
                       "message" => "The service is currently unavailable.",
                       "status" => "UNAVAILABLE",
                       "details" => [
                         %{
                           "@type" => "type.googleapis.com/google.firebase.fcm.v1.FcmError",
                           "errorCode" => "UNAVAILABLE"
                         }
                       ]
                     }
                   })

  defp fcm_notification do
    Columba.FCM.Notification.new({:token, "bk3RNwTe3H0:CI2k_HHwgIpoDKCIZvvDMExUdFQ3P1"}, %{
      "notification" => %{
        "title" => "FCM Message",
        "body" => "This is an FCM notification message!"
      }
    })
  end

  defp authorization(nil), do: nil
  defp authorization(source), do: %{source: source, source_timeout: 5_000}

  defp pool_config(pool, listener, size, source \\ nil) do
    %{
      name: pool,
      service: Columba.APNS,
      service_config: %{},
      authorization: authorization(source),
      size: size,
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
  end

  defp next_request do
    receive do
      {ScriptedServer, peer, :request, request} -> {peer, request}
    after
      1_000 -> flunk("no request reached any connection within 1000 ms")
    end
  end

  setup context do
    listener = ScriptedServer.listen()
    pool = Module.concat(context.module, context.test)
    size = Map.get(context, :size, 1)
    accept = Map.get(context, :accept, [])
    start_supervised!({Pool, pool_config(pool, listener, size)})
    peers = for _slot <- 1..size, do: ScriptedServer.accept(listener, accept)

    %{pool: pool, peers: peers}
  end

  describe "push/3" do
    test "posts the notification and returns the service's receipt", %{pool: pool} do
      push = Task.async(fn -> Columba.push(pool, notification()) end)
      {peer, request} = next_request()

      assert {":path", "/3/device/" <> @device_token} in request.headers
      assert {"apns-topic", "com.example.MyApp"} in request.headers
      assert {"apns-push-type", "alert"} in request.headers
      assert JSON.decode!(request.body) == %{"aps" => %{"alert" => "Hello"}}

      apns_id = "eabeae54-14a8-11e5-b60b-1697f925ec7b"
      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", apns_id}], "")

      assert Task.await(push) == {:ok, %Receipt{id: apns_id}}
    end

    test "returns the service's verdict on a refusal", %{pool: pool} do
      push = Task.async(fn -> Columba.push(pool, notification()) end)
      {peer, request} = next_request()
      :ok = ScriptedServer.respond(peer, request.stream, 400, [], ~s({"reason":"BadDeviceToken"}))

      assert {:error, %Error{class: :invalid_token, reason: :bad_device_token, status: 400}} =
               Task.await(push)
    end

    @tag size: 2
    test "posts again on another connection when the first never sent it", %{pool: pool} do
      push = Task.async(fn -> Columba.push(pool, notification()) end)
      {refusing, refused} = next_request()
      :ok = ScriptedServer.reset(refusing, refused.stream, :refused_stream)

      {serving, request} = next_request()
      :ok = ScriptedServer.respond(serving, request.stream, 200, [{"apns-id", "id-1"}], "")

      assert serving != refusing
      assert Task.await(push) == {:ok, %Receipt{id: "id-1"}}
    end

    @tag accept: [auto_pong: false]
    test "returns unavailable when nothing was sent by the timeout", %{pool: pool} do
      assert {:error, %Error{class: :unavailable, reason: :deadline, status: nil}} =
               Columba.push(pool, notification(), timeout: 150)

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    @tag size: 2
    test "returns unconfirmed, and posts once, when the reply is still missing at the timeout",
         %{pool: pool} do
      push =
        Task.async(fn ->
          Columba.push(pool, notification(), timeout: 300, attempt_timeout: 50)
        end)

      {_peer, _request} = next_request()

      assert {:error, %Error{class: :unconfirmed, reason: :deadline, status: nil}} =
               Task.await(push)

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    @tag size: 2
    test "with delivery: :at_least_once posts again when a reply is missing at attempt_timeout",
         %{pool: pool} do
      push =
        Task.async(fn ->
          Columba.push(pool, notification(),
            delivery: :at_least_once,
            timeout: 2_000,
            attempt_timeout: 100
          )
        end)

      {silent, unanswered} = next_request()

      assert ScriptedServer.next(silent, :reset) == {unanswered.stream, :cancel}

      {serving, request} = next_request()
      :ok = ScriptedServer.respond(serving, request.stream, 200, [{"apns-id", "id-2"}], "")

      assert serving != silent
      assert Task.await(push) == {:ok, %Receipt{id: "id-2"}}
    end

    test "with delivery: :at_least_once returns unconfirmed when a sent request is never posted again",
         %{pool: pool} do
      push =
        Task.async(fn ->
          Columba.push(pool, notification(),
            delivery: :at_least_once,
            timeout: 600,
            attempt_timeout: 100
          )
        end)

      {peer, _request} = next_request()
      :ok = ScriptedServer.close(peer)

      assert {:error, %Error{class: :unconfirmed, reason: :connection_lost}} = Task.await(push)
    end

    @tag accept: [settings: [initial_window_size: 10]]
    test "returns rejected for a request the connection refuses to encode", %{pool: pool} do
      assert {:error,
              %Error{
                class: :rejected,
                reason: :exceeds_window_size,
                detail: {:exceeds_window_size, :request, 10}
              }} = Columba.push(pool, notification())
    end

    test "returns rejected for a header field that is no string and posts nothing",
         %{pool: pool} do
      malformed = %{notification() | collapse_id: 42}

      assert Columba.push(pool, malformed) ==
               {:error,
                %Error{
                  class: :rejected,
                  reason: :invalid_notification,
                  detail: {:invalid_notification, :collapse_id}
                }}

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    test "returns rejected for a header field with a line feed and posts nothing",
         %{pool: pool} do
      malformed = %{notification() | collapse_id: "session\n1"}

      assert Columba.push(pool, malformed, timeout: 300) ==
               {:error,
                %Error{
                  class: :rejected,
                  reason: :invalid_notification,
                  detail: {:invalid_notification, :collapse_id}
                }}

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    test "returns rejected for a field of another type and posts nothing", %{pool: pool} do
      malformed = %{notification() | device_token: nil}

      assert Columba.push(pool, malformed) ==
               {:error,
                %Error{
                  class: :rejected,
                  reason: :invalid_notification,
                  detail: {:invalid_notification, :device_token}
                }}

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    test "returns rejected for a notification of another service and posts nothing",
         %{pool: pool} do
      foreign = fcm_notification()

      assert Columba.push(pool, foreign) ==
               {:error,
                %Error{
                  class: :rejected,
                  reason: :invalid_notification,
                  detail: {:invalid_notification, nil}
                }}

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    test "returns an unavailable verdict that names no wait", %{pool: pool} do
      push = Task.async(fn -> Columba.push(pool, notification()) end)
      {peer, request} = next_request()

      :ok =
        ScriptedServer.respond(peer, request.stream, 429, [], ~s({"reason":"TooManyRequests"}))

      assert {:error,
              %Error{class: :unavailable, reason: :too_many_requests, retry_after_ms: nil}} =
               Task.await(push)

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    test "raises for a pool that was never started" do
      assert_raise ArgumentError, fn -> Columba.push(ColumbaTest.NeverStarted, notification()) end
    end

    test "raises for an option it has no use for and posts nothing", %{pool: pool} do
      assert_raise NimbleOptions.ValidationError, ~r/unknown options \[:time_out\]/, fn ->
        Columba.push(pool, notification(), time_out: 5_000, timeout: 100)
      end

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    for timeout <- [:infinity, 0, -1, 1.5] do
      test "raises for a timeout of #{inspect(timeout)}", %{pool: pool} do
        assert_raise NimbleOptions.ValidationError, ~r/invalid value for :timeout option/, fn ->
          Columba.push(pool, notification(), timeout: unquote(timeout))
        end
      end
    end

    test "raises for a timeout longer than receive waits and posts nothing", %{pool: pool} do
      assert_raise NimbleOptions.ValidationError, ~r/invalid value for :timeout option/, fn ->
        Columba.push(pool, notification(), timeout: 4_294_967_296)
      end

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    test "raises for an attempt_timeout of zero", %{pool: pool} do
      assert_raise NimbleOptions.ValidationError,
                   ~r/invalid value for :attempt_timeout option/,
                   fn -> Columba.push(pool, notification(), attempt_timeout: 0, timeout: 100) end
    end

    test "raises for a delivery mode outside the two", %{pool: pool} do
      assert_raise NimbleOptions.ValidationError, ~r/invalid value for :delivery option/, fn ->
        Columba.push(pool, notification(), delivery: :exactly_once, timeout: 100)
      end
    end
  end

  describe "push_many/3" do
    defp addressed(suffix) do
      device_token = "00fc13adff785122b4ad28809a3420982341241421348097878e577c991d" <> suffix

      device_token
      |> Notification.new("com.example.MyApp")
      |> Notification.put_aps("alert", "Hello")
    end

    defp answer_by_path(peer, request) do
      {":path", "/3/device/" <> device_token} = List.keyfind(request.headers, ":path", 0)
      suffix = String.slice(device_token, -4, 4)
      answer(peer, request.stream, suffix)
    end

    defp answer(peer, stream, "dead") do
      body = ~s({"reason":"Unregistered","timestamp":1500000000000})

      ScriptedServer.respond(peer, stream, 410, [], body)
    end

    defp answer(peer, stream, suffix) do
      ScriptedServer.respond(peer, stream, 200, [{"apns-id", "id-" <> suffix}], "")
    end

    test "returns one result per notification, in their order", %{pool: pool} do
      notifications = for suffix <- ["aaa1", "dead", "aaa3"], do: addressed(suffix)
      push = Task.async(fn -> Columba.push_many(pool, notifications) end)

      for _request <- 1..3 do
        {peer, request} = next_request()
        :ok = answer_by_path(peer, request)
      end

      assert [
               {:ok, %Receipt{id: "id-aaa1"}},
               {:error, %Error{class: :invalid_token, reason: :unregistered, status: 410}},
               {:ok, %Receipt{id: "id-aaa3"}}
             ] = Task.await(push)
    end

    test "returns an empty list for no notifications", %{pool: pool} do
      assert Columba.push_many(pool, []) == []
    end

    test "runs every notification under one budget", %{pool: pool} do
      notifications = for suffix <- ["aaa1", "aaa2"], do: addressed(suffix)
      started_at = System.monotonic_time(:millisecond)

      assert [
               {:error, %Error{class: :unconfirmed, reason: :deadline}},
               {:error, %Error{class: :unavailable, reason: :deadline}}
             ] = Columba.push_many(pool, notifications, timeout: 300, max_concurrency: 1)

      assert System.monotonic_time(:millisecond) - started_at < 1_000
      {_peer, _unanswered} = next_request()
      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    test "returns rejected for a malformed notification and delivers the others",
         %{pool: pool} do
      payload = %{"aps" => %{"alert" => "body-marker"}}
      malformed = %Notification{device_token: nil, topic: "topic-marker", payload: payload}
      notifications = [malformed, addressed("aaa2")]

      {results, log} =
        with_log(fn ->
          push = Task.async(fn -> Columba.push_many(pool, notifications) end)
          {peer, request} = next_request()
          :ok = answer_by_path(peer, request)

          Task.await(push)
        end)

      assert [
               {:error,
                %Error{
                  class: :rejected,
                  reason: :invalid_notification,
                  detail: {:invalid_notification, :device_token}
                }},
               {:ok, %Receipt{id: "id-aaa2"}}
             ] = results

      refute log =~ "marker"
    end

    test "raises for a pool that was never started" do
      assert_raise ArgumentError, fn ->
        Columba.push_many(ColumbaTest.NeverStarted, [notification()])
      end
    end

    test "raises for a timeout longer than receive waits and posts nothing", %{pool: pool} do
      assert_raise NimbleOptions.ValidationError, ~r/invalid value for :timeout option/, fn ->
        Columba.push_many(pool, [notification()], timeout: 4_294_967_296)
      end

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    test "raises for a max_concurrency of zero", %{pool: pool} do
      assert_raise NimbleOptions.ValidationError,
                   ~r/invalid value for :max_concurrency option/,
                   fn -> Columba.push_many(pool, [notification()], max_concurrency: 0) end
    end

    test "raises for an option it has no use for", %{pool: pool} do
      assert_raise NimbleOptions.ValidationError, ~r/unknown options \[:time_out\]/, fn ->
        Columba.push_many(pool, [notification()], time_out: 5_000, timeout: 100)
      end
    end
  end

  describe "telemetry" do
    setup do
      events = [[:columba, :push, :start], [:columba, :push, :stop]]
      telemetry = :telemetry_test.attach_event_handlers(self(), events)
      on_exit(fn -> :telemetry.detach(telemetry) end)

      %{telemetry: telemetry}
    end

    test "push/3 emits a start and a stop event around a delivery", context do
      %{pool: pool, telemetry: telemetry} = context
      push = Task.async(fn -> Columba.push(pool, notification()) end)
      {peer, request} = next_request()
      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")

      assert {:ok, %Receipt{id: "id-1"}} = Task.await(push)

      assert_receive {[:columba, :push, :start], ^telemetry, %{system_time: _, monotonic_time: _},
                      %{pool: ^pool, service: Columba.APNS}}

      assert_receive {[:columba, :push, :stop], ^telemetry, %{duration: duration},
                      %{
                        pool: ^pool,
                        service: Columba.APNS,
                        outcome: :ok,
                        error: nil,
                        attempts: 1
                      }}

      assert duration > 0
    end

    @tag size: 2
    test "the stop event counts the attempts and carries the error", context do
      %{pool: pool, telemetry: telemetry} = context
      push = Task.async(fn -> Columba.push(pool, notification()) end)
      {refusing, refused} = next_request()
      :ok = ScriptedServer.reset(refusing, refused.stream, :refused_stream)
      {serving, request} = next_request()
      body = ~s({"reason":"Unregistered","timestamp":1500000000000})
      :ok = ScriptedServer.respond(serving, request.stream, 410, [], body)

      assert {:error, %Error{class: :invalid_token} = error} = Task.await(push)

      assert_receive {[:columba, :push, :stop], ^telemetry, %{duration: _},
                      %{pool: ^pool, outcome: :invalid_token, error: ^error, attempts: 2}}
    end

    @tag accept: [auto_pong: false]
    test "the stop event of a push that nothing sent names its class", context do
      %{pool: pool, telemetry: telemetry} = context

      assert {:error, %Error{class: :unavailable} = error} =
               Columba.push(pool, notification(), timeout: 150)

      assert_receive {[:columba, :push, :stop], ^telemetry, %{duration: _},
                      %{pool: ^pool, outcome: :unavailable, error: ^error, attempts: attempts}}

      assert attempts >= 1
    end

    test "the stop event of a malformed notification counts no round", context do
      %{pool: pool, telemetry: telemetry} = context
      malformed = %{notification() | device_token: nil}

      assert {:error, %Error{class: :rejected} = error} = Columba.push(pool, malformed)

      assert_receive {[:columba, :push, :stop], ^telemetry, %{duration: _},
                      %{pool: ^pool, outcome: :rejected, error: ^error, attempts: 0}}
    end

    test "push_many/3 emits one stop event for each notification", context do
      %{pool: pool, telemetry: telemetry} = context
      notifications = for suffix <- ["aaa1", "aaa2"], do: addressed(suffix)
      push = Task.async(fn -> Columba.push_many(pool, notifications) end)

      for _request <- 1..2 do
        {peer, request} = next_request()
        :ok = answer_by_path(peer, request)
      end

      assert [{:ok, _first}, {:ok, _second}] = Task.await(push)

      for _notification <- 1..2 do
        assert_receive {[:columba, :push, :stop], ^telemetry, %{duration: _},
                        %{pool: ^pool, outcome: :ok, attempts: 1}}
      end
    end
  end

  describe "push/3 through a pool with a credential source" do
    setup context do
      listener = ScriptedServer.listen()
      pool = Module.concat(context.module, "Authorized" <> Atom.to_string(context.test))
      test = self()

      source = fn ->
        send(test, {:source, self()})

        receive do
          {:answer, answer} -> answer
        end
      end

      start_supervised!({Pool, pool_config(pool, listener, 1, source)}, id: :authorized)
      _peer = ScriptedServer.accept(listener)
      assert_receive {:source, task}, 1_000

      %{authorized: pool, source: task}
    end

    test "sends the published authorization header", %{authorized: pool, source: source} do
      send(source, {:answer, {:ok, "bearer eyAia2lkIjogIjhZTDNHM1JSWDciIH0", 60_000}})
      push = Task.async(fn -> Columba.push(pool, notification()) end)
      {peer, request} = next_request()

      assert {"authorization", "bearer eyAia2lkIjogIjhZTDNHM1JSWDciIH0"} in request.headers

      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")

      assert Task.await(push) == {:ok, %Receipt{id: "id-1"}}
    end

    test "waits for the first authorization before posting", context do
      %{authorized: pool, source: source} = context
      push = Task.async(fn -> Columba.push(pool, notification()) end)

      refute_receive {ScriptedServer, _peer, :request, _request}, 100

      send(source, {:answer, {:ok, "bearer late", 60_000}})
      {peer, request} = next_request()

      assert {"authorization", "bearer late"} in request.headers

      :ok = ScriptedServer.respond(peer, request.stream, 200, [], "")

      assert {:ok, %Receipt{}} = Task.await(push)
    end

    test "returns unavailable when no authorization arrives by the timeout", context do
      assert {:error, %Error{class: :unavailable, reason: :no_authorization, detail: nil}} =
               Columba.push(context.authorized, notification(), timeout: 100)

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    test "returns the source's failure when no authorization arrives by the timeout", context do
      %{authorized: pool, source: source} = context
      refusal = {:token_endpoint, 400, ~s({"error":"invalid_grant"})}
      send(source, {:answer, {:error, refusal}})
      assert_receive {:source, _retry}, 1_000

      assert {:error, %Error{class: :unavailable, reason: :no_authorization, detail: ^refusal}} =
               Columba.push(pool, notification(), timeout: 100)
    end
  end

  describe "push/3 through an FCM pool" do
    setup context do
      listener = ScriptedServer.listen()
      pool = Module.concat(context.module, "FCM" <> Atom.to_string(context.test))
      size = Map.get(context, :size, 1)
      source = fn -> {:ok, "Bearer ya29.ElqKBGN2Ri_Uz", 60_000} end

      config =
        pool
        |> pool_config(listener, size, source)
        |> Map.merge(%{service: Columba.FCM, service_config: %{project: "myproject-b5ae1"}})

      start_supervised!({Pool, config}, id: :fcm)
      for _slot <- 1..size, do: ScriptedServer.accept(listener)

      %{fcm: pool}
    end

    @tag size: 2
    test "posts again on another connection after the wait an unavailable verdict names",
         %{fcm: pool} do
      push = Task.async(fn -> Columba.push(pool, fcm_notification()) end)
      {refusing, refused} = next_request()

      assert {":path", "/v1/projects/myproject-b5ae1/messages:send"} in refused.headers
      assert {"authorization", "Bearer ya29.ElqKBGN2Ri_Uz"} in refused.headers

      :ok =
        ScriptedServer.respond(
          refusing,
          refused.stream,
          503,
          [{"retry-after", "0"}],
          @fcm_unavailable
        )

      {serving, request} = next_request()
      :ok = ScriptedServer.respond(serving, request.stream, 200, [], ~s({"name":"#{@fcm_name}"}))

      assert serving != refusing
      assert request.body == refused.body
      assert Task.await(push) == {:ok, %Receipt{id: @fcm_name}}
    end

    test "returns the unavailable verdict when its wait outlasts the timeout", %{fcm: pool} do
      push = Task.async(fn -> Columba.push(pool, fcm_notification(), timeout: 500) end)
      {peer, request} = next_request()

      :ok =
        ScriptedServer.respond(
          peer,
          request.stream,
          503,
          [{"retry-after", "7"}],
          @fcm_unavailable
        )

      assert {:error,
              %Error{
                class: :unavailable,
                reason: :unavailable,
                status: 503,
                retry_after_ms: 7_000
              }} = Task.await(push)

      refute_receive {ScriptedServer, _peer, :request, _request}, 50
    end

    test "waits at least twice the previous wait before a further post", %{fcm: pool} do
      push = Task.async(fn -> Columba.push(pool, fcm_notification(), timeout: 1_800) end)
      {peer, first} = next_request()
      posted_at = System.monotonic_time(:millisecond)

      :ok =
        ScriptedServer.respond(peer, first.stream, 503, [{"retry-after", "1"}], @fcm_unavailable)

      assert_receive {ScriptedServer, ^peer, :request, second}, 1_600
      assert System.monotonic_time(:millisecond) - posted_at >= 1_000

      :ok =
        ScriptedServer.respond(peer, second.stream, 503, [{"retry-after", "0"}], @fcm_unavailable)

      assert {:error, %Error{class: :unavailable, status: 503, retry_after_ms: 0}} =
               Task.await(push)

      refute_receive {ScriptedServer, _peer, :request, _request}, 100
    end
  end

  describe "push/3 to a pool whose dials fail" do
    setup context do
      listener = ScriptedServer.listen()
      :ok = :gen_tcp.close(listener.socket)
      pool = Module.concat(context.module, "Undialed" <> Atom.to_string(context.test))
      start_supervised!({Pool, pool_config(pool, listener, 1)}, id: :undialed)

      %{undialed: pool}
    end

    test "returns unavailable with the failure of the last dial", %{undialed: pool} do
      assert {:error, %Error{class: :unavailable, reason: :deadline, detail: detail}} =
               Columba.push(pool, notification(), timeout: 150)

      assert detail == {:deadline, :econnrefused}
    end
  end

  describe "push/3 to a pool without connections" do
    setup context do
      pool = Module.concat(context.module, "Bare" <> Atom.to_string(context.test))
      static = %{service: Columba.APNS, service_config: %{}, authorized?: false}
      start_supervised!({Registry, keys: :unique, name: pool, meta: [pool: static]})

      %{bare: pool}
    end

    test "returns unavailable at the timeout", %{bare: pool} do
      started_at = System.monotonic_time(:millisecond)

      assert {:error, %Error{class: :unavailable, reason: :no_connection}} =
               Columba.push(pool, notification(), timeout: 100)

      assert System.monotonic_time(:millisecond) - started_at >= 50
    end

    test "returns rejected for a malformed notification without waiting", %{bare: pool} do
      malformed = %{notification() | device_token: nil}
      started_at = System.monotonic_time(:millisecond)

      assert {:error, %Error{class: :rejected, reason: :invalid_notification}} =
               Columba.push(pool, malformed, timeout: 2_000)

      assert System.monotonic_time(:millisecond) - started_at < 1_000
    end
  end

  describe "push/3 to a pool whose authorization process is absent" do
    setup context do
      pool = Module.concat(context.module, "Unauthorized" <> Atom.to_string(context.test))
      static = %{service: Columba.APNS, service_config: %{}, authorized?: true}
      start_supervised!({Registry, keys: :unique, name: pool, meta: [pool: static]})

      %{unauthorized: pool}
    end

    test "returns unavailable at the timeout", %{unauthorized: pool} do
      started_at = System.monotonic_time(:millisecond)

      assert Columba.push(pool, notification(), timeout: 100) ==
               {:error, %Error{class: :unavailable, reason: :no_authorization}}

      assert System.monotonic_time(:millisecond) - started_at >= 50
    end
  end

  describe "push_many/3 through a service that raises" do
    setup context do
      listener = ScriptedServer.listen()
      pool = Module.concat(context.module, "Raising" <> Atom.to_string(context.test))
      config = pool_config(pool, listener, 1)
      start_supervised!({Pool, %{config | service: Columba.RaisingService}}, id: :raising)
      _peer = ScriptedServer.accept(listener)

      %{raising: pool}
    end

    test "reports a notification whose push crashes and delivers the others",
         %{raising: pool} do
      raising = %{addressed("aaa1") | topic: "raise"}
      push = Task.async(fn -> Columba.push_many(pool, [raising, addressed("aaa2")]) end)
      {peer, request} = next_request()
      :ok = answer_by_path(peer, request)

      assert [
               {:error,
                %Error{
                  class: :unconfirmed,
                  reason: :exit,
                  detail: {%RuntimeError{message: "the service raised"}, _stack}
                }},
               {:ok, %Receipt{id: "id-aaa2"}}
             ] = Task.await(push)
    end

    test "logs nothing of a notification whose push crashes", %{raising: pool} do
      payload = %{"aps" => %{"alert" => "body-marker"}}
      raising = %Notification{device_token: "token-marker", topic: "raise", payload: payload}

      log =
        capture_log(fn ->
          assert [{:error, %Error{class: :unconfirmed, reason: :exit}}] =
                   Columba.push_many(pool, [raising])
        end)

      assert log =~ "terminating"
      refute log =~ "marker"
    end
  end
end
