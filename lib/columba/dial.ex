defmodule Columba.Dial do
  @moduledoc false

  @doc """
  Returns the cause of a failed dial as events and errors report it.

  `:ssl` returns a refused option with its value, and a key file with its
  decoded entries. Such a cause becomes `{:options, name}`.

  A file `:ssl` fails to read keeps its path and POSIX error.
  """
  @spec reason(term()) :: term()
  def reason({:options, refused}), do: {:options, option(refused)}
  def reason(reason), do: reason

  defp option({_name, _path, {:error, posix}} = unread) when is_atom(posix), do: unread
  defp option(refused) when is_atom(elem(refused, 0)), do: elem(refused, 0)
  defp option(_other), do: :unknown

  @doc """
  Returns whether every `{type, der}` key in the socket options decodes as
  its type: the `:key` option and the `:key` entry in each `:certs_keys` map.

  `:ssl` decodes such a key with `:public_key.der_decode/2` while connecting
  and exits with the decoder's error when decoding fails. That error can
  carry bytes of the key.
  """
  @spec keys_decode?(term()) :: boolean()
  def keys_decode?(ssl_options) do
    ssl_options
    |> inline_keys()
    |> Enum.all?(&decodes?/1)
  end

  defp inline_keys([{:key, key} | options]) do
    rest = inline_keys(options)

    [key | rest]
  end

  defp inline_keys([{:certs_keys, pairs} | options]) do
    paired = inline_keys(pairs)
    rest = inline_keys(options)

    paired ++ rest
  end

  defp inline_keys([%{key: key} | pairs]) do
    rest = inline_keys(pairs)

    [key | rest]
  end

  defp inline_keys([_other | rest]), do: inline_keys(rest)
  defp inline_keys(_end), do: []

  defp decodes?({type, der}) do
    :public_key.der_decode(type, der)

    true
  rescue
    _exception -> false
  end

  defp decodes?(_other), do: true
end
