defmodule Columba.CrashTest do
  use ExUnit.Case, async: true

  alias Columba.Crash

  describe "names/3" do
    @stack [
      {:ssl_config, :init_private_key, 3, [file: ~c"ssl_config.erl", line: 100]},
      {:ssl_config, :init, 2, [file: ~c"ssl_config.erl", line: 50]}
    ]

    test "keeps the tag, first frame, and call of a server exit" do
      call = {:gen_statem, :call, [self(), {:start, 10_000}, :infinity]}
      reason = {{{:badmatch, {:error, "key-marker"}}, @stack}, call}

      assert Crash.names(:exit, reason, []) ==
               {:exit,
                {{:badmatch, {:ssl_config, :init_private_key, 3}}, {:gen_statem, :call, 3}}}
    end

    test "counts the arguments of a frame that carries them" do
      stack = [{:ssl_config, :private_key, ["key-marker", :rsa], []}]

      assert Crash.names(:exit, {:function_clause, stack}, []) ==
               {:exit, {:function_clause, {:ssl_config, :private_key, 2}}}
    end

    test "sets arity to nil for a call with an improper argument list" do
      call = {:gen_tcp, :send, ["GET / " | "key-marker"]}

      assert Crash.names(:exit, {:send_failed, call}, []) ==
               {:exit, {:send_failed, {:gen_tcp, :send, nil}}}
    end

    test "sets arity to nil for a frame with an improper argument list" do
      stack = [{:ssl_config, :private_key, ["key-marker" | :rsa], []}]

      assert Crash.names(:exit, {:function_clause, stack}, []) ==
               {:exit, {:function_clause, {:ssl_config, :private_key, nil}}}
    end

    test "sets arity to nil for an invalid integer arity in a frame" do
      stack = [{:ssl_config, :private_key, 123_456_789_012_345_678_901_234_567_890, []}]

      assert Crash.names(:exit, {:function_clause, stack}, []) ==
               {:exit, {:function_clause, {:ssl_config, :private_key, nil}}}
    end

    test "returns :unknown for an exception map with a non-atom module" do
      forged = %{__exception__: true, __struct__: "key-marker"}

      assert Crash.names(:exit, forged, []) == {:exit, :unknown}
    end

    test "names an exception raised with an empty stack by its module" do
      raised = %ArgumentError{message: "expected a keyword list, got: key-marker"}

      assert Crash.names(:error, raised, []) == {:error, ArgumentError}
    end

    for reason <- [:killed, :noproc, :shutdown] do
      test "keeps the exit reason #{inspect(reason)}" do
        assert Crash.names(:exit, unquote(reason), []) == {:exit, unquote(reason)}
      end
    end

    test "keeps the tag of a tuple and leaves its values out" do
      assert Crash.names(:exit, {:shutdown, "key-marker"}, []) == {:exit, :shutdown}
      assert Crash.names(:throw, {:refused, "key-marker", 3}, []) == {:throw, :refused}
    end

    test "names an exception by its module and the frame that raised it" do
      raised = %ArgumentError{message: "expected a keyword list, got: key-marker"}

      assert Crash.names(:error, raised, @stack) ==
               {:error, {ArgumentError, {:ssl_config, :init_private_key, 3}}}
    end

    test "names an Erlang error by its tag and the frame that raised it" do
      assert Crash.names(:error, {:badmatch, "key-marker"}, @stack) ==
               {:error, {:badmatch, {:ssl_config, :init_private_key, 3}}}
    end

    for reason <- ["key-marker", 42, ["key-marker"], %{key: "key-marker"}, {"key-marker", 1}] do
      test "returns :unknown for #{inspect(reason)}" do
        assert Crash.names(:exit, unquote(Macro.escape(reason)), []) == {:exit, :unknown}
      end
    end
  end
end
