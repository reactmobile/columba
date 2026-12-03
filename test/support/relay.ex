defmodule Columba.Relay do
  @moduledoc """
  A TCP relay for tests.

  Each accepted socket is paired with a new socket to the target port, and
  bytes pass both ways. After `freeze/1` the pairs open at that moment pass
  nothing more and stay open. Pairs accepted later relay as before.
  """

  use GenServer, restart: :temporary

  @loopback {127, 0, 0, 1}
  @listen_opts [:binary, active: false, ip: @loopback, reuseaddr: true]
  @connect_opts [:binary, active: false]
  @freeze_timeout_ms 1_000

  @doc """
  Starts a relay to `target`, a loopback port.
  """
  @spec start_link(:inet.port_number()) :: GenServer.on_start()
  def start_link(target), do: GenServer.start_link(__MODULE__, target)

  @doc """
  Returns the port the relay listens on.
  """
  @spec port(pid()) :: :inet.port_number()
  def port(relay), do: GenServer.call(relay, :port)

  @doc """
  Stops the open pairs from passing bytes. Their sockets stay open.
  """
  @spec freeze(pid()) :: :ok
  def freeze(relay), do: GenServer.call(relay, :freeze)

  @impl GenServer
  def init(target) do
    {:ok, listener} = :gen_tcp.listen(0, @listen_opts)
    {:ok, port} = :inet.port(listener)
    relay = self()
    _acceptor = spawn_link(fn -> accept(listener, target, relay) end)

    {:ok, %{port: port, listener: listener, pairs: []}}
  end

  @impl GenServer
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  def handle_call(:freeze, _from, state) do
    Enum.each(state.pairs, &frozen/1)

    {:reply, :ok, %{state | pairs: []}}
  end

  def handle_call({:pair, pair}, _from, state) do
    {:reply, :ok, %{state | pairs: [pair | state.pairs]}}
  end

  defp frozen(pair) do
    ref = make_ref()
    send(pair, {:freeze, self(), ref})

    receive do
      {^ref, :frozen} -> :ok
    after
      @freeze_timeout_ms -> raise "a relay pair did not freeze"
    end
  end

  defp accept(listener, target, relay) do
    {:ok, near} = :gen_tcp.accept(listener)
    {:ok, far} = :gen_tcp.connect(@loopback, target, @connect_opts)
    pair = spawn_link(fn -> owned(near, far) end)
    :ok = :gen_tcp.controlling_process(near, pair)
    :ok = :gen_tcp.controlling_process(far, pair)
    :ok = GenServer.call(relay, {:pair, pair})
    send(pair, :owner)

    accept(listener, target, relay)
  end

  defp owned(near, far) do
    receive do
      :owner -> :ok
    end

    :ok = :inet.setopts(near, active: true)
    :ok = :inet.setopts(far, active: true)

    pass(near, far)
  end

  defp pass(near, far) do
    receive do
      {:tcp, ^near, bytes} ->
        _sent = :gen_tcp.send(far, bytes)

        pass(near, far)

      {:tcp, ^far, bytes} ->
        _sent = :gen_tcp.send(near, bytes)

        pass(near, far)

      {:tcp_closed, _socket} ->
        :ok = :gen_tcp.close(near)
        :ok = :gen_tcp.close(far)

      {:freeze, from, ref} ->
        :ok = :inet.setopts(near, active: false)
        :ok = :inet.setopts(far, active: false)
        send(from, {ref, :frozen})

        Process.sleep(:infinity)
    end
  end
end
