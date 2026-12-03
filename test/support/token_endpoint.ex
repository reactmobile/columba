defmodule Columba.TokenEndpoint do
  @moduledoc """
  An HTTP/1.1 token endpoint for tests, served from the test process.
  """

  @type listener :: %{socket: :gen_tcp.socket(), port: :inet.port_number()}

  @doc """
  Listens on a loopback port. The calling process owns the socket.
  """
  @spec listen() :: listener()
  def listen do
    loopback = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
    {:ok, socket} = :gen_tcp.listen(0, loopback)
    {:ok, port} = :inet.port(socket)

    %{socket: socket, port: port}
  end

  @doc """
  Returns the token URI of a listener.
  """
  @spec uri(listener()) :: String.t()
  def uri(%{port: port}), do: "http://localhost:#{port}/token"

  @doc """
  Accepts one connection, answers its request with `status` and `body`, waits
  for the client to close and returns the request text.
  """
  @spec serve(listener(), 100..599, binary(), timeout()) :: String.t()
  def serve(%{socket: listen_socket}, status, body, timeout \\ 1_000) do
    {:ok, socket} = :gen_tcp.accept(listen_socket, timeout)
    request = recv(socket, "", timeout)
    length = byte_size(body)

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 #{status} Scripted\r\n",
        "content-type: application/json; charset=UTF-8\r\n",
        "content-length: #{length}\r\n\r\n",
        body
      ])

    {:error, :closed} = :gen_tcp.recv(socket, 0, timeout)

    request
  end

  defp recv(socket, received, timeout) do
    {:ok, bytes} = :gen_tcp.recv(socket, 0, timeout)
    received = received <> bytes

    with [head, body] <- String.split(received, "\r\n\r\n", parts: 2),
         [_match, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      received
    else
      _incomplete -> recv(socket, received, timeout)
    end
  end
end
