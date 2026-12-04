defmodule Columba.FieldValue do
  @moduledoc false

  @edges [" ", "\t"]
  @excluded [<<0>>, "\n", "\r"]

  @doc """
  Returns `true` if `value` is a valid HTTP/2 field value.

  RFC 9113 section 8.2.1 excludes NUL, LF, and CR at any position, and
  leading or trailing SP and HTAB.
  """
  @spec valid?(term()) :: boolean()
  def valid?(value) when is_binary(value) do
    not (String.starts_with?(value, @edges) or String.ends_with?(value, @edges) or
           String.contains?(value, @excluded))
  end

  def valid?(_other), do: false
end
