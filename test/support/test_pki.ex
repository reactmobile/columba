defmodule Columba.TestPKI do
  @moduledoc """
  Certificates for TLS tests: a server chain for `localhost` and
  `*.columba.test`, and a client chain, each under its own root.
  """

  @subject_alt_name {2, 5, 29, 17}
  @server_names [dNSName: ~c"localhost", dNSName: ~c"*.columba.test"]
  @served {:Extension, @subject_alt_name, false, @server_names}
  @key [key: {:namedCurve, :secp256r1}, digest: :sha256]

  @type t :: %{server: keyword(), client: keyword()}

  @doc """
  Generates both chains.

  `server` holds the `:ssl` options for a server that trusts the client's
  root: `:cert`, `:key` and `:cacerts`. `client` holds the same for a
  client that trusts the server's root.
  """
  @spec generate() :: t()
  def generate do
    server_peer = Keyword.put(@key, :extensions, [@served])

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: @key, intermediates: [], peer: server_peer},
        client_chain: %{root: @key, intermediates: [], peer: @key}
      })

    %{server: server, client: client}
  end
end
