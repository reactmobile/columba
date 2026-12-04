defmodule Columba.FCM.ServiceAccountTest do
  use ExUnit.Case, async: true

  alias Columba.FCM.ServiceAccount
  alias Columba.ScriptedServer
  alias Columba.TestPKI
  alias Columba.TokenEndpoint

  require Record

  @granted """
  {
    "access_token": "1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M",
    "scope": "https://www.googleapis.com/auth/firebase.messaging",
    "token_type": "Bearer",
    "expires_in": 3600
  }
  """

  @hrl "public_key/include/public_key.hrl"

  Record.defrecordp(
    :rsa_private_key,
    :RSAPrivateKey,
    Record.extract(:RSAPrivateKey, from_lib: @hrl)
  )

  Record.defrecordp(:rsa_public_key, :RSAPublicKey, Record.extract(:RSAPublicKey, from_lib: @hrl))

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
      "token_uri" => "https://oauth2.googleapis.com/token",
      "auth_provider_x509_cert_url" => "https://www.googleapis.com/oauth2/v1/certs",
      "client_x509_cert_url" =>
        "https://www.googleapis.com/robot/v1/metadata/x509/firebase-adminsdk-x1y2z%40myproject-b5ae1.iam.gserviceaccount.com"
    }

    %{key: key, account: account}
  end

  defp decode_segment(segment) do
    segment
    |> Base.url_decode64!(padding: false)
    |> JSON.decode!()
  end

  describe "validate/1" do
    test "accepts a service account key file", %{account: account} do
      assert ServiceAccount.validate(account) == :ok
    end

    test "accepts an http token URI", %{account: account} do
      local = %{account | "token_uri" => "http://localhost:8080/token"}

      assert ServiceAccount.validate(local) == :ok
    end

    for field <- ["client_email", "private_key", "token_uri"] do
      test "refuses an account without #{field}", %{account: account} do
        assert {:error, message} =
                 account
                 |> Map.delete(unquote(field))
                 |> ServiceAccount.validate()

        assert message =~ "client_email, private_key and token_uri"
      end
    end

    test "refuses a term that is no map" do
      assert {:error, message} = ServiceAccount.validate("service-account.json")
      assert message =~ "client_email, private_key and token_uri"
    end

    test "refuses a private key that is no RSA key and leaves it out of the message", context do
      ec = :public_key.generate_key({:namedCurve, :secp256r1})
      entry = :public_key.pem_entry_encode(:PrivateKeyInfo, ec)
      pem = :public_key.pem_encode([entry])

      assert {:error, message} =
               ServiceAccount.validate(%{context.account | "private_key" => pem})

      assert message =~ "RSA private key"
      refute message =~ "BEGIN PRIVATE KEY"
    end

    test "refuses a private key that is no PEM text", %{account: account} do
      assert {:error, message} = ServiceAccount.validate(%{account | "private_key" => "secret"})
      assert message =~ "RSA private key"
      refute message =~ "secret"
    end

    for token_uri <- [
          "oauth2.googleapis.com/token",
          "ftp://oauth2.googleapis.com/token",
          "https:///token",
          "https://oauth2.googleapis.com/to\r\nken",
          "https://oauth2.googleapis.com/to ken"
        ] do
      test "refuses the token URI #{inspect(token_uri)}", %{account: account} do
        assert {:error, message} =
                 ServiceAccount.validate(%{account | "token_uri" => unquote(token_uri)})

        assert message =~ "token_uri"
      end
    end
  end

  describe "assertion/2" do
    test "carries the documented header and claim set", %{account: account} do
      [header, claims, _signature] =
        account
        |> ServiceAccount.assertion(1_328_550_785)
        |> String.split(".")

      assert decode_segment(header) == %{
               "alg" => "RS256",
               "typ" => "JWT",
               "kid" => "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567"
             }

      assert decode_segment(claims) == %{
               "iss" => "firebase-adminsdk-x1y2z@myproject-b5ae1.iam.gserviceaccount.com",
               "scope" => "https://www.googleapis.com/auth/firebase.messaging",
               "aud" => "https://oauth2.googleapis.com/token",
               "iat" => 1_328_550_785,
               "exp" => 1_328_554_385
             }
    end

    test "is signed with the account's private key", %{account: account, key: key} do
      [header, claims, signature] =
        account
        |> ServiceAccount.assertion(1_328_550_785)
        |> String.split(".")

      rsa_private_key(modulus: modulus, publicExponent: exponent) = key
      public_key = rsa_public_key(modulus: modulus, publicExponent: exponent)
      signature = Base.url_decode64!(signature, padding: false)

      assert :public_key.verify(header <> "." <> claims, :sha256, signature, public_key)
    end
  end

  describe "token_request/2" do
    test "posts the assertion to the account's token URI as a form", %{account: account} do
      {uri, headers, body} = ServiceAccount.token_request(account, 1_328_550_785)
      assertion = ServiceAccount.assertion(account, 1_328_550_785)

      assert uri == URI.parse("https://oauth2.googleapis.com/token")
      assert headers == [{"content-type", "application/x-www-form-urlencoded"}]

      assert body ==
               "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=" <>
                 assertion
    end
  end

  describe "token_response/2" do
    test "reads the documented token response as a Bearer header and its lifetime" do
      assert ServiceAccount.token_response(200, @granted) ==
               {:ok, "Bearer 1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M", 3_600_000}
    end

    test "returns the status and body of a refusal" do
      body = ~s({"error":"invalid_grant","error_description":"Invalid JWT Signature."})

      assert ServiceAccount.token_response(400, body) ==
               {:error, {:token_endpoint, 400, body}}
    end

    test "names the fields of a 200 without a token" do
      assert ServiceAccount.token_response(200, "{}") ==
               {:error, {:token_endpoint, :ungranted, []}}

      assert ServiceAccount.token_response(200, ~s({"id_token":"eyJhbGciOiJSUzI1NiJ9"})) ==
               {:error, {:token_endpoint, :ungranted, ["id_token"]}}
    end

    test "names the fields of a 200 whose token it leaves ungranted, without their values" do
      body =
        ~s({"expires_in":"3600","access_token":"1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M"})

      assert ServiceAccount.token_response(200, body) ==
               {:error, {:token_endpoint, :ungranted, ["access_token", "expires_in"]}}
    end

    test "leaves out a 200 body that is no JSON object" do
      body = "access_token=1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M&expires_in=3600"

      assert ServiceAccount.token_response(200, body) ==
               {:error, {:token_endpoint, :ungranted, []}}

      assert ServiceAccount.token_response(200, "[1]") ==
               {:error, {:token_endpoint, :ungranted, []}}
    end
  end

  describe "fetch/2" do
    setup %{account: account} do
      listener = ScriptedServer.listen()
      token_uri = "http://localhost:#{listener.port}/token"

      %{listener: listener, local: %{account | "token_uri" => token_uri}}
    end

    test "posts a fresh assertion and returns the granted authorization", context do
      %{listener: listener, local: account} = context
      fetch = Task.async(fn -> ServiceAccount.fetch(account, protocols: [:http2]) end)
      peer = ScriptedServer.accept(listener)
      request = ScriptedServer.request(peer)

      assert {":method", "POST"} in request.headers
      assert {":path", "/token"} in request.headers
      assert {"content-type", "application/x-www-form-urlencoded"} in request.headers

      assert %{
               "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer",
               "assertion" => assertion
             } = URI.decode_query(request.body)

      [_header, claims, _signature] = String.split(assertion, ".")
      %{"aud" => audience, "iat" => issued_at} = decode_segment(claims)

      assert audience == account["token_uri"]
      assert_in_delta issued_at, System.os_time(:second), 5

      content_type = [{"content-type", "application/json; charset=UTF-8"}]
      :ok = ScriptedServer.respond(peer, request.stream, 200, content_type, @granted)

      assert Task.await(fetch) ==
               {:ok, "Bearer 1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M", 3_600_000}

      assert ScriptedServer.next?(peer, :closed, 1_000)
    end

    test "exchanges over TLS and HTTP/2 with the given socket options", %{account: account} do
      pki = TestPKI.generate()
      listener = ScriptedServer.listen(0, tls: pki.server)
      secure = %{account | "token_uri" => "https://localhost:#{listener.port}/token"}
      fetch = Task.async(fn -> ServiceAccount.fetch(secure, transport_opts: pki.client) end)
      peer = ScriptedServer.accept(listener)
      request = ScriptedServer.request(peer)

      assert %{protocol: "h2"} = ScriptedServer.tls(peer)
      assert {":path", "/token"} in request.headers

      :ok = ScriptedServer.respond(peer, request.stream, 200, [], @granted)

      assert Task.await(fetch) ==
               {:ok, "Bearer 1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M", 3_600_000}
    end

    test "exchanges over HTTP/1 with a cleartext endpoint by default", %{account: account} do
      endpoint = TokenEndpoint.listen()
      local = %{account | "token_uri" => TokenEndpoint.uri(endpoint)}
      fetch = Task.async(fn -> ServiceAccount.fetch(local) end)
      request = TokenEndpoint.serve(endpoint, 200, @granted)

      assert String.starts_with?(request, "POST /token HTTP/1.1\r\n")
      assert request =~ "content-type: application/x-www-form-urlencoded\r\n"

      assert request =~
               "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion="

      assert Task.await(fetch) ==
               {:ok, "Bearer 1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M", 3_600_000}
    end

    test "returns the token endpoint's refusal", %{listener: listener, local: account} do
      fetch = Task.async(fn -> ServiceAccount.fetch(account, protocols: [:http2]) end)
      peer = ScriptedServer.accept(listener)
      request = ScriptedServer.request(peer)
      body = ~s({"error":"invalid_grant","error_description":"Invalid JWT Signature."})
      :ok = ScriptedServer.respond(peer, request.stream, 400, [], body)

      assert Task.await(fetch) == {:error, {:token_endpoint, 400, body}}
      assert ScriptedServer.next?(peer, :closed, 1_000)
    end

    test "returns the cause when the token endpoint refuses the connection", context do
      %{listener: listener, local: account} = context
      :ok = :gen_tcp.close(listener.socket)

      assert ServiceAccount.fetch(account, protocols: [:http2]) ==
               {:error, {:token_endpoint, :econnrefused}}
    end

    test "names a socket option :ssl refuses and leaves its value out", %{account: account} do
      pki = TestPKI.generate()
      listener = ScriptedServer.listen(0, tls: pki.server)
      secure = %{account | "token_uri" => "https://localhost:#{listener.port}/token"}
      pem = :public_key.pem_encode([{:PrivateKeyInfo, "a private key", :not_encrypted}])
      transport_opts = Keyword.put(pki.client, :key, pem)

      assert ServiceAccount.fetch(secure, transport_opts: transport_opts) ==
               {:error, {:token_endpoint, {:options, :key}}}
    end

    test "names a crash inside :ssl and leaves out the key it crashed on", %{account: account} do
      pki = TestPKI.generate()
      listener = ScriptedServer.listen(0, tls: pki.server)
      secure = %{account | "token_uri" => "https://localhost:#{listener.port}/token"}
      {:ECPrivateKey, der} = pki.client[:key]
      transport_opts = Keyword.put(pki.client, :key, {:RSAPrivateKey, der})

      assert {:error, {:token_endpoint, {:exit, names}}} =
               ServiceAccount.fetch(secure, transport_opts: transport_opts)

      assert {{:badmatch, {module, function, arity}}, {:gen_statem, :call, 3}} = names
      assert is_atom(module) and is_atom(function) and is_integer(arity)
    end

    test "returns a timeout and closes when no response arrives in time", context do
      %{listener: listener, local: account} = context

      fetch =
        Task.async(fn -> ServiceAccount.fetch(account, protocols: [:http2], timeout: 150) end)

      peer = ScriptedServer.accept(listener)
      _unanswered = ScriptedServer.request(peer)

      assert Task.await(fetch) == {:error, {:token_endpoint, :timeout}}
      assert ScriptedServer.next?(peer, :closed, 1_000)
    end

    test "returns the cause when the connection closes before the response", context do
      %{listener: listener, local: account} = context
      fetch = Task.async(fn -> ServiceAccount.fetch(account, protocols: [:http2]) end)
      peer = ScriptedServer.accept(listener)
      _unanswered = ScriptedServer.request(peer)
      :ok = ScriptedServer.close(peer)

      assert Task.await(fetch) == {:error, {:token_endpoint, :closed}}
    end
  end
end
