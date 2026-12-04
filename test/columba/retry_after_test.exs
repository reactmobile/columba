defmodule Columba.RetryAfterTest do
  use ExUnit.Case, async: true

  alias Columba.RetryAfter

  defp unix(text) do
    {:ok, moment, 0} = DateTime.from_iso8601(text)

    DateTime.to_unix(moment)
  end

  describe "wait_ms/2 with a delay in seconds" do
    test "reads RFC 9110's 120 as two minutes" do
      assert RetryAfter.wait_ms("120", unix("2026-12-03T00:00:00Z")) == {:ok, 120_000}
    end

    test "reads zero as no wait" do
      assert RetryAfter.wait_ms("0", unix("2026-12-03T00:00:00Z")) == {:ok, 0}
    end

    for value <- ["", "soon", "-5", "+5", "1.5", "12 ", " 12", "0x10"] do
      test "refuses #{inspect(value)}" do
        assert RetryAfter.wait_ms(unquote(value), unix("2026-12-03T00:00:00Z")) == :error
      end
    end
  end

  describe "wait_ms/2 with an HTTP-date" do
    test "reads RFC 9110's example as the time left until it" do
      now = unix("1999-12-31T23:57:59Z")

      assert RetryAfter.wait_ms("Fri, 31 Dec 1999 23:59:59 GMT", now) == {:ok, 120_000}
    end

    for date <- [
          "Sun, 06 Nov 1994 08:49:37 GMT",
          "Sunday, 06-Nov-94 08:49:37 GMT",
          "Sun Nov  6 08:49:37 1994"
        ] do
      test "reads #{date} as the same instant" do
        now = unix("1994-11-06T08:49:27Z")

        assert RetryAfter.wait_ms(unquote(date), now) == {:ok, 10_000}
      end
    end

    test "reads an asctime date with a two-digit day" do
      now = unix("1994-11-16T08:49:27Z")

      assert RetryAfter.wait_ms("Wed Nov 16 08:49:37 1994", now) == {:ok, 10_000}
    end

    test "counts a leap second" do
      now = unix("2016-12-31T23:59:50Z")

      assert RetryAfter.wait_ms("Sat, 31 Dec 2016 23:59:60 GMT", now) == {:ok, 10_000}
    end

    test "reads a two-digit year up to fifty years ahead as this century's" do
      now = unix("2026-12-03T00:00:00Z")

      assert RetryAfter.wait_ms("Thursday, 03-Dec-26 00:01:00 GMT", now) == {:ok, 60_000}
      assert {:ok, _wait} = RetryAfter.wait_ms("Thursday, 03-Dec-76 00:00:00 GMT", now)
    end

    test "reads a two-digit year more than fifty years ahead as the last century's" do
      now = unix("2026-12-03T00:00:00Z")

      assert RetryAfter.wait_ms("Friday, 04-Dec-76 00:00:00 GMT", now) == :error
      assert RetryAfter.wait_ms("Saturday, 01-Jan-77 00:00:00 GMT", now) == :error
    end

    test "refuses a date at or before now" do
      now = unix("2026-12-03T00:00:00Z")

      assert RetryAfter.wait_ms("Sun, 06 Nov 1994 08:49:37 GMT", now) == :error
      assert RetryAfter.wait_ms("Thu, 03 Dec 2026 00:00:00 GMT", now) == :error
    end

    for date <- [
          "Sun, 06 Nov 1994 08:49:37 UTC",
          "Sun, 6 Nov 1994 08:49:37 GMT",
          "Sun, 31 Feb 2027 08:49:37 GMT",
          "Sun, 06 Nov 2027 24:00:00 GMT",
          "Sun, 06 Nov 2027 08:60:00 GMT",
          "Sun, 06 Nov 2027 08:49:61 GMT",
          "Sun, 06 Foo 2027 08:49:37 GMT",
          "Sun, 06 Nov 20x7 08:49:37 GMT",
          "Sunday, 06-Nov-2027 08:49:37 GMT",
          "Sun Nov 6 08:49:37 2027",
          "2027-11-06T08:49:37Z"
        ] do
      test "refuses #{date}" do
        assert RetryAfter.wait_ms(unquote(date), unix("2026-12-03T00:00:00Z")) == :error
      end
    end
  end
end
