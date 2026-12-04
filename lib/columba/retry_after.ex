defmodule Columba.RetryAfter do
  @moduledoc false

  @months %{
    "Jan" => 1,
    "Feb" => 2,
    "Mar" => 3,
    "Apr" => 4,
    "May" => 5,
    "Jun" => 6,
    "Jul" => 7,
    "Aug" => 8,
    "Sep" => 9,
    "Oct" => 10,
    "Nov" => 11,
    "Dec" => 12
  }

  @epoch ~D[1970-01-01]
  @day_s 86_400
  @hour_s 3_600
  @minute_s 60

  defguardp is_digit(byte) when byte in ?0..?9

  @doc """
  Parses a `Retry-After` field value into a wait in milliseconds.

  `now` is the current time in seconds since the epoch.

  A delay in seconds converts to milliseconds. An HTTP-date in one of the three
  RFC 9110 section 5.6.7 formats yields the milliseconds remaining until that
  instant.

  Returns `:error` for any other value or for a date at or before `now`.
  """
  @spec wait_ms(String.t(), integer()) :: {:ok, non_neg_integer()} | :error
  def wait_ms(<<first, _rest::binary>> = value, _now) when is_digit(first) do
    case Integer.parse(value) do
      {seconds, ""} -> {:ok, :timer.seconds(seconds)}
      _trailing -> :error
    end
  end

  def wait_ms(value, now) when is_binary(value) do
    value
    |> http_date(now)
    |> remaining(now)
  end

  defp remaining({:ok, moment}, now) when moment > now, do: {:ok, :timer.seconds(moment - now)}
  defp remaining(_passed, _now), do: :error

  defp http_date(value, now) do
    with :error <- imf_fixdate(value),
         :error <- asctime_date(value) do
      rfc850_date(value, now)
    end
  end

  defp imf_fixdate(
         <<_name::binary-3, ", ", day::binary-2, " ", month::binary-3, " ", year::binary-4, " ",
           time::binary-8, " GMT">>
       ) do
    year
    |> four()
    |> moment(month, day, time)
  end

  defp imf_fixdate(_other), do: :error

  defp asctime_date(
         <<_name::binary-3, " ", month::binary-3, " ", day::binary-2, " ", time::binary-8, " ",
           year::binary-4>>
       ) do
    day = zero_padded(day)

    year
    |> four()
    |> moment(month, day, time)
  end

  defp asctime_date(_other), do: :error

  defp rfc850_date(value, now) do
    case String.split(value, ", ", parts: 2) do
      [
        _name,
        <<day::binary-2, "-", month::binary-3, "-", year::binary-2, " ", time::binary-8, " GMT">>
      ] ->
        year
        |> two()
        |> recent(month, day, time, now)

      _other ->
        :error
    end
  end

  # RFC 9110 section 5.6.7 interprets a two-digit year more than 50 years
  # ahead as the most recent past year with those digits.
  defp recent({:ok, digits}, month, day, time, now) do
    horizon =
      now
      |> DateTime.from_unix!()
      |> DateTime.shift(year: 50)

    behind = Integer.mod(horizon.year - digits, 100)
    latest = horizon.year - behind
    limit = DateTime.to_unix(horizon)

    case instant(latest, month, day, time) do
      {:ok, moment} when moment > limit -> instant(latest - 100, month, day, time)
      within -> within
    end
  end

  defp recent(:error, _month, _day, _time, _now), do: :error

  defp moment({:ok, year}, month, day, time), do: instant(year, month, day, time)
  defp moment(:error, _month, _day, _time), do: :error

  defp instant(year, month, day, time) do
    with {:ok, month} <- Map.fetch(@months, month),
         {:ok, day} <- two(day),
         {:ok, date} <- Date.new(year, month, day),
         {:ok, seconds} <- time_of_day(time) do
      days = Date.diff(date, @epoch)

      {:ok, days * @day_s + seconds}
    else
      _invalid -> :error
    end
  end

  defp time_of_day(<<hour::binary-2, ":", minute::binary-2, ":", second::binary-2>>) do
    with {:ok, hour} when hour < 24 <- two(hour),
         {:ok, minute} when minute < 60 <- two(minute),
         {:ok, second} when second <= 60 <- two(second) do
      {:ok, hour * @hour_s + minute * @minute_s + second}
    else
      _invalid -> :error
    end
  end

  defp time_of_day(_other), do: :error

  defp zero_padded(<<" ", ones>>), do: <<?0, ones>>
  defp zero_padded(day), do: day

  defp two(<<tens, ones>>) when is_digit(tens) and is_digit(ones) do
    {:ok, (tens - ?0) * 10 + ones - ?0}
  end

  defp two(_other), do: :error

  defp four(<<high::binary-2, low::binary-2>>) do
    with {:ok, high} <- two(high),
         {:ok, low} <- two(low) do
      {:ok, high * 100 + low}
    end
  end
end
