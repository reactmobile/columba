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
end
