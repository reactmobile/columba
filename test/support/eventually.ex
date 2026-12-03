defmodule Columba.Eventually do
  @moduledoc """
  Polling for a condition another process brings about.
  """

  @poll_interval_ms 5

  @doc """
  Polls `condition` until it returns a truthy value, and fails the test after
  `attempts` polls.
  """
  @spec wait_until((-> as_boolean(term())), non_neg_integer()) :: :ok
  def wait_until(condition, attempts \\ 400)

  def wait_until(_condition, 0) do
    raise ExUnit.AssertionError, message: "the awaited condition never came true"
  end

  def wait_until(condition, attempts) do
    if condition.() do
      :ok
    else
      Process.sleep(@poll_interval_ms)
      wait_until(condition, attempts - 1)
    end
  end
end
