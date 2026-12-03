defmodule Columba.ScriptedServer do
  @moduledoc """
  An HTTP/2 server for tests, speaking prior-knowledge cleartext or TLS.

  The test process listens, accepts each connection and scripts every frame
  the server sends. What the client sends arrives in the test process mailbox
  and is read with `request/2` and `next/3`.

  The client's SETTINGS arrive as a list of `{name, value}`.

  A served connection acknowledges SETTINGS on its own. It answers PING unless
  `auto_pong: false` is given, and returns connection flow-control credit for
  each DATA frame unless `replenish: false` is given.
  """

  use GenServer, restart: :temporary

  import Bitwise

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  @data 0x0
  @headers 0x1
  @rst_stream 0x3
  @settings 0x4
  @ping 0x6
  @goaway 0x7
  @window_update 0x8
  @continuation 0x9

  @end_stream 0x1
  @ack 0x1
  @end_headers 0x4

  @setting_ids %{
    header_table_size: 0x1,
    enable_push: 0x2,
    max_concurrent_streams: 0x3,
    initial_window_size: 0x4,
    max_frame_size: 0x5,
    max_header_list_size: 0x6
  }

  @setting_names Map.new(@setting_ids, fn {name, id} -> {id, name} end)

  @error_codes [
    :no_error,
    :protocol_error,
    :internal_error,
    :flow_control_error,
    :settings_timeout,
    :stream_closed,
    :frame_size_error,
    :refused_stream,
    :cancel,
    :compression_error,
    :connect_error,
    :enhance_your_calm,
    :inadequate_security,
    :http_1_1_required
  ]

  @header_table_size 4_096
  @accept_timeout_ms 1_000

  @listen_opts [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 128, reuseaddr: true]

  @tls_opts [
    alpn_preferred_protocols: ["h2"],
    verify: :verify_peer,
    fail_if_no_peer_cert: false
  ]
  @unopened %{block: <<>>, headers: [], body: <<>>, ended?: false}

  defstruct [
    :owner,
    :transport,
    :socket,
    :settings,
    :auto_pong,
    :replenish,
    :decode_table,
    :encode_table,
    paused?: false,
    buffer: <<>>,
    preface?: false,
    streams: %{}
  ]

  @type listener :: %{
          transport: :gen_tcp | :ssl,
          socket: :gen_tcp.socket() | :ssl.sslsocket(),
          port: :inet.port_number()
        }
  @type peer :: pid()
  @type kind ::
          :request
          | :ping
          | :pong
          | :reset
          | :goaway
          | :settings
          | :settings_ack
          | :window_update
          | :closed

  @doc """
  Listens on a loopback port owned by the calling process. Port 0 picks an
  ephemeral port.

  ## Options

    * `:tls` - `:ssl` server options. The listener then speaks TLS, offers
      `h2` and asks the client for a certificate.
    * `:recbuf` - the receive buffer of every accepted socket, in bytes
  """
  @spec listen(:inet.port_number(), keyword()) :: listener()
  def listen(port \\ 0, opts \\ []) do
    sized = Keyword.take(opts, [:recbuf])

    opts
    |> Keyword.get(:tls)
    |> listen_on(port, sized)
  end

  defp listen_on(nil, port, sized) do
    {:ok, socket} = :gen_tcp.listen(port, @listen_opts ++ sized)
    {:ok, port} = :inet.port(socket)

    %{transport: :gen_tcp, socket: socket, port: port}
  end

  defp listen_on(tls, port, sized) do
    {:ok, socket} = :ssl.listen(port, @listen_opts ++ sized ++ @tls_opts ++ tls)
    {:ok, {_address, port}} = :ssl.sockname(socket)

    %{transport: :ssl, socket: socket, port: port}
  end

  @doc """
  Accepts the next connection and serves it from a process supervised by the
  test.

  ## Options

    * `:settings` - the SETTINGS the server announces, default `[]`
    * `:auto_pong` - answer client PING frames, default `true`
    * `:replenish` - return connection window credit per DATA frame, default
      `true`
    * `:timeout` - how long to wait for the client in milliseconds, default
      `1_000`
  """
  @spec accept(listener(), keyword()) :: peer()
  def accept(%{transport: transport} = listener, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @accept_timeout_ms)
    {:ok, socket} = connected(listener, timeout)
    owner = self()
    spec = Supervisor.child_spec({__MODULE__, {owner, opts}}, id: make_ref())
    peer = ExUnit.Callbacks.start_supervised!(spec)
    :ok = transport.controlling_process(socket, peer)
    :ok = GenServer.call(peer, {:serve, transport, socket})

    peer
  end

  @doc """
  Accepts the next TLS connection and returns the alert its handshake ends
  in.
  """
  @spec failed_handshake(listener(), timeout()) :: atom()
  def failed_handshake(%{transport: :ssl} = listener, timeout \\ @accept_timeout_ms) do
    {:error, {:tls_alert, {alert, _text}}} = connected(listener, timeout)

    alert
  end

  @doc """
  Returns what the TLS handshake of a served connection settled: the
  application protocol and the client's certificate in DER, or `nil` for
  a client without one.
  """
  @spec tls(peer()) :: %{protocol: String.t(), certificate: binary() | nil}
  def tls(peer), do: GenServer.call(peer, :tls)

  defp connected(%{transport: :gen_tcp, socket: listen_socket}, timeout) do
    :gen_tcp.accept(listen_socket, timeout)
  end

  defp connected(%{transport: :ssl, socket: listen_socket}, timeout) do
    with {:ok, pending} <- :ssl.transport_accept(listen_socket, timeout) do
      :ssl.handshake(pending, timeout)
    end
  end

  @doc """
  Waits for the next complete request: its stream id, headers and body.
  """
  @spec request(peer(), timeout()) :: %{
          stream: pos_integer(),
          headers: [{String.t(), String.t()}],
          body: binary()
        }
  def request(peer, timeout \\ 1_000), do: next(peer, :request, timeout)

  @doc """
  Waits for the next frame of `kind` from the client and returns its detail.
  """
  @spec next(peer(), kind(), timeout()) :: term()
  def next(peer, kind, timeout \\ 1_000) do
    receive do
      {__MODULE__, ^peer, ^kind, detail} -> detail
    after
      timeout ->
        raise ExUnit.AssertionError,
          message: "no #{kind} from the client within #{timeout} ms"
    end
  end

  @doc """
  Reports whether a frame of `kind` arrives from the client within `timeout`.
  """
  @spec next?(peer(), kind(), timeout()) :: boolean()
  def next?(peer, kind, timeout \\ 100) do
    receive do
      {__MODULE__, ^peer, ^kind, _detail} -> true
    after
      timeout -> false
    end
  end

  @doc """
  Sends a complete response on `stream`.
  """
  @spec respond(peer(), pos_integer(), 100..599, [{String.t(), String.t()}], binary()) ::
          :ok | {:error, term()}
  def respond(peer, stream, status, headers, body) do
    GenServer.call(peer, {:respond, stream, status, headers, body})
  end

  @doc """
  Sends response headers on `stream` and leaves the stream open.
  """
  @spec respond_headers(peer(), pos_integer(), 100..599, [{String.t(), String.t()}]) ::
          :ok | {:error, term()}
  def respond_headers(peer, stream, status, headers) do
    GenServer.call(peer, {:respond_headers, stream, status, headers})
  end

  @doc """
  Sends GOAWAY naming the last stream the server processes.
  """
  @spec goaway(peer(), non_neg_integer(), atom(), binary()) :: :ok | {:error, term()}
  def goaway(peer, last_stream, error_code, debug \\ "") do
    GenServer.call(peer, {:goaway, last_stream, error_code, debug})
  end

  @doc """
  Sends RST_STREAM on `stream`.
  """
  @spec reset(peer(), pos_integer(), atom()) :: :ok | {:error, term()}
  def reset(peer, stream, error_code), do: GenServer.call(peer, {:reset, stream, error_code})

  @doc """
  Sends PING with an 8 octet `opaque` value.
  """
  @spec ping(peer(), <<_::64>>) :: :ok | {:error, term()}
  def ping(peer, opaque), do: GenServer.call(peer, {:ping, opaque})

  @doc """
  Sends PING acknowledging `opaque`.
  """
  @spec pong(peer(), <<_::64>>) :: :ok | {:error, term()}
  def pong(peer, opaque), do: GenServer.call(peer, {:pong, opaque})

  @doc """
  Sends SETTINGS.
  """
  @spec settings(peer(), keyword(non_neg_integer())) :: :ok | {:error, term()}
  def settings(peer, settings), do: GenServer.call(peer, {:settings, settings})

  @doc """
  Sends WINDOW_UPDATE on `stream`. Stream 0 is the connection.
  """
  @spec window_update(peer(), non_neg_integer(), pos_integer()) :: :ok | {:error, term()}
  def window_update(peer, stream, increment) do
    GenServer.call(peer, {:window_update, stream, increment})
  end

  @doc """
  Turns answering client PING frames on or off.
  """
  @spec auto_pong(peer(), boolean()) :: :ok
  def auto_pong(peer, enabled?), do: GenServer.call(peer, {:auto_pong, enabled?})

  @doc """
  Stops reading from the socket. What the client sends stays in the socket's
  buffers until `resume/1`.
  """
  @spec pause(peer()) :: :ok | {:error, term()}
  def pause(peer), do: GenServer.call(peer, :pause)

  @doc """
  Reads from the socket again after `pause/1`.
  """
  @spec resume(peer()) :: :ok | {:error, term()}
  def resume(peer), do: GenServer.call(peer, :resume)

  @doc """
  Closes the socket without sending GOAWAY.
  """
  @spec close(peer()) :: :ok
  def close(peer), do: GenServer.call(peer, :close)

  @doc false
  def start_link({owner, opts}), do: GenServer.start_link(__MODULE__, {owner, opts})

  @impl GenServer
  def init({owner, opts}) do
    {:ok,
     %__MODULE__{
       owner: owner,
       settings: Keyword.get(opts, :settings, []),
       auto_pong: Keyword.get(opts, :auto_pong, true),
       replenish: Keyword.get(opts, :replenish, true),
       decode_table: HPAX.new(@header_table_size),
       encode_table: HPAX.new(@header_table_size)
     }}
  end

  @impl GenServer
  def handle_call({:serve, transport, socket}, _from, state) do
    announced = settings_frame(state.settings)
    :ok = transport.send(socket, announced)
    state = %{state | transport: transport, socket: socket}
    :ok = activate(state)

    {:reply, :ok, state}
  end

  def handle_call(:close, _from, %{socket: nil} = state), do: {:reply, :ok, state}

  def handle_call(_command, _from, %{socket: nil} = state) do
    {:reply, {:error, :closed}, state}
  end

  def handle_call(:tls, _from, %{transport: :ssl} = state) do
    {:ok, protocol} = :ssl.negotiated_protocol(state.socket)

    certificate =
      case :ssl.peercert(state.socket) do
        {:ok, der} -> der
        {:error, :no_peercert} -> nil
      end

    {:reply, %{protocol: protocol, certificate: certificate}, state}
  end

  def handle_call({:respond, stream, status, headers, body}, _from, state) do
    {block, state} = header_block(state, status, headers)
    frames = response_frames(stream, block, body)

    {:reply, state.transport.send(state.socket, frames), state}
  end

  def handle_call({:respond_headers, stream, status, headers}, _from, state) do
    {block, state} = header_block(state, status, headers)
    frame = encode(@headers, @end_headers, stream, block)

    {:reply, state.transport.send(state.socket, frame), state}
  end

  def handle_call({:goaway, last_stream, error_code, debug}, _from, state) do
    code = error_number(error_code)
    frame = encode(@goaway, 0, 0, <<0::1, last_stream::31, code::32, debug::binary>>)

    {:reply, state.transport.send(state.socket, frame), state}
  end

  def handle_call({:reset, stream, error_code}, _from, state) do
    code = error_number(error_code)
    frame = encode(@rst_stream, 0, stream, <<code::32>>)

    {:reply, state.transport.send(state.socket, frame), state}
  end

  def handle_call({:ping, opaque}, _from, state) do
    {:reply, state.transport.send(state.socket, encode(@ping, 0, 0, opaque)), state}
  end

  def handle_call({:pong, opaque}, _from, state) do
    {:reply, state.transport.send(state.socket, encode(@ping, @ack, 0, opaque)), state}
  end

  def handle_call({:settings, settings}, _from, state) do
    {:reply, state.transport.send(state.socket, settings_frame(settings)), state}
  end

  def handle_call({:window_update, stream, increment}, _from, state) do
    frame = encode(@window_update, 0, stream, <<0::1, increment::31>>)

    {:reply, state.transport.send(state.socket, frame), state}
  end

  def handle_call({:auto_pong, enabled?}, _from, state) do
    {:reply, :ok, %{state | auto_pong: enabled?}}
  end

  def handle_call(:pause, _from, state) do
    {:reply, passivate(state), %{state | paused?: true}}
  end

  def handle_call(:resume, _from, state) do
    resumed = %{state | paused?: false}

    {:reply, activate(resumed), resumed}
  end

  def handle_call(:close, _from, state) do
    :ok = state.transport.close(state.socket)

    {:reply, :ok, %{state | socket: nil}}
  end

  @impl GenServer
  def handle_info({tag, socket, bytes}, %{socket: socket} = state) when tag in [:tcp, :ssl] do
    state = consume(%{state | buffer: state.buffer <> bytes})
    _ = activate(state)

    {:noreply, state}
  end

  def handle_info({closed, socket}, %{socket: socket} = state)
      when closed in [:tcp_closed, :ssl_closed] do
    {:noreply, notify(%{state | socket: nil}, :closed, nil)}
  end

  def handle_info({failed, socket, _reason}, %{socket: socket} = state)
      when failed in [:tcp_error, :ssl_error] do
    {:noreply, notify(%{state | socket: nil}, :closed, nil)}
  end

  def handle_info(_stale, state), do: {:noreply, state}

  defp consume(%{preface?: false, buffer: @preface <> rest} = state) do
    consume(%{state | preface?: true, buffer: rest})
  end

  defp consume(%{preface?: false} = state), do: state

  defp consume(
         %{
           buffer:
             <<length::24, type::8, flags::8, _reserved::1, stream::31,
               payload::binary-size(length), rest::binary>>
         } = state
       ) do
    %{state | buffer: rest}
    |> received(type, flags, stream, payload)
    |> consume()
  end

  defp consume(state), do: state

  defp received(state, @settings, flags, 0, _params) when (flags &&& @ack) == @ack do
    notify(state, :settings_ack, nil)
  end

  defp received(state, @settings, _flags, 0, params) do
    announced =
      for <<id::16, value::32 <- params>> do
        name = Map.get(@setting_names, id, id)

        {name, value}
      end

    state
    |> notify(:settings, announced)
    |> transmit(encode(@settings, @ack, 0, <<>>))
  end

  defp received(state, @ping, flags, 0, opaque) when (flags &&& @ack) == @ack do
    notify(state, :pong, opaque)
  end

  defp received(%{auto_pong: true} = state, @ping, _flags, 0, opaque) do
    state
    |> notify(:ping, opaque)
    |> transmit(encode(@ping, @ack, 0, opaque))
  end

  defp received(state, @ping, _flags, 0, opaque), do: notify(state, :ping, opaque)

  defp received(state, type, flags, stream, fragment) when type in [@headers, @continuation] do
    open = Map.get(state.streams, stream, @unopened)
    ended? = open.ended? or (type == @headers and set?(flags, @end_stream))
    open = %{open | block: open.block <> fragment, ended?: ended?}

    decode_block(state, stream, open, set?(flags, @end_headers))
  end

  defp received(state, @data, flags, stream, chunk) do
    open = Map.fetch!(state.streams, stream)
    open = %{open | body: open.body <> chunk, ended?: set?(flags, @end_stream)}

    state
    |> replenish(byte_size(chunk))
    |> settle(stream, open)
  end

  defp received(state, @rst_stream, _flags, stream, <<code::32>>) do
    %{state | streams: Map.delete(state.streams, stream)}
    |> notify(:reset, {stream, error_name(code)})
  end

  defp received(state, @goaway, _flags, 0, <<_reserved::1, last::31, code::32, debug::binary>>) do
    notify(state, :goaway, {last, error_name(code), debug})
  end

  defp received(state, @window_update, _flags, stream, <<_reserved::1, increment::31>>) do
    notify(state, :window_update, {stream, increment})
  end

  defp received(state, _type, _flags, _stream, _payload), do: state

  defp decode_block(state, stream, open, false) do
    %{state | streams: Map.put(state.streams, stream, open)}
  end

  defp decode_block(state, stream, open, true) do
    {:ok, headers, table} = HPAX.decode(open.block, state.decode_table)

    settle(%{state | decode_table: table}, stream, %{open | headers: headers, block: <<>>})
  end

  defp settle(state, stream, %{ended?: true} = open) do
    %{state | streams: Map.delete(state.streams, stream)}
    |> notify(:request, %{stream: stream, headers: open.headers, body: open.body})
  end

  defp settle(state, stream, open) do
    %{state | streams: Map.put(state.streams, stream, open)}
  end

  defp replenish(%{replenish: true} = state, size) when size > 0 do
    transmit(state, encode(@window_update, 0, 0, <<0::1, size::31>>))
  end

  defp replenish(state, _size), do: state

  defp header_block(state, status, headers) do
    status_text = Integer.to_string(status)
    {block, table} = HPAX.encode(:store, [{":status", status_text} | headers], state.encode_table)

    {block, %{state | encode_table: table}}
  end

  defp response_frames(stream, block, "") do
    encode(@headers, @end_headers ||| @end_stream, stream, block)
  end

  defp response_frames(stream, block, body) do
    [encode(@headers, @end_headers, stream, block), encode(@data, @end_stream, stream, body)]
  end

  defp settings_frame(settings) do
    params = for {name, value} <- settings, do: <<Map.fetch!(@setting_ids, name)::16, value::32>>

    encode(@settings, 0, 0, params)
  end

  defp encode(type, flags, stream, payload) do
    length = IO.iodata_length(payload)

    [<<length::24, type::8, flags::8, 0::1, stream::31>>, payload]
  end

  defp set?(flags, flag), do: (flags &&& flag) == flag

  defp error_number(name), do: Enum.find_index(@error_codes, &(&1 == name))

  defp error_name(number), do: Enum.at(@error_codes, number, :unknown)

  defp transmit(state, frames) do
    _ = state.transport.send(state.socket, frames)

    state
  end

  defp activate(%{paused?: true}), do: :ok
  defp activate(%{transport: :gen_tcp, socket: socket}), do: :inet.setopts(socket, active: :once)
  defp activate(%{transport: :ssl, socket: socket}), do: :ssl.setopts(socket, active: :once)

  defp passivate(%{transport: :gen_tcp, socket: socket}), do: :inet.setopts(socket, active: false)
  defp passivate(%{transport: :ssl, socket: socket}), do: :ssl.setopts(socket, active: false)

  defp notify(state, kind, detail) do
    send(state.owner, {__MODULE__, self(), kind, detail})

    state
  end
end
