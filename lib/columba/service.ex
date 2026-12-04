defmodule Columba.Service do
  @moduledoc false

  alias Columba.Error
  alias Columba.Receipt

  @type headers :: [{String.t(), String.t()}]
  @type request :: {path :: String.t(), headers(), body :: iodata()}

  @doc """
  Builds the POST request that carries one notification. The push adds the
  pool's `authorization` header to it.

  Answers `{:error, field}` for a notification the service has no request
  for. `field` names the field at fault, and is `nil` for a term that is no
  notification of the service.
  """
  @callback request(notification :: term(), config :: map()) ::
              {:ok, request()} | {:error, field :: atom() | nil}

  @doc """
  Reads a complete response as a receipt or an error.
  """
  @callback response(status :: 100..599, headers(), body :: binary()) ::
              {:ok, Receipt.t()} | {:error, Error.t()}

  @doc """
  Encodes a request body as JSON.

  `JSON.encode_to_iodata!/1` raises for a term without a `JSON.Encoder`
  implementation and for a binary that is no UTF-8. Both answer `:error`.
  """
  @spec encode(term()) :: {:ok, iodata()} | :error
  def encode(body) do
    encoded = JSON.encode_to_iodata!(body)

    {:ok, encoded}
  rescue
    _exception -> :error
  end
end
