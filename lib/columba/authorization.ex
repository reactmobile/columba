defmodule Columba.Authorization do
  @moduledoc false

  @behaviour :gen_statem

  alias Columba.Backoff
  alias Columba.Crash
  alias Columba.FieldValue

  @reply_grace_ms 1_000

  defstruct [:config, :fetch, :fetched_at, :failure, waiters: MapSet.new(), failures: 0]

  @typedoc """
  Produces an `authorization` header value and how long the service accepts
  it, in milliseconds.

  A lifetime that ends after the last time the runtime sets a timer for is
  an answer outside this contract.

  So is a header value with a NUL, LF or CR in it, or with a space or tab
  at either end: RFC 9113 section 8.2.1 excludes them from a field value.
  """
  @type source :: (-> {:ok, String.t(), pos_integer()} | {:error, term()})

  @type config :: %{
          registry: Registry.registry(),
          tasks: Supervisor.supervisor(),
          source: source(),
          source_timeout: pos_integer(),
          backoff_min: pos_integer(),
          backoff_max: pos_integer()
        }

  @spec child_spec(config()) :: Supervisor.child_spec()
  def child_spec(config), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [config]}}

  @spec start_link(config()) :: :gen_statem.start_ret()
  def start_link(config), do: :gen_statem.start_link(__MODULE__, config, [])

  @doc """
  Returns the pool's current `authorization` header value.

  The value is read from the registry. While none is published the caller
  waits for the next one until `deadline`, a monotonic time in milliseconds.

  `{:error, {:deadline, failure}}` carries what the source last failed with:

    * `reason` from an `{:error, reason}` answer
    * `{:exit, names}` for a source that crashed, with the tags, the
      exception module and the first stack frame of what it crashed with
    * `:source_timeout` for a source stopped at `source_timeout`
    * `:bad_return` for any other answer
    * `nil` while no run has failed since the last authorization
  """
  @spec fetch(Registry.registry(), integer()) ::
          {:ok, String.t()} | {:error, {:deadline, failure :: term()} | :down}
  def fetch(registry, deadline) do
    case current(registry) do
      {:ok, authorization} ->
        {:ok, authorization}

      :error ->
        registry
        |> Registry.lookup(:authorization)
        |> await(deadline)
    end
  end

  @doc """
  Returns the published `authorization` header value, read from the registry.
  """
  @spec current(Registry.registry()) :: {:ok, String.t()} | :error
  def current(registry) do
    with {:ok, {authorization, _refresh_at, _expire_at}} <-
           Registry.meta(registry, :authorization) do
      {:ok, authorization}
    end
  end

  @impl :gen_statem
  def callback_mode, do: [:handle_event_function, :state_enter]

  @impl :gen_statem
  def init(config) do
    Process.set_label({__MODULE__, config.registry})
    {:ok, _owner} = Registry.register(config.registry, :authorization, nil)
    data = %__MODULE__{config: config}

    config.registry
    |> Registry.meta(:authorization)
    |> resume(data)
  end

  @impl :gen_statem
  def handle_event(:enter, _previous, :fetching, data) do
    source = data.config.source
    fetch = Task.Supervisor.async_nolink(data.config.tasks, fn -> run(source) end)
    overrun = {:state_timeout, data.config.source_timeout, :overrun}

    {:keep_state, %{data | fetch: fetch, fetched_at: System.monotonic_time()}, [overrun]}
  end

  def handle_event(:enter, _previous, :backoff, data) do
    %{backoff_min: shortest, backoff_max: longest} = data.config
    delay = Backoff.delay_ms(data.failures, shortest, longest)

    {:keep_state_and_data, [{:state_timeout, delay, :refetch}]}
  end

  def handle_event(:enter, _previous, :current, _data), do: :keep_state_and_data

  def handle_event(:state_timeout, :refetch, :backoff, data), do: {:next_state, :fetching, data}

  def handle_event(:state_timeout, :overrun, :fetching, data) do
    _unused = Task.shutdown(data.fetch, :brutal_kill)

    failed(data, :source_timeout)
  end

  def handle_event(
        :info,
        {ref, {:ok, sealed, lifetime, answered_at}},
        :fetching,
        %{fetch: %Task{ref: ref}} = data
      ) do
    Process.demonitor(ref, [:flush])
    authorization = sealed.()
    refresh_at = answered_at + div(lifetime * 5, 6)
    expire_at = answered_at + lifetime
    published = {authorization, refresh_at, expire_at}
    :ok = Registry.put_meta(data.config.registry, :authorization, published)
    emit(data, :refresh, %{duration: since(data.fetched_at)}, %{lifetime: lifetime})
    Enum.each(data.waiters, &reply(&1, {:ok, sealed}))
    answered = for alias <- data.waiters, do: {{:timeout, {:await, alias}}, :cancel}
    timers = timers(refresh_at, expire_at)
    data = %{data | fetch: nil, failure: nil, waiters: MapSet.new(), failures: 0}

    {:next_state, :current, data, timers ++ answered}
  end

  def handle_event(:info, {ref, {:error, failure}}, :fetching, %{fetch: %Task{ref: ref}} = data) do
    Process.demonitor(ref, [:flush])

    failed(data, failure)
  end

  def handle_event(
        :info,
        {:DOWN, ref, :process, _pid, reason},
        :fetching,
        %{fetch: %Task{ref: ref}} = data
      ) do
    failure = Crash.names(:exit, reason, [])

    failed(data, failure)
  end

  def handle_event({:timeout, :refresh}, :refresh, :current, data) do
    {:next_state, :fetching, data}
  end

  def handle_event({:timeout, :expire}, :expire, _state, data) do
    :ok = Registry.delete_meta(data.config.registry, :authorization)
    emit(data, :expired, %{}, %{})

    :keep_state_and_data
  end

  def handle_event(:cast, {:await, alias, deadline}, _state, data) do
    case current(data.config.registry) do
      {:ok, authorization} ->
        reply(alias, {:ok, fn -> authorization end})

        :keep_state_and_data

      :error ->
        expiry = {{:timeout, {:await, alias}}, deadline, :expired, [abs: true]}

        {:keep_state, %{data | waiters: MapSet.put(data.waiters, alias)}, [expiry]}
    end
  end

  def handle_event({:timeout, {:await, alias}}, :expired, _state, data) do
    reply(alias, {:error, {:deadline, data.failure}})

    {:keep_state, %{data | waiters: MapSet.delete(data.waiters, alias)}}
  end

  def handle_event(:info, _stale, _state, _data), do: :keep_state_and_data

  # The registry keeps the published authorization and its times while this
  # process restarts.
  defp resume({:ok, {_authorization, refresh_at, expire_at}}, data) do
    timers = timers(refresh_at, expire_at)

    {:ok, :current, data, timers}
  end

  defp resume(:error, data), do: {:ok, :fetching, data}

  defp timers(refresh_at, expire_at) do
    [
      {{:timeout, :refresh}, refresh_at, :refresh, [abs: true]},
      {{:timeout, :expire}, expire_at, :expire, [abs: true]}
    ]
  end

  defp await([], _deadline), do: {:error, :down}

  defp await([{server, _value}], deadline) do
    alias = Process.monitor(server, alias: :reply_demonitor)
    :gen_statem.cast(server, {:await, alias, deadline})
    now = System.monotonic_time(:millisecond)
    wait = max(deadline - now, 0) + @reply_grace_ms

    receive do
      {^alias, reply} -> unsealed(reply)
      {:DOWN, ^alias, :process, _pid, _reason} -> {:error, :down}
    after
      wait -> abandoned(alias)
    end
  end

  defp abandoned(alias) do
    Process.demonitor(alias, [:flush])

    receive do
      {^alias, reply} -> unsealed(reply)
    after
      0 -> {:error, {:deadline, nil}}
    end
  end

  # A crash report of a waiting caller prints its message queue, and a
  # function prints without the authorization it closes over.
  defp unsealed({:ok, sealed}), do: {:ok, sealed.()}
  defp unsealed({:error, _failure} = error), do: error

  defp failed(data, failure) do
    failures = data.failures + 1
    measurements = %{duration: since(data.fetched_at), failures: failures}
    emit(data, :error, measurements, %{reason: failure})

    {:next_state, :backoff, %{data | fetch: nil, failure: failure, failures: failures}}
  end

  defp emit(data, event, measurements, detail) do
    metadata = Map.put(detail, :pool, data.config.registry)

    :telemetry.execute([:columba, :authorization, event], measurements, metadata)
  end

  defp since(started_at), do: System.monotonic_time() - started_at

  defp run(source) do
    answer = source.()
    now = System.monotonic_time(:millisecond)
    longest = last_timer_ms() - now

    sealed(answer, now, longest)
  end

  # A crash report prints the event queue of this process, and a function
  # prints without the authorization it closes over. An answer outside the
  # source contract may contain a credential.
  defp sealed({:ok, authorization, lifetime}, now, longest)
       when is_integer(lifetime) and lifetime > 0 and lifetime <= longest do
    if FieldValue.valid?(authorization) do
      {:ok, fn -> authorization end, lifetime, now}
    else
      {:error, :bad_return}
    end
  end

  defp sealed({:error, reason}, _now, _longest), do: {:error, reason}
  defp sealed(_other, _now, _longest), do: {:error, :bad_return}

  # `:erlang.start_timer/4` raises for an absolute time after the runtime's
  # `end_time`.
  defp last_timer_ms do
    :end_time
    |> :erlang.system_info()
    |> System.convert_time_unit(:native, :millisecond)
  end

  defp reply(alias, reply), do: send(alias, {alias, reply})
end
