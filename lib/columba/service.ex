defmodule Columba.Service do
  @moduledoc false

  alias Columba.Error
  alias Columba.Receipt

  @type headers :: [{String.t(), String.t()}]
  @type request :: {path :: String.t(), headers(), body :: iodata()}

  @doc """
  Builds the POST request that carries one notification. The push adds the
  pool's `authorization` header to it.

  Raises `ArgumentError`, with a message that leaves the value out, for a
  notification the service has no request for.
  """
  @callback request(notification :: struct(), config :: map()) :: request()

  @doc """
  Reads a complete response as a receipt or an error.
  """
  @callback response(status :: 100..599, headers(), body :: binary()) ::
              {:ok, Receipt.t()} | {:error, Error.t()}
end
