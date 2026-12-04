defmodule Columba.Options do
  @moduledoc false

  alias Columba.Authorization
  alias Columba.Dial
  alias Columba.Pool

  @connection_keys [
    :connect_timeout,
    :send_timeout,
    :backoff_min,
    :backoff_max,
    :drain_timeout,
    :ping_timeout,
    :ping_interval,
    :validate_after,
    :max_consecutive_timeouts
  ]

  @base_transport_opts [nodelay: true]

  # `receive` waits `0xFFFFFFFF` milliseconds at most.
  @longest_wait_ms 0xFFFFFFFF

  @tuning [
    pool_size: [
      type: :pos_integer,
      default: 2,
      doc: "The number of connections the pool keeps open."
    ],
    source_timeout: [
      type: {:custom, __MODULE__, :duration, []},
      type_doc: "`t:pos_integer/0`",
      default: 10_000,
      doc: """
      How long one run of the credential source may take, in milliseconds. A
      run that reaches the limit is stopped and repeated after a backoff.
      """
    ],
    connect_timeout: [
      type: {:custom, __MODULE__, :duration, []},
      type_doc: "`t:pos_integer/0`",
      default: 10_000,
      doc: "How long a dial has for the TCP and TLS handshakes, in milliseconds."
    ],
    send_timeout: [
      type: {:custom, __MODULE__, :duration, []},
      type_doc: "`t:pos_integer/0`",
      default: 5_000,
      doc: """
      How long a write may wait for the socket to take it, in milliseconds. At
      the limit the connection closes, fails its requests and dials again.
      """
    ],
    backoff_min: [
      type: {:custom, __MODULE__, :duration, []},
      type_doc: "`t:pos_integer/0`",
      default: 500,
      doc: """
      The ceiling of the wait before the second dial in a row, in milliseconds.
      The first dial after a loss follows at once. Each further failure doubles
      the ceiling.
      """
    ],
    backoff_max: [
      type: {:custom, __MODULE__, :duration, []},
      type_doc: "`t:pos_integer/0`",
      default: 30_000,
      doc: """
      The largest ceiling of the wait between dials, in milliseconds. The
      count of failures in a row resets once a connection stays up this long.
      """
    ],
    drain_timeout: [
      type: {:custom, __MODULE__, :duration, []},
      type_doc: "`t:pos_integer/0`",
      default: 30_000,
      doc: """
      How long a connection that received GOAWAY waits for its open requests
      before it closes, in milliseconds.
      """
    ],
    ping_timeout: [
      type: {:custom, __MODULE__, :duration, []},
      type_doc: "`t:pos_integer/0`",
      default: 5_000,
      doc: """
      How long a PING may stay unanswered, in milliseconds. At the limit the
      connection closes, fails its requests and dials again.
      """
    ],
    ping_interval: [
      type: {:custom, __MODULE__, :interval, []},
      type_doc: "`t:pos_integer/0` or `:infinity`",
      default: 60_000,
      doc: """
      How long a connection receives nothing before it sends a PING, in
      milliseconds. `:infinity` turns the PING off.
      """
    ],
    validate_after: [
      type: {:custom, __MODULE__, :silence, []},
      type_doc: "`t:timeout/0`",
      default: 10_000,
      doc: """
      How long a connection receives nothing before it counts as idle, in
      milliseconds. An idle connection keeps its next request queued until a
      PING is answered.

      `:infinity` turns the check off. With `0` every request waits for a
      PING answer.
      """
    ],
    max_consecutive_timeouts: [
      type: :pos_integer,
      default: 3,
      doc: """
      The number of requests in a row that may pass their deadline unanswered
      before the connection is replaced.
      """
    ],
    transport_opts: [
      type: :any,
      type_doc: "`t:keyword/0`",
      default: [],
      doc: """
      Options for the socket, as `Mint.HTTP2.connect/4` takes them under
      `:transport_opts`. `nodelay: true` is set unless given here.

      A value other than a keyword list raises `ArgumentError` at start, and
      so does a `{type, der}` key whose DER fails to decode as `type`.
      """
    ]
  ]

  @typedoc """
  What a service module supplies to its pool: itself, its request
  configuration, the endpoint to dial, a credential source or `nil`, and
  socket options.
  """
  @type service :: %{
          module: module(),
          config: map(),
          endpoint: {:http | :https, String.t(), :inet.port_number()},
          source: Authorization.source() | nil,
          transport_opts: keyword()
        }

  @doc """
  Returns the schema entries of the options every service takes.
  """
  @spec tuning() :: keyword()
  def tuning, do: @tuning

  @doc """
  Validates a service's options against its schema, then the socket
  options.

  `NimbleOptions.ValidationError` keeps the value it refuses, and socket
  options can contain a private key. Invalid socket options raise
  `ArgumentError` with a fixed message.

  Options other than a keyword list also raise `ArgumentError` with a
  fixed message. `NimbleOptions` and `Keyword` include the options in
  errors raised for such input.
  """
  @spec validate!(keyword(), NimbleOptions.t()) :: keyword()
  def validate!(opts, schema) do
    opts
    |> Keyword.keyword?()
    |> validate!(opts, schema)
  end

  defp validate!(false, _opts, _schema) do
    raise ArgumentError, "expected the options to be a keyword list"
  end

  defp validate!(true, opts, schema) do
    validated = NimbleOptions.validate!(opts, schema)
    transport_opts = Keyword.fetch!(validated, :transport_opts)
    keyword? = Keyword.keyword?(transport_opts)
    decode? = Dial.keys_decode?(transport_opts)

    admit(keyword?, decode?, validated)
  end

  defp admit(true, true, validated), do: validated
  defp admit(false, _decode?, _validated), do: refuse("expected a keyword list")

  defp admit(true, false, _validated) do
    refuse("expected the DER under :key to decode as its type")
  end

  @spec refuse(String.t()) :: no_return()
  defp refuse(expectation) do
    raise ArgumentError, "invalid value for :transport_opts option: " <> expectation
  end

  @doc """
  Validates an endpoint option.
  """
  @spec endpoint(term()) ::
          {:ok, {:http | :https, String.t(), :inet.port_number()}} | {:error, String.t()}
  def endpoint({scheme, host, port} = endpoint)
      when scheme in [:https, :http] and is_binary(host) and port in 1..65_535 do
    {:ok, endpoint}
  end

  def endpoint(_other), do: {:error, "expected {:https | :http, host, port}"}

  @doc """
  Validates a duration option: milliseconds from 1 to the longest wait.
  """
  @spec duration(term()) :: {:ok, pos_integer()} | {:error, String.t()}
  def duration(value) when is_integer(value) and value in 1..@longest_wait_ms do
    {:ok, value}
  end

  def duration(other) do
    {:error, "expected an integer from 1 to #{@longest_wait_ms}, got: #{inspect(other)}"}
  end

  @doc """
  Validates a length of silence: `:infinity`, or milliseconds from 0 to the
  longest wait.
  """
  @spec silence(term()) :: {:ok, timeout()} | {:error, String.t()}
  def silence(:infinity), do: {:ok, :infinity}

  def silence(value) when is_integer(value) and value in 0..@longest_wait_ms do
    {:ok, value}
  end

  def silence(other) do
    {:error,
     "expected :infinity or an integer from 0 to #{@longest_wait_ms}, got: #{inspect(other)}"}
  end

  @doc """
  Validates the interval between unprompted PINGs: `:infinity`, or
  milliseconds from 1 to the longest wait.
  """
  @spec interval(term()) :: {:ok, pos_integer() | :infinity} | {:error, String.t()}
  def interval(:infinity), do: {:ok, :infinity}

  def interval(value) when is_integer(value) and value in 1..@longest_wait_ms do
    {:ok, value}
  end

  def interval(other) do
    {:error,
     "expected :infinity or an integer from 1 to #{@longest_wait_ms}, got: #{inspect(other)}"}
  end

  @doc """
  Builds a pool's configuration from validated options and its service.
  """
  @spec pool_config(keyword(), service()) :: Pool.config()
  def pool_config(opts, service) do
    given = Keyword.fetch!(opts, :transport_opts)

    socket =
      @base_transport_opts
      |> Keyword.merge(given)
      |> Keyword.merge(service.transport_opts)

    # A function prints without the values it closes over. Child specs and
    # process state appear in supervisor and crash reports.
    connection =
      opts
      |> Keyword.take(@connection_keys)
      |> Map.new()
      |> Map.merge(%{endpoint: service.endpoint, transport_opts: fn -> socket end})

    %{
      name: Keyword.fetch!(opts, :name),
      service: service.module,
      service_config: service.config,
      authorization: authorization(service.source, opts),
      size: Keyword.fetch!(opts, :pool_size),
      connection: connection
    }
  end

  defp authorization(nil, _opts), do: nil

  defp authorization(source, opts) do
    %{source: source, source_timeout: Keyword.fetch!(opts, :source_timeout)}
  end
end
