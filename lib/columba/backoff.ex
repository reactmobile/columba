defmodule Columba.Backoff do
  @moduledoc false

  @max_doublings 16

  @doc """
  Returns how long to wait before the attempt that follows `failures`
  consecutive failures, in milliseconds.

  Returns `0` for `failures <= 1`. At `2` failures, a ceiling begins at
  `shortest`, doubles on each further failure (at most 16 times), and caps at
  `longest`.

  The wait is chosen uniformly from half that ceiling (rounded down) to the
  ceiling, inclusive.
  """
  @spec delay_ms(non_neg_integer(), pos_integer(), pos_integer()) :: non_neg_integer()
  def delay_ms(failures, _shortest, _longest) when failures <= 1, do: 0

  def delay_ms(failures, shortest, longest) do
    doublings = min(failures - 2, @max_doublings)
    ceiling = min(shortest * Integer.pow(2, doublings), longest)
    floor = div(ceiling, 2)

    floor + :rand.uniform(ceiling - floor + 1) - 1
  end

  @doc """
  Returns how long to wait before posting again after an unavailable
  verdict, in milliseconds.

  `named` is the wait the service names. `previous` is the wait before the
  last post, zero before the first one. The result is the longer of `named`
  and twice `previous`.
  """
  @spec wait_ms(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def wait_ms(named, previous), do: max(named, 2 * previous)

  @doc """
  Returns `wait` plus a random integer from `0` to a quarter of `wait`
  (rounded down), in milliseconds.
  """
  @spec jitter_ms(non_neg_integer()) :: non_neg_integer()
  def jitter_ms(wait) do
    quarter = div(wait, 4)

    wait + :rand.uniform(quarter + 1) - 1
  end
end
