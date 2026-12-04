defmodule Columba.BackoffTest do
  use ExUnit.Case, async: true

  alias Columba.Backoff

  test "delay_ms/3 is zero for zero or one failure" do
    assert Backoff.delay_ms(0, 100, 1_000) == 0
    assert Backoff.delay_ms(1, 100, 1_000) == 0
  end

  test "delay_ms/3 draws from the upper half of a ceiling that doubles per failure" do
    for {failures, ceiling} <- [{2, 100}, {3, 200}, {4, 400}, {5, 800}] do
      delays = for _draw <- 1..200, do: Backoff.delay_ms(failures, 100, 1_000)

      assert Enum.min(delays) >= div(ceiling, 2)
      assert Enum.max(delays) <= ceiling
    end
  end

  test "delay_ms/3 stops growing at the longest delay" do
    delays = for failures <- 6..200, do: Backoff.delay_ms(failures, 100, 1_000)

    assert Enum.min(delays) >= 500
    assert Enum.max(delays) <= 1_000
  end

  test "wait_ms/2 is the given wait when the previous wait is zero" do
    assert Backoff.wait_ms(1_000, 0) == 1_000
    assert Backoff.wait_ms(0, 0) == 0
  end

  test "wait_ms/2 is at least twice the previous wait" do
    assert Backoff.wait_ms(1_000, 1_000) == 2_000
    assert Backoff.wait_ms(0, 2_000) == 4_000
    assert Backoff.wait_ms(7_000, 1_000) == 7_000
  end

  test "jitter_ms/1 lengthens a wait by up to a quarter" do
    waits = for _draw <- 1..200, do: Backoff.jitter_ms(1_000)
    distinct = Enum.uniq(waits)

    assert Enum.min(waits) >= 1_000
    assert Enum.max(waits) <= 1_250
    assert length(distinct) > 1
  end

  test "jitter_ms/1 leaves a zero wait at zero" do
    assert Backoff.jitter_ms(0) == 0
  end

  test "delay_ms/3 varies between draws" do
    delays = for _draw <- 1..50, uniq: true, do: Backoff.delay_ms(5, 100, 1_000)

    assert length(delays) > 1
  end
end
