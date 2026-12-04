defmodule Columba.Router do
  @moduledoc false

  alias Columba.Connection

  @doc """
  Picks the connection to carry the next request.

  Connections in `tried` are skipped while any untried entry is present.

  Connections rank in this order:

    * ready with spare stream capacity
    * idle or validating
    * ready and saturated
    * connecting
    * backing off
    * draining

  Within a rank the least loaded comes first, and ties are broken at
  random.
  """
  @spec pick([{pid(), Connection.entry()}], [pid()]) :: pid() | nil
  def pick(entries, tried) do
    entries
    |> untried(tried)
    |> best()
  end

  defp untried(entries, tried) do
    case Enum.reject(entries, fn {connection, _entry} -> connection in tried end) do
      [] -> entries
      untried -> untried
    end
  end

  defp best([]), do: nil

  defp best(entries) do
    {_rank, connections} =
      entries
      |> Enum.group_by(&rank/1, &elem(&1, 0))
      |> Enum.min()

    Enum.random(connections)
  end

  defp rank({_connection, {status, load, capacity}}), do: {tier(status, load, capacity), load}

  defp tier(:ready, load, capacity) when load < capacity, do: 0
  defp tier(status, _load, _capacity) when status in [:idle, :validating], do: 1
  defp tier(:ready, _load, _capacity), do: 2
  defp tier(:connecting, _load, _capacity), do: 3
  defp tier(:backoff, _load, _capacity), do: 4
  defp tier(:draining, _load, _capacity), do: 5
end
