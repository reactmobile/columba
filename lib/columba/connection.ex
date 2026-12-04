defmodule Columba.Connection do
  @moduledoc false

  @behaviour :gen_statem

  alias Columba.Backoff
  alias Columba.Crash
  alias Columba.Dial
  alias Columba.Service
  alias Mint.HTTP2
  alias Mint.HTTPError
  alias Mint.TransportError

  @reply_grace_ms 1_000

  defstruct [
    :config,
    :mint,
    :connector,
    :ping,
    :drain,
    :dialed_at,
    :pinged_at,
    :risen_at,
    :failure,
    queue: :queue.new(),
    queued: %{},
    streams: %{},
    failures: 0,
    timeouts: 0
  ]

  @typedoc """
  What a connection publishes under `{:connection, slot}` in its registry:
  its state, its queued plus in-flight requests, and the server's stream
  limit.
  """
  @type entry ::
          {:connecting | :backoff | :validating | :ready | :idle | :draining,
           load :: non_neg_integer(), capacity :: non_neg_integer()}

  @type config :: %{
          endpoint: {:http | :https, String.t(), :inet.port_number()},
          registry: Registry.registry(),
          slot: pos_integer(),
          tasks: Supervisor.supervisor(),
          transport_opts: (-> keyword()),
          connect_timeout: pos_integer(),
          send_timeout: pos_integer(),
          backoff_min: pos_integer(),
          backoff_max: pos_integer(),
          drain_timeout: pos_integer(),
          ping_timeout: pos_integer(),
          ping_interval: pos_integer() | :infinity,
          validate_after: timeout(),
          max_consecutive_timeouts: pos_integer()
        }

  @type reply ::
          {:ok, 100..599, Service.headers(), binary()}
          | {:error, :not_sent | :unconfirmed | :rejected, term()}

  @spec child_spec(config()) :: Supervisor.child_spec()
  def child_spec(config) do
    %{id: {__MODULE__, config.slot}, start: {__MODULE__, :start_link, [config]}}
  end

  @spec start_link(config()) :: :gen_statem.start_ret()
  def start_link(config), do: :gen_statem.start_link(__MODULE__, config, [])

  @doc """
  Posts one request and waits for its reply.

  `send_by` and `reply_by` are monotonic times in milliseconds. A request
  still queued at `send_by` is answered `{:error, :not_sent, :deadline}`. A
  request in flight at `reply_by` is cancelled and answered
  `{:error, :unconfirmed, :deadline}`.

  A request that reaches `send_by` on a connection waiting for a socket is
  answered `{:error, :not_sent, {:deadline, failure}}`. `failure` is the
  error of the last dial, or the loss the connection is dialing after.

  A connection lost with the request queued answers `:not_sent`. A connection
  lost with the request in flight answers `:unconfirmed`.

  A connection process that exits while the caller waits answers
  `{:error, :unconfirmed, {:connection_down, names}}`. `names` are the tags
  and the first stack frame of its exit reason. One that had exited before
  the request answers `{:error, :not_sent, {:connection_down, :noproc}}`.

  After GOAWAY the connection finishes the streams the server accepted. It
  answers `:not_sent` for the streams the server left unprocessed, for queued
  requests and for requests arriving meanwhile.

  A request stays queued while the server's stream limit or the connection
  flow-control window is exhausted. A request Mint refuses to encode is
  answered `{:error, :rejected, reason}`.

  A header whose name or value is no string is answered `{:error, :rejected,
  {:invalid_header, name}}` in the calling process, and the request stays
  there.

  A connection that received nothing for `validate_after` pings before it
  posts the next request, and when a request in flight reaches `reply_by`.

  A connection that received nothing for `ping_interval` pings unprompted.
  A ping unanswered for `ping_timeout` counts as a lost connection.

  A lost connection dials again after a backoff that grows with each loss
  in a row. A completed response ends the row, and so does a connection that
  stayed up for `backoff_max`.

  A write the socket leaves blocked for `send_timeout` counts as a lost
  connection, and the request being written is answered `:not_sent`. A
  cancellation the socket fails to write counts as a lost connection too.

  `max_consecutive_timeouts` requests reaching `reply_by` with no completed
  response between them recycle the connection: it finishes its other
  streams, closes and dials again.
  """
  @spec request(pid(), Service.request(), integer(), integer()) :: reply()
  def request(connection, {_path, headers, _body} = request, send_by, reply_by) do
    headers
    |> Enum.find(&unencodable?/1)
    |> submit(connection, request, send_by, reply_by)
  end

  defp unencodable?({name, value}), do: not (is_binary(name) and is_binary(value))

  defp submit({name, _value}, _connection, _request, _send_by, _reply_by) do
    {:error, :rejected, {:invalid_header, name}}
  end

  # A crash report prints the connection's event queue and state. A function
  # prints without the request it closes over.
  defp submit(nil, connection, request, send_by, reply_by) do
    alias = Process.monitor(connection, alias: :reply_demonitor)
    sealed = fn -> request end
    :gen_statem.cast(connection, {:request, alias, sealed, send_by, reply_by})
    now = System.monotonic_time(:millisecond)
    wait = max(reply_by - now, 0) + @reply_grace_ms

    receive do
      {^alias, reply} ->
        reply

      # A monitor answers `:noproc` for a process that had exited before it,
      # so the cast reached no connection.
      {:DOWN, ^alias, :process, _pid, :noproc} ->
        {:error, :not_sent, {:connection_down, :noproc}}

      {:DOWN, ^alias, :process, _pid, reason} ->
        {:exit, names} = Crash.names(:exit, reason, [])

        {:error, :unconfirmed, {:connection_down, names}}
    after
      wait -> abandoned(alias)
    end
  end

  @impl :gen_statem
  def callback_mode, do: [:handle_event_function, :state_enter]

  @impl :gen_statem
  def init(config) do
    Process.set_label({__MODULE__, config.registry, config.slot})
    key = {:connection, config.slot}
    {:ok, _owner} = Registry.register(config.registry, key, {:connecting, 0, 0})

    {:ok, :connecting, %__MODULE__{config: config}}
  end

  @impl :gen_statem
  def handle_event(type, content, state, data) do
    published = entry(state, data)

    type
    |> transition(content, state, data)
    |> publish(published, state, data)
  end

  defp transition(:enter, _previous, :connecting, data) do
    connector = dial(data.config)

    {:keep_state, %{data | connector: connector, dialed_at: System.monotonic_time()}}
  end

  defp transition(:enter, _previous, :backoff, data) do
    %{backoff_min: shortest, backoff_max: longest} = data.config
    delay = Backoff.delay_ms(data.failures, shortest, longest)

    {:keep_state_and_data, [{:state_timeout, delay, :redial}]}
  end

  defp transition(:enter, _previous, :draining, data) do
    {:keep_state_and_data, [{:state_timeout, data.config.drain_timeout, :undrained}]}
  end

  defp transition(:enter, _previous, :validating, data) do
    {:keep_state_and_data, [{:state_timeout, data.config.ping_timeout, :unanswered}]}
  end

  defp transition(:enter, _previous, :ready, data) do
    {:keep_state_and_data, silence_timers(data.config)}
  end

  defp transition(:enter, _previous, _state, _data), do: :keep_state_and_data

  defp transition(:state_timeout, :unanswered, :validating, data) do
    lose(data, :ping_timeout, [])
  end

  defp transition({:timeout, :stale}, :stale, :ready, data), do: {:next_state, :idle, data}

  defp transition({:timeout, :stale}, :stale, _state, _data), do: :keep_state_and_data

  defp transition({:timeout, :keepalive}, :keepalive, state, data)
       when state in [:ready, :idle] do
    validate(data)
  end

  defp transition({:timeout, :keepalive}, :keepalive, _state, _data), do: :keep_state_and_data

  defp transition(:internal, :validate, :idle, data), do: validate(data)

  defp transition(:state_timeout, :undrained, :draining, data) do
    Enum.each(data.streams, fn {_ref, stream} ->
      reply(stream.alias, {:error, :unconfirmed, :drain_timeout})
    end)

    cancelled = for {ref, _stream} <- data.streams, do: {{:timeout, {:reply_by, ref}}, :cancel}

    lose(%{data | streams: %{}}, :drain_timeout, cancelled)
  end

  defp transition(:state_timeout, :redial, :backoff, data), do: {:next_state, :connecting, data}

  defp transition(:info, {ref, {:ok, mint}}, :connecting, %{connector: %Task{ref: ref}} = data) do
    Process.demonitor(ref, [:flush])
    opaque = :crypto.strong_rand_bytes(8)

    with {:ok, mint} <- HTTP2.set_mode(mint, :active),
         {:ok, mint, ping} <- HTTP2.ping(mint, opaque) do
      pinged = %{data | mint: mint, connector: nil, ping: ping}

      {:next_state, :validating, %{pinged | pinged_at: System.monotonic_time()}}
    else
      {:error, error} -> abort(data, mint, error)
      {:error, _mint, error} -> abort(data, mint, error)
    end
  end

  defp transition(
         :info,
         {ref, {:error, error}},
         :connecting,
         %{connector: %Task{ref: ref}} = data
       ) do
    Process.demonitor(ref, [:flush])

    undialed(data, error)
  end

  defp transition(
         :info,
         {:DOWN, ref, :process, _pid, reason},
         :connecting,
         %{connector: %Task{ref: ref}} = data
       ) do
    crash = Crash.names(:exit, reason, [])

    undialed(data, crash)
  end

  defp transition(:cast, {:request, alias, _sealed, _send_by, _reply_by}, :draining, _data) do
    reply(alias, {:error, :not_sent, :draining})

    :keep_state_and_data
  end

  defp transition(:cast, {:request, alias, sealed, send_by, reply_by}, state, data) do
    queued = %{request: sealed, send_by: send_by, reply_by: reply_by}

    data = %{
      data
      | queue: :queue.in(alias, data.queue),
        queued: Map.put(data.queued, alias, queued)
    }

    expiry = {{:timeout, {:send_by, alias}}, send_by, :expired, [abs: true]}

    {:keep_state, data, [expiry | next_actions(state)]}
  end

  defp transition({:timeout, {:send_by, alias}}, :expired, _state, data) do
    case Map.pop(data.queued, alias) do
      {nil, _queued} ->
        :keep_state_and_data

      {_request, queued} ->
        reply(alias, {:error, :not_sent, overdue(data.failure)})

        {:keep_state, %{data | queue: :queue.delete(alias, data.queue), queued: queued}}
    end
  end

  defp transition({:timeout, {:reply_by, ref}}, :expired, state, data) do
    case Map.pop(data.streams, ref) do
      {nil, _streams} ->
        :keep_state_and_data

      {stream, streams} ->
        reply(stream.alias, {:error, :unconfirmed, :deadline})

        cancel(state, %{data | streams: streams, timeouts: data.timeouts + 1}, ref)
    end
  end

  defp transition(:internal, :flush, :ready, data) do
    case flush(data, []) do
      {:ok, data, actions} -> {:keep_state, data, Enum.reverse(actions)}
      {:lost, data, actions, reason} -> lose(data, reason, actions)
    end
  end

  defp transition(:internal, :flush, _state, _data), do: :keep_state_and_data

  defp transition(:info, message, state, data)
       when state in [:validating, :ready, :idle, :draining] do
    case HTTP2.stream(data.mint, message) do
      {:ok, mint, responses} ->
        heard = heard_actions(state, data.config)
        {data, actions} = Enum.reduce(responses, {%{data | mint: mint}, heard}, &response/2)
        line = line(mint)

        settle(state, line, data, actions)

      {:error, mint, %{reason: reason}, responses} ->
        {data, actions} = Enum.reduce(responses, {%{data | mint: mint}, []}, &response/2)
        line = line(mint)

        fail(state, line, data, actions, reason)

      :unknown ->
        :keep_state_and_data
    end
  end

  defp transition(:info, _stale, _state, _data), do: :keep_state_and_data

  defp publish(result, published, state, data) do
    {state, data} = landing(result, state, data)
    entry = entry(state, data)
    :ok = republish(data.config, published, entry)

    result
  end

  defp landing(:keep_state_and_data, state, data), do: {state, data}
  defp landing({:keep_state_and_data, _actions}, state, data), do: {state, data}
  defp landing({:keep_state, data}, state, _stale), do: {state, data}
  defp landing({:keep_state, data, _actions}, state, _stale), do: {state, data}
  defp landing({:next_state, state, data}, _left, _stale), do: {state, data}
  defp landing({:next_state, state, data, _actions}, _left, _stale), do: {state, data}

  defp republish(_config, entry, entry), do: :ok

  defp republish(config, _published, entry) do
    key = {:connection, config.slot}
    {_new, _old} = Registry.update_value(config.registry, key, fn _published -> entry end)

    :ok
  end

  defp entry(state, data) do
    load = map_size(data.queued) + map_size(data.streams)

    {state, load, capacity(data.mint)}
  end

  defp capacity(nil), do: 0
  defp capacity(mint), do: HTTP2.get_server_setting(mint, :max_concurrent_streams)

  defp abandoned(alias) do
    Process.demonitor(alias, [:flush])

    receive do
      {^alias, reply} -> reply
    after
      0 -> {:error, :unconfirmed, :unresponsive}
    end
  end

  defp dial(config) do
    owner = self()

    Task.Supervisor.async_nolink(config.tasks, fn -> connect(config, owner) end)
  end

  defp connect(%{endpoint: {scheme, host, port}} = config, owner) do
    socket = config.transport_opts.()

    transport_opts =
      Keyword.merge(socket,
        timeout: config.connect_timeout,
        send_timeout: config.send_timeout,
        send_timeout_close: true
      )

    client_settings = [enable_push: false]
    opts = [mode: :passive, transport_opts: transport_opts, client_settings: client_settings]

    with {:ok, mint} <- HTTP2.connect(scheme, host, port, opts) do
      HTTP2.controlling_process(mint, owner)
    end
  catch
    kind, reason -> {:error, Crash.names(kind, reason, __STACKTRACE__)}
  end

  defp abort(data, mint, error) do
    :ok = close(data.config, mint)

    undialed(data, error)
  end

  # `:ssl.close/1` waits up to five seconds for the peer's close alert, and
  # the GOAWAY before it waits for the socket up to `send_timeout`.
  defp close(config, mint) do
    {:ok, _closer} = Task.Supervisor.start_child(config.tasks, fn -> HTTP2.close(mint) end)

    :ok
  end

  defp undialed(data, error) do
    failures = data.failures + 1
    reason = cause(error)
    measurements = %{duration: since(data.dialed_at), failures: failures}
    emit(data, :dial_error, measurements, %{reason: reason})
    data = %{data | connector: nil, dialed_at: nil, failures: failures, failure: reason}

    {:next_state, :backoff, data}
  end

  defp overdue(nil), do: :deadline
  defp overdue(failure), do: {:deadline, failure}

  defp cause(%{reason: reason}), do: Dial.reason(reason)
  defp cause(other), do: other

  defp validate(data) do
    opaque = :crypto.strong_rand_bytes(8)

    case HTTP2.ping(data.mint, opaque) do
      {:ok, mint, ping} ->
        pinged = %{data | mint: mint, ping: ping, pinged_at: System.monotonic_time()}

        {:next_state, :validating, pinged}

      {:error, mint, %{reason: reason}} ->
        lose(%{data | mint: mint}, reason, [])
    end
  end

  defp emit(data, event, measurements, detail) do
    %{registry: pool, slot: slot, endpoint: endpoint} = data.config
    metadata = Map.merge(%{pool: pool, slot: slot, endpoint: endpoint}, detail)

    :telemetry.execute([:columba, :connection, event], measurements, metadata)
  end

  defp since(started_at), do: System.monotonic_time() - started_at

  defp counts(data), do: %{in_flight: map_size(data.streams), queued: map_size(data.queued)}

  defp silence_timers(config) do
    [
      {{:timeout, :stale}, config.validate_after, :stale},
      {{:timeout, :keepalive}, config.ping_interval, :keepalive}
    ]
  end

  defp heard_actions(:ready, config), do: silence_timers(config)
  defp heard_actions(_state, _config), do: []

  defp next_actions(:ready), do: [{:next_event, :internal, :flush}]
  defp next_actions(:idle), do: [{:next_event, :internal, :validate}]
  defp next_actions(_state), do: []

  defp line(mint) do
    cond do
      HTTP2.open?(mint, :write) -> :open
      HTTP2.open?(mint, :read) -> :goaway
      true -> :closed
    end
  end

  # Mint leaves the socket passive when it returns an error. A GOAWAY with an
  # error code is such a return, and the streams it spares still need reading.
  defp fail(state, :goaway, data, actions, reason) do
    case HTTP2.set_mode(data.mint, :active) do
      {:ok, mint} -> goaway(state, %{data | mint: mint}, actions, reason)
      {:error, _error} -> lose(data, reason, actions)
    end
  end

  defp fail(_state, _line, data, actions, reason), do: lose(data, reason, actions)

  defp goaway(:draining, data, actions, _reason), do: settle(:draining, :goaway, data, actions)
  defp goaway(_state, data, actions, reason), do: drain(data, actions, :goaway, reason)

  defp expired(:draining, %{streams: streams} = data) when map_size(streams) == 0 do
    lose(data, data.drain, [])
  end

  defp expired(state, %{timeouts: timeouts, config: %{max_consecutive_timeouts: limit}} = data)
       when state != :draining and timeouts >= limit do
    drain(data, [], :recycling, nil)
  end

  defp expired(state, data), do: {:keep_state, data, next_actions(state)}

  defp settle(_state, :closed, data, actions), do: lose(data, :closed, actions)

  defp settle(:draining, _line, %{streams: streams} = data, actions)
       when map_size(streams) == 0 do
    lose(data, data.drain, actions)
  end

  defp settle(:draining, _line, data, actions), do: {:keep_state, data, Enum.reverse(actions)}

  defp settle(_state, :goaway, data, actions), do: drain(data, actions, :goaway, nil)

  defp settle(:validating, :open, %{ping: nil} = data, actions) do
    flush = next_actions(:ready)

    {:next_state, :ready, risen(data), Enum.reverse(actions, flush)}
  end

  defp settle(:idle, :open, data, actions) do
    flush = next_actions(:ready)

    {:next_state, :ready, data, Enum.reverse(actions, flush)}
  end

  defp settle(state, :open, data, actions) do
    flush = next_actions(state)

    {:keep_state, data, Enum.reverse(actions, flush)}
  end

  defp risen(%{dialed_at: nil} = data), do: data

  defp risen(data) do
    emit(data, :up, %{duration: since(data.dialed_at)}, %{})

    %{data | dialed_at: nil, risen_at: System.monotonic_time(:millisecond), failure: nil}
  end

  defp drain(data, actions, reason, detail) do
    emit(data, :drain, counts(data), %{reason: reason, detail: detail})

    Enum.each(data.queued, fn {alias, _queued} ->
      reply(alias, {:error, :not_sent, reason})
    end)

    cancelled = for {alias, _queued} <- data.queued, do: {{:timeout, {:send_by, alias}}, :cancel}
    actions = Enum.reverse(cancelled, actions)
    data = %{data | drain: reason, ping: nil, queue: :queue.new(), queued: %{}}

    drained(data, actions)
  end

  defp drained(%{streams: streams} = data, actions) when map_size(streams) == 0 do
    lose(data, data.drain, actions)
  end

  defp drained(data, actions), do: {:next_state, :draining, data, Enum.reverse(actions)}

  defp lose(data, reason, actions) do
    :ok = close(data.config, data.mint)
    cause = {:connection_lost, reason}
    failures = losses(data)
    report_loss(data, reason, failures)

    Enum.each(data.streams, fn {_ref, stream} ->
      reply(stream.alias, {:error, :unconfirmed, cause})
    end)

    Enum.each(data.queued, fn {alias, _queued} ->
      reply(alias, {:error, :not_sent, cause})
    end)

    reply_timers = for {ref, _stream} <- data.streams, do: {{:timeout, {:reply_by, ref}}, :cancel}

    send_timers =
      for {alias, _queued} <- data.queued, do: {{:timeout, {:send_by, alias}}, :cancel}

    data = %{
      data
      | mint: nil,
        ping: nil,
        drain: nil,
        dialed_at: nil,
        pinged_at: nil,
        risen_at: nil,
        queue: :queue.new(),
        queued: %{},
        streams: %{},
        failures: failures,
        failure: reason,
        timeouts: 0
    }

    cancelled = reply_timers ++ send_timers

    {:next_state, :backoff, data, Enum.reverse(actions, cancelled)}
  end

  defp losses(%{risen_at: nil, failures: failures}), do: failures + 1

  defp losses(%{risen_at: risen_at, failures: failures, config: config}) do
    uptime = System.monotonic_time(:millisecond) - risen_at

    if uptime >= config.backoff_max, do: 1, else: failures + 1
  end

  defp report_loss(%{dialed_at: nil} = data, reason, _failures) do
    emit(data, :down, counts(data), %{reason: reason})
  end

  defp report_loss(data, reason, failures) do
    measurements = %{duration: since(data.dialed_at), failures: failures}

    emit(data, :dial_error, measurements, %{reason: reason})
  end

  defp flush(data, actions) do
    now = System.monotonic_time(:millisecond)

    post_queued(data, actions, now)
  end

  defp post_queued(data, actions, now) do
    case :queue.out(data.queue) do
      {:empty, _queue} ->
        {:ok, data, actions}

      {{:value, alias}, queue} ->
        {queued, remaining} = Map.pop(data.queued, alias)
        popped = %{data | queue: queue, queued: remaining}

        case post(popped, alias, queued, actions, now) do
          {:ok, data, actions} -> post_queued(data, actions, now)
          {:full, mint} -> {:ok, %{data | mint: mint}, actions}
          {:lost, _data, _actions, _reason} = lost -> lost
        end
    end
  end

  defp post(data, alias, %{send_by: send_by}, actions, now) when send_by <= now do
    reply(alias, {:error, :not_sent, :deadline})

    {:ok, data, [{{:timeout, {:send_by, alias}}, :cancel} | actions]}
  end

  defp post(data, alias, queued, actions, _now) do
    unqueued = {{:timeout, {:send_by, alias}}, :cancel}
    {path, headers, body} = queued.request.()

    case HTTP2.request(data.mint, "POST", path, headers, body) do
      {:ok, mint, ref} ->
        stream = %{alias: alias, status: nil, headers: [], body: []}
        expiry = {{:timeout, {:reply_by, ref}}, queued.reply_by, :expired, [abs: true]}
        data = %{data | mint: mint, streams: Map.put(data.streams, ref, stream)}

        {:ok, data, [expiry, unqueued | actions]}

      {:error, mint, %TransportError{reason: reason}} ->
        reply(alias, {:error, :not_sent, {:send_failed, reason}})

        {:lost, %{data | mint: mint}, [unqueued | actions], reason}

      {:error, mint, %HTTPError{reason: :too_many_concurrent_requests}} ->
        {:full, mint}

      {:error, mint, %HTTPError{reason: {:exceeds_window_size, :connection, _size}}} ->
        {:full, mint}

      {:error, mint, %HTTPError{reason: reason}} ->
        reply(alias, {:error, :rejected, reason})

        {:ok, %{data | mint: mint}, [unqueued | actions]}
    end
  end

  defp cancel(state, data, ref) do
    case HTTP2.cancel_request(data.mint, ref) do
      {:ok, mint} -> expired(state, %{data | mint: mint})
      {:error, mint, %{reason: reason}} -> lose(%{data | mint: mint}, reason, [])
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

        {%{data | streams: streams, failures: 0, timeouts: 0},
         [{{:timeout, {:reply_by, ref}}, :cancel} | actions]}
    end
  end

  defp response({:error, ref, %{reason: reason}}, {data, actions}) do
    case Map.pop(data.streams, ref) do
      {nil, _streams} ->
        {data, actions}

      {stream, streams} ->
        reply(stream.alias, stream_error(reason))

        {%{data | streams: streams}, [{{:timeout, {:reply_by, ref}}, :cancel} | actions]}
    end
  end

  defp response({:pong, ref}, {%{ping: ref} = data, actions}) do
    emit(data, :ping, %{duration: since(data.pinged_at)}, %{})

    {%{data | ping: nil, pinged_at: nil}, actions}
  end

  defp response(_other, accumulated), do: accumulated

  defp update_stream(data, ref, change) do
    case data.streams do
      %{^ref => stream} -> %{data | streams: %{data.streams | ref => change.(stream)}}
      _settled -> data
    end
  end

  defp stream_error(:unprocessed), do: {:error, :not_sent, :goaway}

  defp stream_error({:server_closed_request, :refused_stream}) do
    {:error, :not_sent, :refused_stream}
  end

  defp stream_error(reason), do: {:error, :unconfirmed, {:stream_error, reason}}

  defp reply(alias, reply), do: send(alias, {alias, reply})
end
