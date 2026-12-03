defmodule Columba.Connection do
  @moduledoc false

  @behaviour :gen_statem

  alias Columba.Service
  alias Mint.HTTP2

  @reply_grace_ms 1_000

  defstruct [
    :config,
    :mint,
    :connector,
    :ping,
    queue: :queue.new(),
    queued: %{},
    streams: %{}
  ]

  @type config :: %{
          endpoint: {:http | :https, String.t(), :inet.port_number()},
          tasks: Supervisor.supervisor(),
          transport_opts: keyword(),
          connect_timeout: pos_integer()
        }

  @type reply ::
          {:ok, 100..599, Service.headers(), binary()}
          | {:error, :not_sent | :unconfirmed | :rejected, term()}

  @spec child_spec(config()) :: Supervisor.child_spec()
  def child_spec(config), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [config]}}

  @spec start_link(config()) :: :gen_statem.start_ret()
  def start_link(config), do: :gen_statem.start_link(__MODULE__, config, [])

  @doc """
  Posts one request and waits for its reply.

  `send_by` and `reply_by` are monotonic times in milliseconds. A request
  still queued at `send_by` is answered `{:error, :not_sent, :deadline}`. A
  request in flight at `reply_by` is cancelled and answered
  `{:error, :unconfirmed, :deadline}`.
  """
  @spec request(pid(), Service.request(), integer(), integer()) :: reply()
  def request(connection, {path, headers, body}, send_by, reply_by) do
    alias = Process.monitor(connection, alias: :reply_demonitor)
    :gen_statem.cast(connection, {:request, alias, path, headers, body, send_by, reply_by})
    now = System.monotonic_time(:millisecond)
    wait = max(reply_by - now, 0) + @reply_grace_ms

    receive do
      {^alias, reply} ->
        reply

      {:DOWN, ^alias, :process, _pid, reason} ->
        {:error, :unconfirmed, {:connection_down, reason}}
    after
      wait -> abandoned(alias)
    end
  end

  @impl :gen_statem
  def callback_mode, do: [:handle_event_function, :state_enter]

  @impl :gen_statem
  def init(config), do: {:ok, :connecting, %__MODULE__{config: config}}

  @impl :gen_statem
  def handle_event(:enter, _previous, :connecting, data) do
    {:keep_state, %{data | connector: dial(data.config)}}
  end

  def handle_event(:enter, _previous, _state, _data), do: :keep_state_and_data

  def handle_event(:info, {ref, {:ok, mint}}, :connecting, %{connector: %Task{ref: ref}} = data) do
    Process.demonitor(ref, [:flush])
    opaque = :crypto.strong_rand_bytes(8)

    with {:ok, mint} <- HTTP2.set_mode(mint, :active),
         {:ok, mint, ping} <- HTTP2.ping(mint, opaque) do
      {:next_state, :validating, %{data | mint: mint, connector: nil, ping: ping}}
    end
  end

  def handle_event(:cast, {:request, alias, path, headers, body, send_by, reply_by}, state, data) do
    queued = %{path: path, headers: headers, body: body, send_by: send_by, reply_by: reply_by}

    data = %{
      data
      | queue: :queue.in(alias, data.queue),
        queued: Map.put(data.queued, alias, queued)
    }

    expiry = {{:timeout, {:send_by, alias}}, send_by, :expired, [abs: true]}

    {:keep_state, data, [expiry | flush_actions(state)]}
  end

  def handle_event({:timeout, {:send_by, alias}}, :expired, _state, data) do
    case Map.pop(data.queued, alias) do
      {nil, _queued} ->
        :keep_state_and_data

      {_request, queued} ->
        reply(alias, {:error, :not_sent, :deadline})

        {:keep_state, %{data | queue: :queue.delete(alias, data.queue), queued: queued}}
    end
  end

  def handle_event({:timeout, {:reply_by, ref}}, :expired, _state, data) do
    case Map.pop(data.streams, ref) do
      {nil, _streams} ->
        :keep_state_and_data

      {stream, streams} ->
        reply(stream.alias, {:error, :unconfirmed, :deadline})

        {:keep_state, %{data | mint: cancel(data.mint, ref), streams: streams}}
    end
  end

  def handle_event(:internal, :flush, :ready, data) do
    {data, actions} = flush(data, [])

    {:keep_state, data, actions}
  end

  def handle_event(:internal, :flush, _state, _data), do: :keep_state_and_data

  def handle_event(:info, message, state, data) when state in [:validating, :ready] do
    case HTTP2.stream(data.mint, message) do
      {:ok, mint, responses} ->
        {data, actions} = Enum.reduce(responses, {%{data | mint: mint}, []}, &response/2)

        settle(state, data, actions)

      :unknown ->
        :keep_state_and_data
    end
  end

  def handle_event(:info, _stale, _state, _data), do: :keep_state_and_data

  defp abandoned(alias) do
    Process.demonitor(alias, [:flush])

    receive do
      {^alias, reply} -> reply
    after
      0 -> {:error, :unconfirmed, :unresponsive}
    end
  end

  defp dial(%{endpoint: {scheme, host, port}} = config) do
    owner = self()
    transport_opts = Keyword.put(config.transport_opts, :timeout, config.connect_timeout)
    opts = [mode: :passive, transport_opts: transport_opts]

    Task.Supervisor.async_nolink(config.tasks, fn ->
      connect(scheme, host, port, opts, owner)
    end)
  end

  defp connect(scheme, host, port, opts, owner) do
    with {:ok, mint} <- HTTP2.connect(scheme, host, port, opts) do
      HTTP2.controlling_process(mint, owner)
    end
  end

  defp flush_actions(:ready), do: [{:next_event, :internal, :flush}]
  defp flush_actions(_state), do: []

  defp settle(:validating, %{ping: nil} = data, actions) do
    {:next_state, :ready, data, actions ++ flush_actions(:ready)}
  end

  defp settle(state, data, actions), do: {:keep_state, data, actions ++ flush_actions(state)}

  defp flush(data, actions) do
    now = System.monotonic_time(:millisecond)

    post_queued(data, actions, now)
  end

  defp post_queued(data, actions, now) do
    case :queue.out(data.queue) do
      {:empty, _queue} ->
        {data, actions}

      {{:value, alias}, queue} ->
        {queued, remaining} = Map.pop(data.queued, alias)
        data = %{data | queue: queue, queued: remaining}
        {data, actions} = post(data, alias, queued, actions, now)

        post_queued(data, actions, now)
    end
  end

  defp post(data, alias, %{send_by: send_by}, actions, now) when send_by <= now do
    reply(alias, {:error, :not_sent, :deadline})

    {data, [{{:timeout, {:send_by, alias}}, :cancel} | actions]}
  end

  defp post(data, alias, queued, actions, _now) do
    {:ok, mint, ref} = HTTP2.request(data.mint, "POST", queued.path, queued.headers, queued.body)
    stream = %{alias: alias, status: nil, headers: [], body: []}

    timers = [
      {{:timeout, {:send_by, alias}}, :cancel},
      {{:timeout, {:reply_by, ref}}, queued.reply_by, :expired, [abs: true]}
    ]

    {%{data | mint: mint, streams: Map.put(data.streams, ref, stream)}, timers ++ actions}
  end

  defp cancel(mint, ref) do
    case HTTP2.cancel_request(mint, ref) do
      {:ok, mint} -> mint
      {:error, mint, _reason} -> mint
    end
  end

  defp response({:status, ref, status}, {data, actions}) do
    {update_stream(data, ref, &%{&1 | status: status}), actions}
  end

  defp response({:headers, ref, headers}, {data, actions}) do
    {update_stream(data, ref, &%{&1 | headers: &1.headers ++ headers}), actions}
  end

  defp response({:data, ref, chunk}, {data, actions}) do
    {update_stream(data, ref, &%{&1 | body: [&1.body, chunk]}), actions}
  end

  defp response({:done, ref}, {data, actions}) do
    case Map.pop(data.streams, ref) do
      {nil, _streams} ->
        {data, actions}

      {stream, streams} ->
        body = IO.iodata_to_binary(stream.body)
        reply(stream.alias, {:ok, stream.status, stream.headers, body})

        {%{data | streams: streams}, [{{:timeout, {:reply_by, ref}}, :cancel} | actions]}
    end
  end

  defp response({:pong, ref}, {%{ping: ref} = data, actions}), do: {%{data | ping: nil}, actions}

  defp response(_other, accumulated), do: accumulated

  defp update_stream(data, ref, change) do
    case data.streams do
      %{^ref => stream} -> %{data | streams: %{data.streams | ref => change.(stream)}}
      _settled -> data
    end
  end

  defp reply(alias, reply), do: send(alias, {alias, reply})
end
