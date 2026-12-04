defmodule Columba.Crash do
  @moduledoc false

  @doc """
  Returns the cause of a crash as events and errors report it: its kind and
  the names in what it crashed with.

  A crash carries the terms it happened on. An exit out of `:ssl` carries
  the bytes of a key that fails to decode. The cause keeps tags, exception
  modules, the first stack frame and the call an exit names.
  """
  @spec names(:error | :exit | :throw, term(), Exception.stacktrace()) ::
          {:error | :exit | :throw, term()}
  def names(:error, reason, stacktrace), do: {:error, outline({reason, stacktrace})}
  def names(kind, reason, _stacktrace), do: {kind, outline(reason)}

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
