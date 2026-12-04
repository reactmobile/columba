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

  describe "crash/3" do
    @stack [
      {:ssl_config, :init_private_key, 3, [file: ~c"ssl_config.erl", line: 100]},
      {:ssl_config, :init, 2, [file: ~c"ssl_config.erl", line: 50]}
    ]

    test "keeps the tag, the first frame and the call of an exit out of a server" do
      call = {:gen_statem, :call, [self(), {:start, 10_000}, :infinity]}
      reason = {{{:badmatch, {:error, "key-marker"}}, @stack}, call}

      assert Dial.crash(:exit, reason, []) ==
               {:exit,
                {{:badmatch, {:ssl_config, :init_private_key, 3}}, {:gen_statem, :call, 3}}}
    end

    test "counts the arguments of a frame that carries them" do
      stack = [{:ssl_config, :private_key, ["key-marker", :rsa], []}]

      assert Dial.crash(:exit, {:function_clause, stack}, []) ==
               {:exit, {:function_clause, {:ssl_config, :private_key, 2}}}
    end

    for reason <- [:killed, :noproc, :shutdown] do
      test "keeps the exit reason #{inspect(reason)}" do
        assert Dial.crash(:exit, unquote(reason), []) == {:exit, unquote(reason)}
      end
    end

    test "keeps the tag of a tuple and leaves its values out" do
      assert Dial.crash(:exit, {:shutdown, "key-marker"}, []) == {:exit, :shutdown}
      assert Dial.crash(:throw, {:refused, "key-marker", 3}, []) == {:throw, :refused}
    end

    test "names an exception by its module and the frame that raised it" do
      raised = %ArgumentError{message: "expected a keyword list, got: key-marker"}

      assert Dial.crash(:error, raised, @stack) ==
               {:error, {ArgumentError, {:ssl_config, :init_private_key, 3}}}
    end

    test "names an Erlang error by its tag and the frame that raised it" do
      assert Dial.crash(:error, {:badmatch, "key-marker"}, @stack) ==
               {:error, {:badmatch, {:ssl_config, :init_private_key, 3}}}
    end

    for reason <- ["key-marker", 42, ["key-marker"], %{key: "key-marker"}, {"key-marker", 1}] do
      test "answers :unknown for #{inspect(reason)}" do
        assert Dial.crash(:exit, unquote(Macro.escape(reason)), []) == {:exit, :unknown}
      end
    end
  end
end
