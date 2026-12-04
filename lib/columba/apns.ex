defmodule Columba.APNS do
  @moduledoc """
  The Apple Push Notification service.

  A pool starts from `child_spec/1` or `start_link/1` and carries
  `Columba.APNS.Notification` structs for `Columba.push/3`.

      {Columba.APNS,
       name: MyApp.APNS,
       environment: :production,
       authentication: {:token, key: p8, key_id: "ABC123DEFG", team_id: "DEF123GHIJ"}}

  With `:token` authentication the pool signs an ES256 provider token and
  sends it in the `authorization` header of every request. A token lasts 50
  minutes and is replaced after 41 minutes 40 seconds.

  With `:certificate` authentication every connection presents a TLS client
  certificate, and requests carry no `authorization` header.

  A 5XX verdict carries a `retry_after_ms` of 15 minutes.
  """

  @behaviour Columba.Service

  alias Columba.APNS.Notification
  alias Columba.APNS.ProviderToken
  alias Columba.Dial
  alias Columba.Error
  alias Columba.FieldValue
  alias Columba.JWS
  alias Columba.Options
  alias Columba.Pool
  alias Columba.Receipt
  alias Columba.Service

  @server_error_retry_ms :timer.minutes(15)

  # APNs rejects a provider token whose `iat` is more than one hour old. It
  # reports an error for tokens replaced more often than once in 20 minutes.
  @provider_token_lifetime_ms :timer.minutes(50)

  @hosts %{production: "api.push.apple.com", development: "api.sandbox.push.apple.com"}

  @certificate_keys [:cert, :certfile, :certs_keys]
  @authentication_shapes "expected {:token, keyword} or {:certificate, keyword}"

  @service_options [
    name: [
      type: :atom,
      required: true,
      doc: "The name `Columba.push/3` reaches the pool by."
    ],
    environment: [
      type: {:in, [:production, :development]},
      default: :production,
      doc: """
      The APNs environment. `:production` dials `api.push.apple.com` and
      `:development` dials `api.sandbox.push.apple.com`.
      """
    ],
    endpoint: [
      type: {:custom, Options, :endpoint, []},
      type_doc: "`{:https | :http, host, port}`",
      doc: "The endpoint to dial in place of the environment's host on port 443."
    ],
    authentication: [
      type: :any,
      required: true,
      type_doc: "`{:token, keyword}` or `{:certificate, keyword}`",
      doc: """
      How the pool authenticates to APNs.

        * `{:token, key: pem, key_id: key_id, team_id: team_id}` signs
          provider tokens. `:key` is the text of the `.p8` file, `:key_id`
          the key's identifier and `:team_id` the developer team's
          identifier.
        * `{:certificate, ssl_options}` presents a TLS client certificate.
          `ssl_options` names it the way `:ssl` takes it: `:certfile` and
          `:keyfile`, `:cert` and `:key`, or `:certs_keys`. PEM files go
          under `:certfile` and `:keyfile`. `:cert` takes one DER
          certificate or a list of them, and `:key` takes `{type, der}`.

      A `{type, der}` key whose DER fails to decode as `type` raises
      `ArgumentError` at start.
      """
    ]
  ]

  @tuning Options.tuning()
  @options @service_options ++ @tuning
  @schema NimbleOptions.new!(@options)

  @checked [
    :device_token,
    :push_type,
    :id,
    :topic,
    :collapse_id,
    :expiration,
    :priority,
    :payload
  ]

  @reasons %{
    "BadCollapseId" => {:bad_collapse_id, :rejected},
    "BadDeviceToken" => {:bad_device_token, :invalid_token},
    "BadExpirationDate" => {:bad_expiration_date, :rejected},
    "BadMessageId" => {:bad_message_id, :rejected},
    "BadPriority" => {:bad_priority, :rejected},
    "BadTopic" => {:bad_topic, :rejected},
    "DeviceTokenNotForTopic" => {:device_token_not_for_topic, :rejected},
    "DuplicateHeaders" => {:duplicate_headers, :rejected},
    "IdleTimeout" => {:idle_timeout, :unavailable},
    "InvalidPushType" => {:invalid_push_type, :rejected},
    "MissingDeviceToken" => {:missing_device_token, :rejected},
    "MissingTopic" => {:missing_topic, :rejected},
    "PayloadEmpty" => {:payload_empty, :rejected},
    "TopicDisallowed" => {:topic_disallowed, :rejected},
    "BadCertificate" => {:bad_certificate, :rejected},
    "BadCertificateEnvironment" => {:bad_certificate_environment, :rejected},
    "ExpiredProviderToken" => {:expired_provider_token, :unavailable},
    "Forbidden" => {:forbidden, :rejected},
    "InvalidProviderToken" => {:invalid_provider_token, :rejected},
    "MissingProviderToken" => {:missing_provider_token, :rejected},
    "UnrelatedKeyIdInToken" => {:unrelated_key_id_in_token, :rejected},
    "BadEnvironmentKeyIdInToken" => {:bad_environment_key_id_in_token, :rejected},
    "BadPath" => {:bad_path, :rejected},
    "MethodNotAllowed" => {:method_not_allowed, :rejected},
    "ExpiredToken" => {:expired_token, :invalid_token},
    "Unregistered" => {:unregistered, :invalid_token},
    "PayloadTooLarge" => {:payload_too_large, :rejected},
    "TooManyProviderTokenUpdates" => {:too_many_provider_token_updates, :unavailable},
    "TooManyRequests" => {:too_many_requests, :unavailable},
    "InternalServerError" => {:internal_server_error, :unavailable},
    "ServiceUnavailable" => {:service_unavailable, :unavailable},
    "Shutdown" => {:shutdown, :unavailable}
  }

  @doc """
  Returns the child spec of a pool of APNs connections.

  ## Options

  #{NimbleOptions.docs(@schema)}
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    opts
    |> pool_config()
    |> Pool.child_spec()
  end

  @doc """
  Starts a pool of APNs connections with the options of `child_spec/1`.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    opts
    |> pool_config()
    |> Pool.start_link()
  end

  @doc """
  Builds the request for one notification. On a token connection the push
  adds the `bearer` provider token header to it.

  The device token is percent-encoded into the path.

  Answers `{:error, field}` for:

    * a field the struct lacks
    * a `device_token` that is no binary
    * a `payload` that is no map, or has no JSON encoding
    * a `push_type` that is no atom
    * an `id`, `topic` or `collapse_id` that is neither `nil` nor a string
    * an `expiration` or `priority` that is neither `nil` nor an integer
    * a header field with a NUL, LF or CR in it, or with a space or tab at
      either end, which RFC 9113 section 8.2.1 excludes from a field value

  A field of the right type goes to APNs as given, and APNs answers for
  it.

  Answers `{:error, nil}` for a term that is no `Columba.APNS.Notification`.
  """
  @impl Columba.Service
  def request(%Notification{} = notification, _config) do
    @checked
    |> Enum.find(&invalid?(notification, &1))
    |> build(notification)
  end

  def request(_other, _config), do: {:error, nil}

  defp invalid?(notification, field) when not is_map_key(notification, field), do: true
  defp invalid?(%{device_token: value}, :device_token), do: not is_binary(value)
  defp invalid?(%{payload: value}, :payload), do: not is_map(value)

  defp invalid?(%{push_type: value}, :push_type) when is_atom(value) do
    text = Atom.to_string(value)

    not FieldValue.valid?(text)
  end

  defp invalid?(_notification, :push_type), do: true

  defp invalid?(notification, field) when field in [:id, :topic, :collapse_id] do
    value = Map.fetch!(notification, field)

    not (is_nil(value) or FieldValue.valid?(value))
  end

  defp invalid?(notification, field) when field in [:expiration, :priority] do
    value = Map.fetch!(notification, field)

    not (is_nil(value) or is_integer(value))
  end

  defp build(nil, notification) do
    notification.payload
    |> Service.encode()
    |> assemble(notification)
  end

  defp build(field, _notification), do: {:error, field}

  defp assemble(:error, _notification), do: {:error, :payload}

  defp assemble({:ok, body}, notification) do
    segment = URI.encode(notification.device_token, &URI.char_unreserved?/1)
    path = "/3/device/" <> segment
    push_type = text(notification.push_type)
    expiration = text(notification.expiration)
    priority = text(notification.priority)

    headers =
      [
        {"apns-id", notification.id},
        {"apns-push-type", push_type},
        {"apns-expiration", expiration},
        {"apns-priority", priority},
        {"apns-topic", notification.topic},
        {"apns-collapse-id", notification.collapse_id}
      ]
      |> Enum.reject(&match?({_name, nil}, &1))

    {:ok, {path, headers, body}}
  end

  @doc """
  Reads an APNs response as a receipt or an error.

  Reason strings and the 15 minute wait on a 5XX follow Apple's "Handling
  notification responses from APNs".
  """
  @impl Columba.Service
  def response(200, headers, _body) do
    id = :proplists.get_value("apns-id", headers, nil)

    {:ok, %Receipt{id: id}}
  end

  def response(status, headers, body) do
    id = :proplists.get_value("apns-id", headers, nil)

    body
    |> JSON.decode()
    |> verdict(status, id)
  end

  defp pool_config(opts) do
    opts = Options.validate!(opts, @schema)
    environment = Keyword.fetch!(opts, :environment)
    host = Map.fetch!(@hosts, environment)
    endpoint = Keyword.get(opts, :endpoint, {:https, host, 443})

    {source, transport_opts} =
      opts
      |> Keyword.fetch!(:authentication)
      |> credentials()

    Options.pool_config(opts, %{
      module: __MODULE__,
      config: %{},
      endpoint: endpoint,
      source: source,
      transport_opts: transport_opts
    })
  end

  # The messages leave the option's value out: it contains a private key.
  defp credentials({kind, fields}) when kind in [:token, :certificate] do
    fields
    |> Keyword.keyword?()
    |> credentials(kind, fields)
  end

  defp credentials(_other), do: refuse(@authentication_shapes)

  defp credentials(true, :token, fields) do
    key_id = Keyword.get(fields, :key_id)
    team_id = Keyword.get(fields, :team_id)

    fields
    |> Keyword.get(:key)
    |> signing_key()
    |> signer(key_id, team_id)
  end

  defp credentials(true, :certificate, ssl_options) do
    @certificate_keys
    |> Enum.any?(&Keyword.has_key?(ssl_options, &1))
    |> certificate(ssl_options)
  end

  defp credentials(false, _kind, _fields), do: refuse(@authentication_shapes)

  defp certificate(true, ssl_options) do
    key = Keyword.get(ssl_options, :key)

    ssl_options
    |> Keyword.get(:cert)
    |> encoding()
    |> encoded(key, ssl_options)
  end

  defp certificate(false, _ssl_options) do
    refuse("expected a certificate under :cert, :certfile or :certs_keys")
  end

  # `:ssl` takes one DER certificate or a list of them under `:cert`.
  defp encoding(nil), do: :der
  defp encoding(cert) when is_binary(cert), do: chain([cert])
  defp encoding([_cert | _rest] = certs), do: chain(certs)
  defp encoding(_other), do: :malformed

  defp chain([]), do: :der

  defp chain([cert | rest]) when is_binary(cert) do
    cert
    |> String.contains?("-----BEGIN")
    |> chain(rest)
  end

  defp chain(_other), do: :malformed

  defp chain(true, _rest), do: :pem
  defp chain(false, rest), do: chain(rest)

  defp encoded(:pem, _key, _ssl_options) do
    refuse("expected :cert to be DER. :certfile names a PEM file")
  end

  defp encoded(:malformed, _key, _ssl_options) do
    refuse("expected :cert to be one DER certificate or a list of them")
  end

  defp encoded(:der, key, _ssl_options) when is_binary(key) do
    refuse("expected :key to be {type, der} or a map. :keyfile names a PEM file")
  end

  defp encoded(:der, _key, ssl_options) do
    ssl_options
    |> Dial.keys_decode?()
    |> decodable(ssl_options)
  end

  defp decodable(true, ssl_options), do: {nil, ssl_options}

  defp decodable(false, _ssl_options) do
    refuse("expected the DER under :key to decode as its type")
  end

  defp signer({:ok, key}, key_id, team_id) when is_binary(key_id) and is_binary(team_id) do
    source = fn ->
      issued_at = System.os_time(:second)
      token = ProviderToken.sign(key, key_id, team_id, issued_at)

      {:ok, "bearer " <> token, @provider_token_lifetime_ms}
    end

    {source, []}
  end

  defp signer({:ok, _key}, _key_id, _team_id) do
    refuse("expected :key_id and :team_id to be strings")
  end

  defp signer(:error, _key_id, _team_id) do
    refuse("expected :key to be the PEM text of an unencrypted P-256 private key")
  end

  @spec refuse(String.t()) :: no_return()
  defp refuse(expectation) do
    raise ArgumentError, "invalid value for :authentication option: " <> expectation
  end

  defp signing_key(pem) when is_binary(pem) do
    with {:ok, key} <- JWS.key(pem),
         true <- JWS.signs?(key, "ES256") do
      {:ok, key}
    else
      _unfit -> :error
    end
  end

  defp signing_key(_absent), do: :error

  defp verdict({:ok, %{"reason" => wire} = decoded}, status, id) when is_binary(wire) do
    fallback = {:unrecognized, status_class(status)}
    {reason, class} = Map.get(@reasons, wire, fallback)
    timestamp = Map.get(decoded, "timestamp")

    {:error,
     %Error{
       class: class,
       reason: reason,
       status: status,
       detail: wire,
       retry_after_ms: retry_after_ms(status),
       invalidated_at: invalidated_at(timestamp),
       id: id
     }}
  end

  defp verdict(_undecoded, status, id) do
    {:error,
     %Error{
       class: status_class(status),
       reason: :unrecognized,
       status: status,
       retry_after_ms: retry_after_ms(status),
       id: id
     }}
  end

  defp status_class(410), do: :invalid_token
  defp status_class(429), do: :unavailable
  defp status_class(status) when status >= 500, do: :unavailable
  defp status_class(_status), do: :rejected

  defp retry_after_ms(status) when status >= 500, do: @server_error_retry_ms
  defp retry_after_ms(_status), do: nil

  defp invalidated_at(timestamp) when is_integer(timestamp) do
    case DateTime.from_unix(timestamp, :millisecond) do
      {:ok, confirmed_at} -> confirmed_at
      {:error, _out_of_range} -> nil
    end
  end

  defp invalidated_at(_absent), do: nil

  defp text(nil), do: nil
  defp text(integer) when is_integer(integer), do: Integer.to_string(integer)
  defp text(atom) when is_atom(atom), do: Atom.to_string(atom)
end
