defmodule Columba.APNS.PoolTest do
  use ExUnit.Case, async: true

  alias Columba.APNS
  alias Columba.APNS.Notification
  alias Columba.Receipt
  alias Columba.ScriptedServer
  alias Columba.TestPKI

  require Record

  Record.defrecordp(
    :ec_private_key,
    :ECPrivateKey,
    Record.extract(:ECPrivateKey, from_lib: "public_key/include/public_key.hrl")
  )

  @device_token "00fc13adff785122b4ad28809a3420982341241421348097878e577c991de8f0"

  setup_all do
    key = :public_key.generate_key({:namedCurve, :secp256r1})
    entry = :public_key.pem_entry_encode(:PrivateKeyInfo, key)
    pem = :public_key.pem_encode([entry])

    %{key: key, pem: pem}
  end

  setup context do
    name = Module.concat(context.module, context.test)
    token = {:token, key: context.pem, key_id: "ABC123DEFG", team_id: "DEF123GHIJ"}

    %{name: name, opts: [name: name, authentication: token]}
  end

  defp pool_config(opts) do
    %{start: {Columba.Pool, :start_link, [config]}} = APNS.child_spec(opts)

    config
  end

  defp misshapen(:map, name, token), do: %{name: name, authentication: token}
  defp misshapen(:named_by_string, name, token), do: [{:name, name}, {"authentication", token}]
  defp misshapen(:triple, name, token), do: [{:name, name}, {:authentication, token, :extra}]
  defp misshapen(:improper, name, token), do: [{:name, name}, {:authentication, token} | :oops]
  defp misshapen(:absent, _name, _token), do: nil

  defp malformed(:improper, der), do: [der | der]
  defp malformed(:mixed, der), do: [der, :oops]
  defp malformed(:empty, _der), do: []
  defp malformed(:tagged, der), do: {:Certificate, der}

  defp decode_segment(segment) do
    segment
    |> Base.url_decode64!(padding: false)
    |> JSON.decode!()
  end

  describe "start_link/1 with token authentication" do
    test "serves pushes that carry a signed provider token", context do
      %{name: name, opts: opts, key: key} = context
      listener = ScriptedServer.listen()
      endpoint = {:http, "localhost", listener.port}
      start_supervised!({APNS, opts ++ [endpoint: endpoint, pool_size: 1]})
      peer = ScriptedServer.accept(listener)

      notification =
        @device_token
        |> Notification.new("com.example.MyApp")
        |> Notification.put_aps("alert", "Hello")

      push = Task.async(fn -> Columba.push(name, notification) end)
      request = ScriptedServer.request(peer)
      {"authorization", "bearer " <> token} = List.keyfind(request.headers, "authorization", 0)
      [header, claims, signature] = String.split(token, ".")

      assert decode_segment(header) == %{"alg" => "ES256", "kid" => "ABC123DEFG"}
      assert %{"iss" => "DEF123GHIJ", "iat" => issued_at} = decode_segment(claims)
      assert_in_delta issued_at, System.os_time(:second), 5

      <<r::unsigned-big-256, s::unsigned-big-256>> = Base.url_decode64!(signature, padding: false)
      der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
      ec_private_key(parameters: parameters, publicKey: point) = key

      assert :public_key.verify(
               header <> "." <> claims,
               :sha256,
               der,
               {{:ECPoint, point}, parameters}
             )

      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")

      assert Task.await(push) == {:ok, %Receipt{id: "id-1"}}
    end
  end

  describe "start_link/1 with certificate authentication" do
    test "presents the certificate and sends no authorization header", %{name: name} do
      pki = TestPKI.generate()
      listener = ScriptedServer.listen(0, tls: pki.server)
      certificate = {:certificate, cert: pki.client[:cert], key: pki.client[:key]}

      start_supervised!(
        {APNS,
         name: name,
         endpoint: {:https, "localhost", listener.port},
         pool_size: 1,
         authentication: certificate,
         transport_opts: [cacerts: pki.client[:cacerts]]}
      )

      peer = ScriptedServer.accept(listener)

      notification =
        @device_token
        |> Notification.new("com.example.MyApp")
        |> Notification.put_aps("alert", "Hello")

      push = Task.async(fn -> Columba.push(name, notification) end)
      request = ScriptedServer.request(peer)

      refute List.keymember?(request.headers, "authorization", 0)
      assert {"apns-topic", "com.example.MyApp"} in request.headers
      assert ScriptedServer.tls(peer) == %{protocol: "h2", certificate: pki.client[:cert]}

      :ok = ScriptedServer.respond(peer, request.stream, 200, [{"apns-id", "id-1"}], "")

      assert Task.await(push) == {:ok, %Receipt{id: "id-1"}}
    end
  end

  describe "child_spec/1" do
    test "certificate authentication adds its options to the socket's", %{name: name} do
      certificate =
        {:certificate, certfile: "/run/secrets/apns.pem", keyfile: "/run/secrets/apns.key"}

      config = pool_config(name: name, authentication: certificate)

      assert config.authorization == nil

      assert config.connection.transport_opts.() == [
               nodelay: true,
               certfile: "/run/secrets/apns.pem",
               keyfile: "/run/secrets/apns.key"
             ]
    end

    test "keeps the signing key out of the spec's printed form", %{opts: opts} do
      shown =
        opts
        |> APNS.child_spec()
        |> inspect(limit: :infinity, printable_limit: :infinity)

      refute shown =~ "PRIVATE KEY"
      refute shown =~ "ECPrivateKey"
    end

    test "keeps socket option values out of the spec's printed form", %{name: name} do
      certificate =
        {:certificate,
         certfile: "/run/secrets/apns.pem",
         keyfile: "/run/secrets/apns.key",
         password: "key-file-password"}

      shown =
        [name: name, authentication: certificate]
        |> APNS.child_spec()
        |> inspect(limit: :infinity, printable_limit: :infinity)

      refute shown =~ "key-file-password"
    end

    test "refuses certificate authentication without a certificate", %{name: name} do
      key = {:ECPrivateKey, <<48, 119, 2, 1, 1>>}

      error =
        assert_raise ArgumentError, ~r/:cert, :certfile or :certs_keys/, fn ->
          APNS.child_spec(name: name, authentication: {:certificate, key: key})
        end

      refute Exception.message(error) =~ "ECPrivateKey"
    end

    test "refuses PEM text under :cert and names :certfile for it", %{name: name} do
      certificate = :public_key.pem_encode([{:Certificate, "certificate bytes", :not_encrypted}])
      authentication = {:certificate, cert: certificate, keyfile: "key.pem"}

      error =
        assert_raise ArgumentError, ~r/:authentication option.*:cert to be DER.*:certfile/, fn ->
          APNS.child_spec(name: name, authentication: authentication)
        end

      refute Exception.message(error) =~ "BEGIN CERTIFICATE"
    end

    test "refuses PEM text among a list under :cert", %{name: name} do
      certificate = :public_key.pem_encode([{:Certificate, "certificate bytes", :not_encrypted}])
      authentication = {:certificate, cert: [<<48, 3, 1, 1, 0>>, certificate], keyfile: "key.pem"}

      assert_raise ArgumentError, ~r/:cert to be DER/, fn ->
        APNS.child_spec(name: name, authentication: authentication)
      end
    end

    for {label, shape} <- [
          {"an improper list", :improper},
          {"a list with a term that is no binary", :mixed},
          {"an empty list", :empty},
          {"a tuple", :tagged}
        ] do
      test "refuses #{label} under :cert", %{name: name} do
        pki = TestPKI.generate()
        cert = malformed(unquote(shape), pki.client[:cert])
        ssl_options = [cert: cert, key: pki.client[:key]]

        {message, _shown} = refusal(name: name, authentication: {:certificate, ssl_options})

        assert message ==
                 "invalid value for :authentication option: " <>
                   "expected :cert to be one DER certificate or a list of them"
      end
    end

    test "refuses a binary under :key and keeps it out of the message", context do
      %{name: name, pem: pem} = context
      authentication = {:certificate, certfile: "cert.pem", key: pem}

      error =
        assert_raise ArgumentError, ~r/:authentication option.*:key.*:keyfile/, fn ->
          APNS.child_spec(name: name, authentication: authentication)
        end

      refute Exception.message(error) =~ "BEGIN PRIVATE KEY"
      refute inspect(error) =~ "BEGIN PRIVATE KEY"
    end

    test "refuses a key whose DER is of another type", %{name: name} do
      pki = TestPKI.generate()
      {:ECPrivateKey, der} = pki.client[:key]
      authentication = {:certificate, cert: pki.client[:cert], key: {:PrivateKeyInfo, der}}

      error =
        assert_raise ArgumentError, fn ->
          APNS.child_spec(name: name, authentication: authentication)
        end

      assert Exception.message(error) ==
               "invalid value for :authentication option: " <>
                 "expected the DER under :key to decode as its type"
    end

    test "refuses a key of another type among :certs_keys", %{name: name} do
      pki = TestPKI.generate()
      {:ECPrivateKey, der} = pki.client[:key]
      pair = %{cert: pki.client[:cert], key: {:RSAPrivateKey, der}}

      error =
        assert_raise ArgumentError, fn ->
          APNS.child_spec(name: name, authentication: {:certificate, certs_keys: [pair]})
        end

      assert Exception.message(error) ==
               "invalid value for :authentication option: " <>
                 "expected the DER under :key to decode as its type"
    end

    test "accepts a key whose DER decodes as its type", %{name: name} do
      pki = TestPKI.generate()
      pair = %{cert: pki.client[:cert], key: pki.client[:key]}
      inline = {:certificate, cert: pki.client[:cert], key: pki.client[:key]}
      paired = {:certificate, certs_keys: [pair, %{certfile: "cert.pem", keyfile: "key.pem"}]}

      assert %{id: {Columba.Pool, ^name}} = APNS.child_spec(name: name, authentication: inline)
      assert %{id: {Columba.Pool, ^name}} = APNS.child_spec(name: name, authentication: paired)
    end

    test "is a supervisor identified by the pool name", %{name: name, opts: opts} do
      assert %{id: {Columba.Pool, ^name}, type: :supervisor} = APNS.child_spec(opts)
    end

    test "dials the production host by default", %{opts: opts} do
      assert pool_config(opts).connection.endpoint == {:https, "api.push.apple.com", 443}
    end

    test "dials the sandbox host for the development environment", %{opts: opts} do
      config =
        opts
        |> Keyword.put(:environment, :development)
        |> pool_config()

      assert config.connection.endpoint == {:https, "api.sandbox.push.apple.com", 443}
    end

    test "endpoint replaces the environment's host", %{opts: opts} do
      config =
        opts
        |> Keyword.put(:endpoint, {:https, "api.push.apple.com", 2197})
        |> pool_config()

      assert config.connection.endpoint == {:https, "api.push.apple.com", 2197}
    end

    test "applies the documented defaults", %{name: name, opts: opts} do
      config = pool_config(opts)

      assert %{name: ^name, service: APNS, service_config: %{}, size: 2} = config
      assert %{source_timeout: 10_000} = config.authorization

      {socket, tuning} = Map.pop!(config.connection, :transport_opts)

      assert socket.() == [nodelay: true]

      assert tuning == %{
               endpoint: {:https, "api.push.apple.com", 443},
               connect_timeout: 10_000,
               backoff_min: 500,
               backoff_max: 30_000,
               drain_timeout: 30_000,
               ping_timeout: 5_000,
               ping_interval: 60_000,
               validate_after: 10_000,
               max_consecutive_timeouts: 3,
               send_timeout: 5_000
             }
    end

    test "passes tuning options to the pool and its connections", %{opts: opts} do
      tuned = [
        pool_size: 6,
        source_timeout: 2_000,
        connect_timeout: 3_000,
        backoff_min: 100,
        backoff_max: 5_000,
        drain_timeout: 4_000,
        ping_timeout: 1_500,
        ping_interval: :infinity,
        validate_after: 2_500,
        max_consecutive_timeouts: 5,
        send_timeout: 1_200,
        transport_opts: [nodelay: false, cacertfile: "/etc/ssl/certs/ca-certificates.crt"]
      ]

      config = pool_config(opts ++ tuned)

      assert config.size == 6
      assert config.authorization.source_timeout == 2_000

      assert %{
               connect_timeout: 3_000,
               backoff_min: 100,
               backoff_max: 5_000,
               drain_timeout: 4_000,
               ping_timeout: 1_500,
               ping_interval: :infinity,
               validate_after: 2_500,
               max_consecutive_timeouts: 5,
               send_timeout: 1_200
             } = config.connection

      socket = config.connection.transport_opts.()

      assert Keyword.fetch!(socket, :nodelay) == false
      assert Keyword.fetch!(socket, :cacertfile) == "/etc/ssl/certs/ca-certificates.crt"
    end

    for option <- [
          :source_timeout,
          :connect_timeout,
          :send_timeout,
          :backoff_min,
          :backoff_max,
          :drain_timeout,
          :ping_timeout,
          :ping_interval,
          :validate_after
        ] do
      test "refuses a #{option} longer than receive waits", %{opts: opts} do
        tuned = Keyword.put(opts, unquote(option), 4_294_967_296)

        assert_raise NimbleOptions.ValidationError,
                     ~r/invalid value for :#{unquote(option)} option/,
                     fn -> APNS.child_spec(tuned) end
      end
    end

    for option <- [
          :source_timeout,
          :connect_timeout,
          :send_timeout,
          :backoff_min,
          :backoff_max,
          :drain_timeout,
          :ping_timeout,
          :ping_interval
        ] do
      test "refuses a #{option} of 0", %{opts: opts} do
        tuned = Keyword.put(opts, unquote(option), 0)

        assert_raise NimbleOptions.ValidationError,
                     ~r/invalid value for :#{unquote(option)} option: expected .*from 1 to/,
                     fn -> APNS.child_spec(tuned) end
      end
    end

    test "takes a validate_after of 0", %{opts: opts} do
      config =
        opts
        |> Keyword.put(:validate_after, 0)
        |> pool_config()

      assert config.connection.validate_after == 0
    end

    test "the source signs a provider token with a fifty minute lifetime", %{opts: opts} do
      assert {:ok, "bearer " <> token, 3_000_000} = pool_config(opts).authorization.source.()
      assert [_header, _claims, _signature] = String.split(token, ".")
    end

    test "refuses options without a name", %{opts: opts} do
      assert_raise NimbleOptions.ValidationError, ~r/required :name option not found/, fn ->
        opts
        |> Keyword.delete(:name)
        |> APNS.child_spec()
      end
    end

    test "refuses options without authentication", %{name: name} do
      assert_raise NimbleOptions.ValidationError, ~r/required :authentication/, fn ->
        APNS.child_spec(name: name)
      end
    end

    test "refuses an unknown option", %{opts: opts} do
      assert_raise NimbleOptions.ValidationError, ~r/unknown options \[:pool_sise\]/, fn ->
        opts
        |> Keyword.put(:pool_sise, 3)
        |> APNS.child_spec()
      end
    end

    test "refuses a malformed endpoint", %{opts: opts} do
      assert_raise NimbleOptions.ValidationError, ~r/:endpoint/, fn ->
        opts
        |> Keyword.put(:endpoint, "api.push.apple.com")
        |> APNS.child_spec()
      end
    end

    test "refuses a key that is no P-256 private key and keeps it out of the message", context do
      %{name: name} = context
      rsa = :public_key.generate_key({:rsa, 2048, 65_537})
      entry = :public_key.pem_entry_encode(:PrivateKeyInfo, rsa)
      pem = :public_key.pem_encode([entry])
      token = {:token, key: pem, key_id: "ABC123DEFG", team_id: "DEF123GHIJ"}

      error =
        assert_raise ArgumentError, ~r/:authentication option.*P-256/, fn ->
          APNS.child_spec(name: name, authentication: token)
        end

      refute Exception.message(error) =~ "BEGIN PRIVATE KEY"
      refute inspect(error) =~ "BEGIN PRIVATE KEY"
    end

    test "refuses a key cut off before its END line and keeps its text out", context do
      %{name: name, pem: pem} = context
      [cut, _end_line] = String.split(pem, "-----END", parts: 2)
      [_begin_line, first_line | _lines] = String.split(cut, "\n")
      token = {:token, key: cut, key_id: "ABC123DEFG", team_id: "DEF123GHIJ"}

      {message, shown} = refusal(name: name, authentication: token)

      assert message ==
               "invalid value for :authentication option: " <>
                 "expected :key to be the PEM text of an unencrypted P-256 private key"

      refute shown =~ first_line
    end

    test "refuses token authentication without a key ID or team ID", context do
      %{name: name, pem: pem} = context

      assert_raise ArgumentError, ~r/:key_id and :team_id/, fn ->
        APNS.child_spec(name: name, authentication: {:token, key: pem, key_id: "ABC123DEFG"})
      end
    end

    test "refuses an authentication of another shape and keeps it out of the message", context do
      %{name: name, pem: pem} = context

      error =
        assert_raise ArgumentError, ~r/expected \{:token, keyword\}/, fn ->
          APNS.child_spec(name: name, authentication: {:token, pem})
        end

      refute Exception.message(error) =~ "BEGIN PRIVATE KEY"
      refute inspect(error) =~ "BEGIN PRIVATE KEY"
    end

    defp refusal(opts) do
      APNS.child_spec(opts)

      flunk("expected the options to be refused")
    rescue
      error in ArgumentError ->
        shown = inspect({error, __STACKTRACE__}, limit: :infinity, printable_limit: :infinity)

        {Exception.message(error), shown}
    end

    for {label, tail} <- [{"a stray term", [:oops]}, {"an improper tail", :oops}] do
      test "refuses certificate options with #{label} and keeps the key out", %{name: name} do
        pki = TestPKI.generate()
        ssl_options = [{:cert, pki.client[:cert]}, {:key, pki.client[:key]} | unquote(tail)]

        {message, shown} = refusal(name: name, authentication: {:certificate, ssl_options})

        assert message ==
                 "invalid value for :authentication option: " <>
                   "expected {:token, keyword} or {:certificate, keyword}"

        refute shown =~ "ECPrivateKey"
      end

      test "refuses token fields with #{label} and keeps the key out", context do
        %{name: name, pem: pem} = context
        fields = [{:key, pem}, {:key_id, "ABC123DEFG"}, {:team_id, "DEF123GHIJ"} | unquote(tail)]

        {message, shown} = refusal(name: name, authentication: {:token, fields})

        assert message ==
                 "invalid value for :authentication option: " <>
                   "expected {:token, keyword} or {:certificate, keyword}"

        refute shown =~ "PRIVATE KEY"
      end
    end

    for {label, transport_opts} <- [
          {"with a string key", [{"password", "key-marker"}]},
          {"with a stray term", [{:password, "key-marker"}, :inet6]},
          {"with an improper tail", [{:password, "key-marker"} | :inet6]},
          {"given as a map", %{password: "key-marker"}}
        ] do
      test "refuses transport_opts #{label} and keeps them out", %{opts: opts} do
        tuned = Keyword.put(opts, :transport_opts, unquote(Macro.escape(transport_opts)))

        {message, shown} = refusal(tuned)

        assert message == "invalid value for :transport_opts option: expected a keyword list"
        refute shown =~ "key-marker"
      end
    end

    test "refuses a transport_opts key whose DER is of another type", %{opts: opts} do
      pki = TestPKI.generate()
      {:ECPrivateKey, der} = pki.client[:key]
      transport_opts = [cert: pki.client[:cert], key: {:RSAPrivateKey, der}]
      tuned = Keyword.put(opts, :transport_opts, transport_opts)

      {message, shown} = refusal(tuned)

      assert message ==
               "invalid value for :transport_opts option: " <>
                 "expected the DER under :key to decode as its type"

      refute shown =~ "RSAPrivateKey"
    end

    test "takes a transport_opts key whose DER decodes as its type", %{opts: opts} do
      pki = TestPKI.generate()
      tuned = Keyword.put(opts, :transport_opts, pki.client)
      socket = pool_config(tuned).connection.transport_opts.()

      assert Keyword.fetch!(socket, :key) == pki.client[:key]
    end

    for {label, shape} <- [
          {"given as a map", :map},
          {"with a string for an option name", :named_by_string},
          {"with a three-element entry", :triple},
          {"with an improper tail", :improper},
          {"given as nil", :absent}
        ] do
      test "refuses options #{label} and keeps the key out", context do
        %{name: name, pem: pem} = context
        token = {:token, key: pem, key_id: "ABC123DEFG", team_id: "DEF123GHIJ"}
        opts = misshapen(unquote(shape), name, token)

        {message, shown} = refusal(opts)

        assert message == "expected the options to be a keyword list"
        refute shown =~ "PRIVATE KEY"
      end
    end

    test "refuses token fields with an improper tail after the key alone", context do
      %{name: name, pem: pem} = context

      {message, shown} = refusal(name: name, authentication: {:token, [{:key, pem} | :oops]})

      assert message ==
               "invalid value for :authentication option: " <>
                 "expected {:token, keyword} or {:certificate, keyword}"

      refute shown =~ "PRIVATE KEY"
    end
  end
end
