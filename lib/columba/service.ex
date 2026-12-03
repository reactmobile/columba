defmodule Columba.Service do
  @moduledoc false

  alias Columba.Error
  alias Columba.Receipt

  @type headers :: [{String.t(), String.t()}]
  @type request :: {path :: String.t(), headers(), body :: iodata()}

  @doc """
  Builds the POST request that carries one notification.

  `authorization` is the pool's current `authorization` header value, or `nil`
  on a connection that authenticates by certificate.
  """
  @callback request(notification :: struct(), config :: map(), authorization :: String.t() | nil) ::
              request()

  @doc """
  Reads a complete response as a receipt or an error.
  """
  @callback response(status :: 100..599, headers(), body :: binary()) ::
              {:ok, Receipt.t()} | {:error, Error.t()}
end
