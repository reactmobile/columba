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

    test "names the :keyfile option and leaves its path and decoded entries out" do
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

  describe "keys_decode?/1" do
    setup do
      key = :public_key.generate_key({:namedCurve, :secp256r1})
      sec1 = :public_key.der_encode(:ECPrivateKey, key)
      pkcs8 = :public_key.der_encode(:PrivateKeyInfo, key)

      %{sec1: sec1, pkcs8: pkcs8}
    end

    test "is true for options without an inline key" do
      assert Dial.keys_decode?([])
      assert Dial.keys_decode?(certfile: "cert.pem", keyfile: "key.pem")
    end

    test "is true for DER that decodes as its type", %{sec1: sec1, pkcs8: pkcs8} do
      pairs = [%{key: {:ECPrivateKey, sec1}}, %{keyfile: "key.pem"}]

      assert Dial.keys_decode?(key: {:ECPrivateKey, sec1})
      assert Dial.keys_decode?(key: {:PrivateKeyInfo, pkcs8})
      assert Dial.keys_decode?(certs_keys: pairs)
    end

    test "is false for DER of another type", %{sec1: sec1, pkcs8: pkcs8} do
      refute Dial.keys_decode?(key: {:PrivateKeyInfo, sec1})
      refute Dial.keys_decode?(key: {:RSAPrivateKey, sec1})
      refute Dial.keys_decode?(key: {:ECPrivateKey, pkcs8})
    end

    test "is false for non-DER key values" do
      refute Dial.keys_decode?(key: {:ECPrivateKey, "-----BEGIN EC PRIVATE KEY-----"})
      refute Dial.keys_decode?(key: {:ECPrivateKey, ~c"a charlist"})
    end

    test "is false for a type :public_key has no decoder for", %{sec1: sec1} do
      refute Dial.keys_decode?(key: {:NoSuchType, sec1})
      refute Dial.keys_decode?(key: {"ECPrivateKey", sec1})
    end

    test "is false for an undecodable key in :certs_keys", %{sec1: sec1} do
      pairs = [%{key: {:ECPrivateKey, sec1}}, %{key: {:PrivateKeyInfo, sec1}}]

      refute Dial.keys_decode?(certs_keys: pairs)
      refute Dial.keys_decode?(nodelay: true, certs_keys: pairs, verify: :verify_peer)
    end

    test "is false for an undecodable :key before or after one that decodes", context do
      %{sec1: sec1} = context

      refute Dial.keys_decode?(key: {:RSAPrivateKey, sec1}, key: {:ECPrivateKey, sec1})
      refute Dial.keys_decode?(key: {:ECPrivateKey, sec1}, key: {:RSAPrivateKey, sec1})
    end

    test "is true for non-tuple :key values" do
      assert Dial.keys_decode?(key: %{algorithm: :ecdsa, engine: make_ref(), key_id: "id"})
      assert Dial.keys_decode?(key: "-----BEGIN PRIVATE KEY-----")
    end

    test "is true for options of another shape", %{sec1: sec1} do
      assert Dial.keys_decode?(:none)
      assert Dial.keys_decode?([:inet6, {:certs_keys, :none}, {:certs_keys, [:none | :tail]}])
      assert Dial.keys_decode?([{:nodelay, true} | {:PrivateKeyInfo, sec1}])
    end
  end
end
