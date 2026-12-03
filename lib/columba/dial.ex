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
end
