defmodule Columba.ScriptedServerTest do
  use ExUnit.Case, async: true

  alias Columba.ScriptedServer
  alias Columba.TestPKI
  alias Mint.HTTP2
  alias Mint.HTTPError
  alias Mint.TransportError

  defp connect(listener) do
    {:ok, conn} =
      Mint.HTTP.connect(:http, "localhost", listener.port, protocols: [:http2], mode: :passive)

    conn
  end

  defp recv_until(conn, complete?, received \\ []) do
    if complete?.(received) do
      {conn, received}
    else
      {:ok, conn, responses} = HTTP2.recv(conn, 0, 1_000)

      recv_until(conn, complete?, received ++ responses)
    end
  end

  defp recv_until_error(conn, received \\ []) do
    case HTTP2.recv(conn, 0, 200) do
      {:ok, conn, responses} -> recv_until_error(conn, received ++ responses)
      {:error, conn, reason, responses} -> {conn, reason, received ++ responses}
    end
  end

  defp settled?(received, ref) do
    Enum.any?(received, fn
      {:done, ^ref} -> true
      {:error, ^ref, _reason} -> true
      _part -> false
    end)
  end

  defp open(conn) do
    {:ok, conn, ping} = HTTP2.ping(conn)
    {conn, _received} = recv_until(conn, &({:pong, ping} in &1))

    conn
  end

  setup do
    listener = ScriptedServer.listen()
    conn = connect(listener)

    %{listener: listener, conn: conn}
  end

  test "exchanges a request and a response with a Mint client", %{listener: listener, conn: conn} do
    peer = ScriptedServer.accept(listener)
    headers = [{"apns-topic", "com.example.MyApp"}, {"apns-push-type", "alert"}]
    body = ~s({"aps":{"alert":"Hello"}})

    {:ok, conn, ref} = HTTP2.request(conn, "POST", "/3/device/00fc13adff785122", headers, body)

    request = ScriptedServer.request(peer)

    assert request.body == body
    assert {":method", "POST"} in request.headers
    assert {":path", "/3/device/00fc13adff785122"} in request.headers
    assert {"apns-topic", "com.example.MyApp"} in request.headers
    assert {"apns-push-type", "alert"} in request.headers

    :ok =
      ScriptedServer.respond(
        peer,
        request.stream,
        400,
        [{"apns-id", "eabeae54-14a8-11e5-b60b-1697f925ec7b"}],
        ~s({"reason":"BadDeviceToken"})
      )

    {_conn, received} = recv_until(conn, &settled?(&1, ref))

    assert [
             {:status, ^ref, 400},
             {:headers, ^ref, [{"apns-id", "eabeae54-14a8-11e5-b60b-1697f925ec7b"}]},
             {:data, ^ref, ~s({"reason":"BadDeviceToken"})},
             {:done, ^ref}
           ] = received
  end

  test "a response with an empty body ends the stream on its headers", context do
    %{listener: listener, conn: conn} = context
    peer = ScriptedServer.accept(listener)

    {:ok, conn, ref} = HTTP2.request(conn, "POST", "/3/device/aa", [], "{}")
    request = ScriptedServer.request(peer)
    :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")

    {_conn, received} = recv_until(conn, &settled?(&1, ref))

    assert [{:status, ^ref, 200}, {:headers, ^ref, [{"apns-id", "id-1"}]}, {:done, ^ref}] =
             received
  end

  test "respond_headers/4 leaves the stream open", %{listener: listener, conn: conn} do
    peer = ScriptedServer.accept(listener)

    {:ok, conn, ref} = HTTP2.request(conn, "POST", "/3/device/aa", [], "{}")
    request = ScriptedServer.request(peer)
    :ok = ScriptedServer.respond_headers(peer, request.stream, 200, [{"apns-id", "id-1"}])

    {conn, received} = recv_until(conn, &({:status, ref, 200} in &1))

    refute settled?(received, ref)
    assert HTTP2.open_request_count(conn) == 1
  end

  test "accept/2 announces the given settings", %{listener: listener, conn: conn} do
    peer = ScriptedServer.accept(listener, settings: [max_concurrent_streams: 1])

    conn = open(conn)

    assert HTTP2.get_server_setting(conn, :max_concurrent_streams) == 1
    assert ScriptedServer.next(peer, :ping) == <<0::64>>
  end

  test "reports the settings the client announces" do
    listener = ScriptedServer.listen()

    {:ok, _conn} =
      Mint.HTTP.connect(:http, "localhost", listener.port,
        protocols: [:http2],
        mode: :passive,
        client_settings: [enable_push: false]
      )

    peer = ScriptedServer.accept(listener)

    assert {:enable_push, 0} in ScriptedServer.next(peer, :settings)
  end

  test "settings/2 announces new settings on a served connection", context do
    %{listener: listener, conn: conn} = context
    peer = ScriptedServer.accept(listener, settings: [max_concurrent_streams: 1])
    :ok = ScriptedServer.settings(peer, max_concurrent_streams: 1_000)

    conn = open(conn)

    assert HTTP2.get_server_setting(conn, :max_concurrent_streams) == 1_000
  end

  test "leaves a ping unanswered when auto_pong is off", %{listener: listener, conn: conn} do
    peer = ScriptedServer.accept(listener, auto_pong: false)
    {:ok, conn, ping} = HTTP2.ping(conn, "12345678")

    assert ScriptedServer.next(peer, :ping) == "12345678"

    assert {conn, %TransportError{reason: :timeout}, received} = recv_until_error(conn)
    refute {:pong, ping} in received

    :ok = ScriptedServer.pong(peer, "12345678")

    assert {_conn, [{:pong, ^ping}]} = recv_until(conn, &({:pong, ping} in &1))
  end

  test "auto_pong/2 disables automatic pong on a served connection", context do
    %{listener: listener, conn: conn} = context
    peer = ScriptedServer.accept(listener)
    conn = open(conn)

    :ok = ScriptedServer.auto_pong(peer, false)
    {:ok, conn, ping} = HTTP2.ping(conn, "abcdefgh")

    assert {_conn, %TransportError{reason: :timeout}, received} = recv_until_error(conn)
    refute {:pong, ping} in received
  end

  test "ping/2 sends a ping the client acknowledges", %{listener: listener, conn: conn} do
    peer = ScriptedServer.accept(listener)
    :ok = ScriptedServer.ping(peer, "abcdefgh")

    {_conn, %TransportError{reason: :timeout}, []} = recv_until_error(conn)

    assert ScriptedServer.next(peer, :pong) == "abcdefgh"
  end

  test "goaway/4 leaves streams above the last stream id unprocessed", context do
    %{listener: listener, conn: conn} = context
    peer = ScriptedServer.accept(listener)
    {:ok, conn, first} = HTTP2.request(conn, "POST", "/3/device/aa", [], "{}")
    {:ok, conn, second} = HTTP2.request(conn, "POST", "/3/device/bb", [], "{}")
    %{stream: first_stream} = ScriptedServer.request(peer)
    %{stream: second_stream} = ScriptedServer.request(peer)

    assert second_stream > first_stream

    :ok = ScriptedServer.goaway(peer, first_stream, :no_error, ~s({"reason":"Shutdown"}))
    {conn, received} = recv_until(conn, &settled?(&1, second))

    assert [{:error, ^second, %HTTPError{reason: :unprocessed}}] = received
    refute HTTP2.open?(conn)
    assert HTTP2.open?(conn, :read)

    :ok = ScriptedServer.respond(peer, first_stream, 200, [], "")
    {_conn, received} = recv_until(conn, &settled?(&1, first))

    assert {:done, first} in received
  end

  test "reset/3 closes one stream with an error code", %{listener: listener, conn: conn} do
    peer = ScriptedServer.accept(listener)
    {:ok, conn, ref} = HTTP2.request(conn, "POST", "/3/device/aa", [], "{}")
    request = ScriptedServer.request(peer)

    :ok = ScriptedServer.reset(peer, request.stream, :refused_stream)
    {_conn, received} = recv_until(conn, &settled?(&1, ref))

    assert [{:error, ^ref, %HTTPError{reason: {:server_closed_request, :refused_stream}}}] =
             received
  end

  test "reports a stream the client cancels", %{listener: listener, conn: conn} do
    peer = ScriptedServer.accept(listener)
    {:ok, conn, ref} = HTTP2.request(conn, "POST", "/3/device/aa", [], "{}")
    request = ScriptedServer.request(peer)

    {:ok, _conn} = HTTP2.cancel_request(conn, ref)

    assert ScriptedServer.next(peer, :reset) == {request.stream, :cancel}
  end

  test "close/1 drops the connection", %{listener: listener, conn: conn} do
    peer = ScriptedServer.accept(listener)
    {:ok, conn, _ref} = HTTP2.request(conn, "POST", "/3/device/aa", [], "{}")
    _request = ScriptedServer.request(peer)

    :ok = ScriptedServer.close(peer)

    assert {_conn, %TransportError{reason: :closed}, []} = recv_until_error(conn)
  end

  test "commands after close/1 report the closed socket", %{listener: listener} do
    peer = ScriptedServer.accept(listener)
    :ok = ScriptedServer.close(peer)

    assert ScriptedServer.ping(peer, "abcdefgh") == {:error, :closed}
    assert ScriptedServer.close(peer) == :ok
  end

  test "reports the client closing the connection", %{listener: listener, conn: conn} do
    peer = ScriptedServer.accept(listener)
    conn = open(conn)

    {:ok, _conn} = HTTP2.close(conn)

    assert {0, :no_error, _debug} = ScriptedServer.next(peer, :goaway)
    assert ScriptedServer.next(peer, :closed) == nil
  end

  test "next?/3 reports whether a frame arrives", %{listener: listener, conn: conn} do
    peer = ScriptedServer.accept(listener)

    refute ScriptedServer.next?(peer, :request, 50)

    {:ok, _conn, _ref} = HTTP2.request(conn, "POST", "/3/device/aa", [], "{}")

    assert ScriptedServer.next?(peer, :request, 1_000)
  end

  test "withholds connection window updates when replenish is off", context do
    %{listener: listener, conn: conn} = context
    peer = ScriptedServer.accept(listener, replenish: false)
    body = String.duplicate("a", 40_000)

    {:ok, conn, _first} = HTTP2.request(conn, "POST", "/3/device/aa", [], body)
    %{body: ^body} = ScriptedServer.request(peer)

    assert {:error, conn, %HTTPError{reason: {:exceeds_window_size, :connection, 25_535}}} =
             HTTP2.request(conn, "POST", "/3/device/bb", [], body)

    :ok = ScriptedServer.window_update(peer, 0, 40_000)
    conn = open(conn)

    assert {:ok, _conn, _second} = HTTP2.request(conn, "POST", "/3/device/bb", [], body)
    assert %{body: ^body} = ScriptedServer.request(peer)
  end

  test "pause/1 leaves the client's frames unread until resume/1", context do
    %{listener: listener, conn: conn} = context
    peer = ScriptedServer.accept(listener)
    conn = open(conn)
    :ok = ScriptedServer.pause(peer)

    {:ok, _conn, _ref} = HTTP2.request(conn, "POST", "/3/device/aa", [], "{}")

    refute ScriptedServer.next?(peer, :request, 100)

    :ok = ScriptedServer.resume(peer)

    assert %{body: "{}"} = ScriptedServer.request(peer)
  end

  describe "over TLS" do
    setup do
      pki = TestPKI.generate()

      %{pki: pki, secure: ScriptedServer.listen(0, tls: pki.server)}
    end

    defp dial_tls(listener, transport_opts) do
      owner = self()
      opts = [protocols: [:http2], mode: :passive, transport_opts: transport_opts]

      Task.async(fn ->
        with {:ok, conn} <- Mint.HTTP.connect(:https, "localhost", listener.port, opts) do
          Mint.HTTP.controlling_process(conn, owner)
        end
      end)
    end

    test "exchanges a request and a response and reports the handshake", context do
      %{pki: pki, secure: listener} = context
      dial = dial_tls(listener, pki.client)
      peer = ScriptedServer.accept(listener)
      {:ok, conn} = Task.await(dial)

      {:ok, conn, ref} = HTTP2.request(conn, "POST", "/3/device/00fc13adff785122", [], "{}")
      request = ScriptedServer.request(peer)
      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")
      {_conn, received} = recv_until(conn, &settled?(&1, ref))

      assert {:status, ref, 200} in received
      assert ScriptedServer.tls(peer) == %{protocol: "h2", certificate: pki.client[:cert]}
    end

    test "reports a client that presents no certificate", %{pki: pki, secure: listener} do
      dial = dial_tls(listener, cacerts: pki.client[:cacerts])
      peer = ScriptedServer.accept(listener)
      {:ok, _conn} = Task.await(dial)

      assert ScriptedServer.tls(peer) == %{protocol: "h2", certificate: nil}
    end

    test "failed_handshake/2 returns the alert of a client that distrusts the server", context do
      dial = dial_tls(context.secure, [])

      assert ScriptedServer.failed_handshake(context.secure) == :unknown_ca

      assert {:error, %TransportError{reason: {:tls_alert, {:unknown_ca, _text}}}} =
               Task.await(dial)
    end
  end
end
