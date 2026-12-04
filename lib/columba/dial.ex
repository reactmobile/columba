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
  Returns the cause of a dial that crashed: its kind and the names in what
  it crashed with.

  An exit out of `:ssl` carries the terms `:ssl` crashed on, among them the
  bytes of a key that fails to decode. The cause keeps tags, exception
  modules, the first stack frame and the call an exit names.
  """
  @spec crash(:error | :exit | :throw, term(), Exception.stacktrace()) ::
          {:error | :exit | :throw, term()}
  def crash(:error, reason, stacktrace), do: {:error, outline({reason, stacktrace})}
  def crash(kind, reason, _stacktrace), do: {kind, outline(reason)}

  defp outline(reason) when is_atom(reason), do: reason
  defp outline(%{__exception__: true, __struct__: module}), do: module

  defp outline({reason, {module, function, arguments}})
       when is_atom(module) and is_atom(function) and is_list(arguments) do
    inner = outline(reason)
    arity = length(arguments)

    {inner, {module, function, arity}}
  end

  defp outline({reason, [{module, function, arity, _location} | _frames]})
       when is_atom(module) and is_atom(function) do
    inner = outline(reason)
    count = count(arity)

    {inner, {module, function, count}}
  end

  defp outline(tagged) when is_tuple(tagged) and is_atom(elem(tagged, 0)), do: elem(tagged, 0)
  defp outline(_other), do: :unknown

  defp count(arity) when is_integer(arity), do: arity
  defp count(arguments) when is_list(arguments), do: length(arguments)
  defp count(_other), do: nil

  @doc """
  Returns whether every `{type, der}` key in the socket options decodes as
  its type: the key under `:key` and the one of each `:certs_keys` pair.

  `:ssl` decodes such a key with `:public_key.der_decode/2` while it
  connects, and exits with the decoder's error when the decode fails. That
  error can carry bytes of the key.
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
