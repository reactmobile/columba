defmodule Columba.FCM do
  @moduledoc """
  Firebase Cloud Messaging, through the HTTP v1 API.

  A pool starts from `child_spec/1` or `start_link/1` and carries
  `Columba.FCM.Notification` structs for `Columba.push/3`.

      {Columba.FCM,
       name: MyApp.FCM,
       authentication: {:service_account, File.read!("service-account.json")}}

  With `:service_account` authentication the pool signs an RS256 assertion
  and exchanges it for an access token at the account's `token_uri`. The
  token is replaced at five sixths of the lifetime the endpoint grants.

  With `:source` authentication the pool calls the given function for each
  token, on the same schedule.

  An `:unavailable` verdict carries a `retry_after_ms`: a minute after
  `QUOTA_EXCEEDED` or a 429 status, and one second after every other. A
  `retry-after` response header takes their place, as seconds or as an
  HTTP-date still ahead.
  """

  @behaviour Columba.Service

  alias Columba.Error
  alias Columba.FCM.Notification
  alias Columba.FCM.ServiceAccount
  alias Columba.Options
  alias Columba.Pool
  alias Columba.Receipt
  alias Columba.RetryAfter
  alias Columba.Service

  @service_options [
    name: [
      type: :atom,
      required: true,
      doc: "The name `Columba.push/3` reaches the pool by."
    ],
    project: [
      type: :string,
      doc: "The Firebase project ID. A service account's `project_id` is the default."
    ],
    endpoint: [
      type: {:custom, Options, :endpoint, []},
      default: {:https, "fcm.googleapis.com", 443},
      type_doc: "`{:https | :http, host, port}`",
      doc: "The endpoint to dial."
    ],
    authentication: [
      type: :any,
      required: true,
      type_doc: "`{:service_account, map | String.t()}` or `{:source, (-> term)}`",
      doc: """
      How the pool obtains its access token.

        * `{:service_account, account}` exchanges a signed assertion for an
          access token at the account's token URI. `account` is the service
          account key file, as JSON text or as the decoded map. The exchange
          dials with the pool's `:transport_opts`.
        * `{:source, fun}` calls `fun` for each token. It returns
          `{:ok, "Bearer " <> token, lifetime_ms}` or `{:error, reason}`.
          A header with a line break or a NUL in it, or with a space or
          tab at either end, counts as a failed run.
      """
    ]
  ]

  @tuning Options.tuning()
  @options @service_options ++ @tuning
  @schema NimbleOptions.new!(@options)

  @fcm_error "type.googleapis.com/google.firebase.fcm.v1.FcmError"

  @checked [:target, :message, :validate_only]

  @first_retry_ms 1_000
  @quota_retry_ms :timer.minutes(1)

  @codes %{
    "UNSPECIFIED_ERROR" => :unspecified_error,
    "INVALID_ARGUMENT" => :invalid_argument,
    "UNREGISTERED" => :unregistered,
    "SENDER_ID_MISMATCH" => :sender_id_mismatch,
    "QUOTA_EXCEEDED" => :quota_exceeded,
    "UNAVAILABLE" => :unavailable,
    "INTERNAL" => :internal,
    "THIRD_PARTY_AUTH_ERROR" => :third_party_auth_error,
    "THIRD_PARTY_PERMISSION_DENIED" => :third_party_permission_denied
  }

  @rejections [
    :invalid_argument,
    :sender_id_mismatch,
    :third_party_auth_error,
    :third_party_permission_denied
  ]

  @doc """
  Returns the child spec of a pool of FCM connections.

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
  Starts a pool of FCM connections with the options of `child_spec/1`.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    opts
    |> pool_config()
    |> Pool.start_link()
  end

  @doc """
  Builds the `messages:send` request for one notification. The push adds the
  `Bearer` access token header to it.

  `config.project` is the Firebase project ID, percent-encoded into the path.

  Answers `{:error, field}` for:

    * a field the struct lacks
    * a `target` that is no `{atom, string}` pair
    * a `message` that is a struct or no map, or has no JSON encoding
    * a `validate_only` that is no boolean

  A field of the right type goes to FCM as given, and FCM answers for
  it.

  Answers `{:error, nil}` for a term that is no `Columba.FCM.Notification`.
  """
  @impl Columba.Service
  def request(%Notification{} = notification, %{project: project}) do
    @checked
    |> Enum.find(&invalid?(notification, &1))
    |> build(notification, project)
  end

  def request(_other, _config), do: {:error, nil}

  defp invalid?(notification, field) when not is_map_key(notification, field), do: true

  defp invalid?(%{target: {kind, value}}, :target) when is_atom(kind) and is_binary(value) do
    not String.valid?(value)
  end

  defp invalid?(_notification, :target), do: true
  defp invalid?(%{message: value}, :message), do: not is_non_struct_map(value)
  defp invalid?(%{validate_only: value}, :validate_only), do: not is_boolean(value)

  defp build(nil, %Notification{target: {kind, value}} = notification, project) do
    key = Atom.to_string(kind)
    message = Map.put(notification.message, key, value)

    %{"message" => message}
    |> put_validate_only(notification.validate_only)
    |> Service.encode()
    |> assemble(project)
  end

  defp build(field, _notification, _project), do: {:error, field}

  defp assemble(:error, _project), do: {:error, :message}

  defp assemble({:ok, body}, project) do
    segment = URI.encode(project, &URI.char_unreserved?/1)
    path = "/v1/projects/" <> segment <> "/messages:send"

    {:ok, {path, [{"content-type", "application/json"}], body}}
  end

  @doc """
  Reads an FCM response as a receipt or an error.

  `reason` comes from the `FcmError` detail, or from the error's `status`
  field when the detail is absent. Codes follow Firebase's `ErrorCode`
  reference.

  The minute after `QUOTA_EXCEEDED` is the reference's minimum initial delay.
  The second after `UNAVAILABLE` and `INTERNAL` is the first wait of its
  backoff example.

  The minute after a 429 without a `retry-after` header follows Firebase's
  "Best practices when sending FCM messages at scale".
  """
  @impl Columba.Service
  def response(200, _headers, body) do
    body
    |> JSON.decode()
    |> receipt()
  end

  def response(status, headers, body) do
    body
    |> JSON.decode()
    |> verdict(status, headers)
  end

  defp pool_config(opts) do
    opts = Options.validate!(opts, @schema)
    endpoint = Keyword.fetch!(opts, :endpoint)
    exchange_opts = Keyword.take(opts, [:source_timeout, :transport_opts])

    {source, account_project} =
      opts
      |> Keyword.fetch!(:authentication)
      |> credentials(exchange_opts)

    project =
      opts
      |> Keyword.get(:project, account_project)
      |> project()

    Options.pool_config(opts, %{
      module: __MODULE__,
      config: %{project: project},
      endpoint: endpoint,
      source: source,
      transport_opts: []
    })
  end

  defp project(project) when is_binary(project), do: project

  defp project(_absent) do
    raise ArgumentError, "expected the :project option or a service account with project_id"
  end

  # The messages leave the option's value out: it contains the private key.
  defp credentials({:service_account, json}, exchange_opts) when is_binary(json) do
    json
    |> JSON.decode()
    |> decoded(exchange_opts)
  end

  defp credentials({:service_account, account}, exchange_opts) when is_map(account) do
    exchange(account, exchange_opts)
  end

  defp credentials({:source, source}, _exchange_opts) when is_function(source, 0) do
    {source, nil}
  end

  defp credentials(_other, _exchange_opts) do
    refuse("expected {:service_account, account} or {:source, fun}")
  end

  defp decoded({:ok, %{} = account}, exchange_opts), do: exchange(account, exchange_opts)

  defp decoded(_other, _exchange_opts) do
    refuse("expected the service account text to be a JSON object")
  end

  defp exchange(account, exchange_opts) do
    case ServiceAccount.validate(account) do
      :ok ->
        timeout = Keyword.fetch!(exchange_opts, :source_timeout)
        transport_opts = Keyword.fetch!(exchange_opts, :transport_opts)
        fetch_opts = [timeout: timeout, transport_opts: transport_opts]
        source = fn -> ServiceAccount.fetch(account, fetch_opts) end
        project = Map.get(account, "project_id")

        {source, project}

      {:error, expectation} ->
        refuse(expectation)
    end
  end

  @spec refuse(String.t()) :: no_return()
  defp refuse(expectation) do
    raise ArgumentError, "invalid value for :authentication option: " <> expectation
  end

  defp put_validate_only(body, true), do: Map.put(body, "validate_only", true)
  defp put_validate_only(body, false), do: body

  defp receipt({:ok, %{"name" => name}}) when is_binary(name), do: {:ok, %Receipt{id: name}}
  defp receipt(_unnamed), do: {:ok, %Receipt{}}

  defp verdict({:ok, %{"error" => %{} = error}}, status, headers) do
    reason = reason(error)
    class = class(reason, status)

    {:error,
     %Error{
       class: class,
       reason: reason,
       status: status,
       detail: Map.get(error, "message"),
       retry_after_ms: retry_after_ms(class, reason, status, headers)
     }}
  end

  defp verdict(_undecoded, status, headers) do
    class = class(:unrecognized, status)

    {:error,
     %Error{
       class: class,
       reason: :unrecognized,
       status: status,
       retry_after_ms: retry_after_ms(class, :unrecognized, status, headers)
     }}
  end

  defp reason(error) do
    status = Map.get(error, "status")

    details =
      error
      |> Map.get("details")
      |> List.wrap()

    codes = for %{"@type" => @fcm_error, "errorCode" => code} <- details, do: code
    code = List.first(codes, status)

    Map.get(@codes, code, :unrecognized)
  end

  defp class(:unregistered, _status), do: :invalid_token

  defp class(reason, _status) when reason in [:quota_exceeded, :unavailable, :internal],
    do: :unavailable

  defp class(reason, _status) when reason in @rejections, do: :rejected
  defp class(_unclassified, 429), do: :unavailable
  defp class(_unclassified, status) when status >= 500, do: :unavailable
  defp class(_unclassified, _status), do: :rejected

  defp retry_after_ms(:unavailable, reason, status, headers)
       when reason == :quota_exceeded or status == 429 do
    header_ms(headers, @quota_retry_ms)
  end

  defp retry_after_ms(:unavailable, _reason, _status, headers) do
    header_ms(headers, @first_retry_ms)
  end

  defp retry_after_ms(_class, _reason, _status, _headers), do: nil

  defp header_ms(headers, default_ms) do
    now = System.os_time(:second)

    "retry-after"
    |> :proplists.get_value(headers, "")
    |> RetryAfter.wait_ms(now)
    |> named_or(default_ms)
  end

  defp named_or({:ok, wait_ms}, _default_ms), do: wait_ms
  defp named_or(:error, default_ms), do: default_ms
end
