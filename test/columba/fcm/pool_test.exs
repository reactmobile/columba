defmodule Columba.FCM.PoolTest do
  use ExUnit.Case, async: true

  alias Columba.FCM
  alias Columba.FCM.Notification
  alias Columba.Receipt
  alias Columba.ScriptedServer
  alias Columba.TestPKI
  alias Columba.TokenEndpoint

  @fcm_name "projects/myproject-b5ae1/messages/0:1500415314455276%31bd1c9631bd1c96"

  @granted """
  {
    "access_token": "1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M",
    "scope": "https://www.googleapis.com/auth/firebase.messaging",
    "token_type": "Bearer",
    "expires_in": 3600
  }
  """

  setup_all do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    entry = :public_key.pem_entry_encode(:PrivateKeyInfo, key)
    pem = :public_key.pem_encode([entry])

    account = %{
      "type" => "service_account",
      "project_id" => "myproject-b5ae1",
      "private_key_id" => "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567",
      "private_key" => pem,
      "client_email" => "firebase-adminsdk-x1y2z@myproject-b5ae1.iam.gserviceaccount.com",
      "client_id" => "123456789012345678901",
      "auth_uri" => "https://accounts.google.com/o/oauth2/auth",
      "token_uri" => "https://oauth2.googleapis.com/token"
    }

    %{account: account}
  end

  setup context do
    name = Module.concat(context.module, context.test)

    %{name: name, opts: [name: name, authentication: {:service_account, context.account}]}
  end

  defp pool_config(opts) do
    %{start: {Columba.Pool, :start_link, [config]}} = FCM.child_spec(opts)

    config
  end

  defp refusal(opts) do
    FCM.child_spec(opts)

    flunk("expected the options to be refused")
  rescue
    error in ArgumentError ->
      shown = inspect({error, __STACKTRACE__}, limit: :infinity, printable_limit: :infinity)

      {Exception.message(error), shown}
  end

  defp notification do
    Notification.new({:token, "bk3RNwTe3H0:CI2k_HHwgIpoDKCIZvvDMExUdFQ3P1"}, %{
      "notification" => %{
        "title" => "FCM Message",
        "body" => "This is an FCM notification message!"
      }
    })
  end

  defp served(name, listener, authentication) do
    endpoint = {:http, "localhost", listener.port}

    start_supervised!(
      {FCM, name: name, endpoint: endpoint, pool_size: 1, authentication: authentication}
    )
  end

  describe "start_link/1 with a service account" do
    test "serves pushes that carry the granted access token", context do
      %{name: name, account: account} = context
      token_endpoint = TokenEndpoint.listen()
      listener = ScriptedServer.listen()
      local = %{account | "token_uri" => TokenEndpoint.uri(token_endpoint)}
      served(name, listener, {:service_account, local})

      exchange = TokenEndpoint.serve(token_endpoint, 200, @granted)

      assert String.starts_with?(exchange, "POST /token HTTP/1.1\r\n")

      peer = ScriptedServer.accept(listener)
      push = Task.async(fn -> Columba.push(name, notification()) end)
      request = ScriptedServer.request(peer)

      assert {":path", "/v1/projects/myproject-b5ae1/messages:send"} in request.headers

      assert {"authorization", "Bearer 1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M"} in request.headers

      :ok = ScriptedServer.respond(peer, request.stream, 200, [], ~s({"name":"#{@fcm_name}"}))

      assert Task.await(push) == {:ok, %Receipt{id: @fcm_name}}
    end

    test "uses the pool's transport_opts for a TLS token endpoint", context do
      %{name: name, account: account} = context
      pki = TestPKI.generate()
      token_endpoint = ScriptedServer.listen(0, tls: pki.server)
      listener = ScriptedServer.listen(0, tls: pki.server)
      secure = %{account | "token_uri" => "https://localhost:#{token_endpoint.port}/token"}

      start_supervised!(
        {FCM,
         name: name,
         endpoint: {:https, "localhost", listener.port},
         pool_size: 1,
         transport_opts: pki.client,
         authentication: {:service_account, secure}}
      )

      exchange = ScriptedServer.accept(token_endpoint)
      grant = ScriptedServer.request(exchange)
      :ok = ScriptedServer.respond(exchange, grant.stream, 200, [], @granted)

      peer = ScriptedServer.accept(listener)
      push = Task.async(fn -> Columba.push(name, notification()) end)
      request = ScriptedServer.request(peer)

      assert {"authorization", "Bearer 1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M"} in request.headers

      :ok = ScriptedServer.respond(peer, request.stream, 200, [], ~s({"name":"#{@fcm_name}"}))

      assert Task.await(push) == {:ok, %Receipt{id: @fcm_name}}
    end

    test "asks the token endpoint again after a refusal", %{name: name, account: account} do
      token_endpoint = TokenEndpoint.listen()
      listener = ScriptedServer.listen()
      local = %{account | "token_uri" => TokenEndpoint.uri(token_endpoint)}
      served(name, listener, {:service_account, local})
      refusal = ~s({"error":"invalid_grant","error_description":"Invalid JWT Signature."})

      _refused = TokenEndpoint.serve(token_endpoint, 400, refusal)
      _granted = TokenEndpoint.serve(token_endpoint, 200, @granted, 5_000)

      peer = ScriptedServer.accept(listener)
      push = Task.async(fn -> Columba.push(name, notification()) end)
      request = ScriptedServer.request(peer)

      assert {"authorization", "Bearer 1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M"} in request.headers

      :ok = ScriptedServer.respond(peer, request.stream, 200, [], ~s({"name":"#{@fcm_name}"}))

      assert Task.await(push) == {:ok, %Receipt{id: @fcm_name}}
    end
  end

  describe "start_link/1 with a source" do
    test "serves pushes that carry the source's authorization", %{name: name} do
      listener = ScriptedServer.listen()
      source = fn -> {:ok, "Bearer ya29.ElqKBGN2Ri_Uz", 3_600_000} end
      endpoint = {:http, "localhost", listener.port}

      start_supervised!(
        {FCM,
         name: name,
         project: "myproject-b5ae1",
         endpoint: endpoint,
         pool_size: 1,
         authentication: {:source, source}}
      )

      peer = ScriptedServer.accept(listener)
      push = Task.async(fn -> Columba.push(name, notification()) end)
      request = ScriptedServer.request(peer)

      assert {":path", "/v1/projects/myproject-b5ae1/messages:send"} in request.headers
      assert {"authorization", "Bearer ya29.ElqKBGN2Ri_Uz"} in request.headers

      :ok = ScriptedServer.respond(peer, request.stream, 200, [], ~s({"name":"#{@fcm_name}"}))

      assert Task.await(push) == {:ok, %Receipt{id: @fcm_name}}
    end
  end

  describe "child_spec/1" do
    test "is a supervisor identified by the pool name", %{name: name, opts: opts} do
      assert %{id: {Columba.Pool, ^name}, type: :supervisor} = FCM.child_spec(opts)
    end

    test "defaults the endpoint to fcm.googleapis.com", %{opts: opts} do
      assert pool_config(opts).connection.endpoint == {:https, "fcm.googleapis.com", 443}
    end

    test "takes the project from the service account", %{opts: opts} do
      config = pool_config(opts)

      assert %{service: FCM, service_config: %{project: "myproject-b5ae1"}} = config
    end

    test "project replaces the service account's project", %{opts: opts} do
      config =
        opts
        |> Keyword.put(:project, "another-project")
        |> pool_config()

      assert config.service_config == %{project: "another-project"}
    end

    test "reads a service account given as JSON text", %{name: name, account: account} do
      json = JSON.encode!(account)
      config = pool_config(name: name, authentication: {:service_account, json})

      assert config.service_config == %{project: "myproject-b5ae1"}
      assert is_function(config.authorization.source, 0)
    end

    test "keeps the service account out of the spec's printed form", %{opts: opts} do
      shown =
        opts
        |> FCM.child_spec()
        |> inspect(limit: :infinity, printable_limit: :infinity)

      refute shown =~ "PRIVATE KEY"
      refute shown =~ "RSAPrivateKey"
      refute shown =~ "firebase-adminsdk"
    end

    test "applies the shared defaults", %{opts: opts} do
      config = pool_config(opts)

      assert config.size == 2
      assert config.authorization.source_timeout == 10_000
      assert %{ping_interval: 60_000, validate_after: 10_000} = config.connection
      assert config.connection.transport_opts.() == [nodelay: true]
    end

    test "refuses a source without a project", %{name: name} do
      source = fn -> {:ok, "Bearer ya29.ElqKBGN2Ri_Uz", 3_600_000} end

      assert_raise ArgumentError, ~r/:project/, fn ->
        FCM.child_spec(name: name, authentication: {:source, source})
      end
    end

    test "refuses a service account without a project when none is given", context do
      %{name: name, account: account} = context
      unnamed = Map.delete(account, "project_id")

      assert_raise ArgumentError, ~r/:project/, fn ->
        FCM.child_spec(name: name, authentication: {:service_account, unnamed})
      end
    end

    test "refuses an incomplete service account and keeps it out of the message", context do
      %{name: name, account: account} = context
      incomplete = Map.delete(account, "client_email")

      error =
        assert_raise ArgumentError, ~r/:authentication option.*client_email/, fn ->
          FCM.child_spec(name: name, authentication: {:service_account, incomplete})
        end

      refute Exception.message(error) =~ "BEGIN PRIVATE KEY"
    end

    test "refuses a private key cut off before its END line and keeps its text out", context do
      %{name: name, account: account} = context
      [cut, _end_line] = String.split(account["private_key"], "-----END", parts: 2)
      [_begin_line, first_line | _lines] = String.split(cut, "\n")
      cut_off = Map.put(account, "private_key", cut)

      {message, shown} = refusal(name: name, authentication: {:service_account, cut_off})

      assert message ==
               "invalid value for :authentication option: " <>
                 "expected private_key to be the PEM text of an unencrypted RSA private key"

      refute shown =~ first_line
    end

    test "refuses options given as a map and keeps the account out", context do
      %{name: name, account: account} = context

      {message, shown} = refusal(%{name: name, authentication: {:service_account, account}})

      assert message == "expected the options to be a keyword list"
      refute shown =~ "PRIVATE KEY"
    end

    test "refuses a service account string that is not a JSON object", %{name: name} do
      assert_raise ArgumentError, ~r/JSON object/, fn ->
        FCM.child_spec(name: name, authentication: {:service_account, "[]"})
      end

      assert_raise ArgumentError, ~r/JSON object/, fn ->
        FCM.child_spec(name: name, authentication: {:service_account, "service-account.json"})
      end
    end

    test "refuses a source with non-zero arity", %{name: name} do
      assert_raise ArgumentError, ~r/\{:service_account, account\} or \{:source, fun\}/, fn ->
        FCM.child_spec(
          name: name,
          project: "myproject-b5ae1",
          authentication: {:source, fn _unused -> :error end}
        )
      end
    end

    test "refuses options without authentication", %{name: name} do
      assert_raise NimbleOptions.ValidationError, ~r/required :authentication/, fn ->
        FCM.child_spec(name: name, project: "myproject-b5ae1")
      end
    end

    test "refuses transport_opts that are not a keyword list and keeps them out", %{opts: opts} do
      tuned = Keyword.put(opts, :transport_opts, [{"password", "key-marker"}])

      error = assert_raise ArgumentError, fn -> FCM.child_spec(tuned) end

      assert Exception.message(error) ==
               "invalid value for :transport_opts option: expected a keyword list"

      refute inspect(error) =~ "key-marker"
    end

    test "refuses a transport_opts key whose DER does not match its type", %{opts: opts} do
      pki = TestPKI.generate()
      {:ECPrivateKey, der} = pki.client[:key]
      tuned = Keyword.put(opts, :transport_opts, key: {:PrivateKeyInfo, der})

      error = assert_raise ArgumentError, fn -> FCM.child_spec(tuned) end

      assert Exception.message(error) ==
               "invalid value for :transport_opts option: " <>
                 "expected the DER under :key to decode as its type"
    end
  end
end
