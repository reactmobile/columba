defmodule Columba.RouterTest do
  use ExUnit.Case, async: true

  alias Columba.Router

  defp connection, do: spawn(fn -> :ok end)

  test "pick/2 returns nil when no connection is registered" do
    assert Router.pick([], []) == nil
  end

  test "pick/2 prefers a ready connection with spare capacity over every other state" do
    ready = connection()

    others =
      for status <- [:idle, :validating, :connecting, :backoff, :draining] do
        {connection(), {status, 0, 100}}
      end

    saturated = {connection(), {:ready, 100, 100}}
    entries = Enum.shuffle([{ready, {:ready, 99, 100}}, saturated | others])

    assert Router.pick(entries, []) == ready
  end

  test "pick/2 takes the least loaded of the ready connections" do
    light = connection()
    entries = [{connection(), {:ready, 5, 100}}, {light, {:ready, 2, 100}}]

    assert Router.pick(entries, []) == light
  end

  test "pick/2 spreads equal choices at random" do
    first = connection()
    second = connection()
    entries = [{first, {:ready, 0, 100}}, {second, {:ready, 0, 100}}]

    picks = for _pick <- 1..200, uniq: true, do: Router.pick(entries, [])

    assert Enum.sort(picks) == Enum.sort([first, second])
  end

  test "pick/2 ranks the states that hold a request back" do
    ranked =
      [
        {:idle, 0, 100},
        {:ready, 100, 100},
        {:connecting, 0, 0},
        {:backoff, 0, 0},
        {:draining, 0, 100}
      ]

    entries = for entry <- ranked, do: {connection(), entry}

    picked_in_order =
      Enum.map(0..4, fn skipped ->
        entries
        |> Enum.drop(skipped)
        |> Enum.shuffle()
        |> Router.pick([])
      end)

    assert picked_in_order == Enum.map(entries, &elem(&1, 0))
  end

  test "pick/2 treats a validating connection as an idle one" do
    validating = connection()
    entries = [{connection(), {:idle, 3, 100}}, {validating, {:validating, 1, 100}}]

    assert Router.pick(entries, []) == validating
  end

  test "pick/2 passes over the connections already tried" do
    tried = connection()
    fallback = connection()
    entries = [{tried, {:ready, 0, 100}}, {fallback, {:backoff, 0, 0}}]

    assert Router.pick(entries, [tried]) == fallback
  end

  test "pick/2 starts over once every connection has been tried" do
    ready = connection()
    backing_off = connection()
    entries = [{ready, {:ready, 0, 100}}, {backing_off, {:backoff, 0, 0}}]

    assert Router.pick(entries, [ready, backing_off]) == ready
  end
end
