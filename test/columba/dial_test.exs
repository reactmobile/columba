defmodule Columba.DialTest do
  use ExUnit.Case, async: true

  alias Columba.Dial

  describe "reason/1" do
    for reason <- [:econnrefused, :nxdomain, :timeout, :closed] do
      test "passes #{inspect(reason)} on" do
        assert Dial.reason(unquote(reason)) == unquote(reason)
      end
    end

    test "passes a TLS alert on" do
      alert =
        {:tls_alert, {:unknown_ca, ~c"TLS client: received SERVER ALERT: Fatal - Unknown CA"}}

      assert Dial.reason(alert) == alert
    end

    test "names a refused option and leaves its value out" do
      assert Dial.reason({:options, {:key, "-----BEGIN PRIVATE KEY-----"}}) == {:options, :key}
      assert Dial.reason({:options, {:password, 42}}) == {:options, :password}
    end

    test "names a key file and leaves its decoded entries out" do
      entries = [
        {:PrivateKeyInfo, "first", :not_encrypted},
        {:PrivateKeyInfo, "second", :not_encrypted}
      ]

      assert Dial.reason({:options, {:keyfile, ~c"/etc/apns/key.pem", entries}}) ==
               {:options, :keyfile}
    end

    test "keeps the path and POSIX error of a file :ssl fails to read" do
      unread = {:options, {:certfile, ~c"/etc/apns/cert.pem", {:error, :enoent}}}

      assert Dial.reason(unread) == unread
    end

    test "leaves out refused options it finds no name for" do
      assert Dial.reason({:options, [key: "-----BEGIN PRIVATE KEY-----"]}) == {:options, :unknown}
    end
  end
end
