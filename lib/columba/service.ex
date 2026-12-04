defmodule Columba.Service do
  @moduledoc false

  alias Columba.Error
  alias Columba.Receipt

  @type headers :: [{String.t(), String.t()}]
  @type request :: {path :: String.t(), headers(), body :: iodata()}

  @doc """
  Builds the POST request that carries one notification. The push adds the
  pool's `authorization` header to it.

  Returns `{:error, field}` when `notification` is invalid. `field` names the
  field at fault, and is `nil` for an unrecognized term.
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
  implementation and for an invalid UTF-8 binary. `encode/1` returns `:error`
  for both.
  """
  @spec encode(term()) :: {:ok, iodata()} | :error
  def encode(body) do
    encoded = JSON.encode_to_iodata!(body)

    {:ok, encoded}
  rescue
    _exception -> :error
  end
end
