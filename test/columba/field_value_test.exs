defmodule Columba.FieldValueTest do
  use ExUnit.Case, async: true

  alias Columba.FieldValue

  describe "valid?/1" do
    test "takes text with inner spaces and tabs, and the empty string" do
      assert FieldValue.valid?("bearer eyAia2lk\tIjoi")
      assert FieldValue.valid?("")
    end

    for {name, byte} <- [{"NUL", 0x00}, {"LF", 0x0A}, {"CR", 0x0D}] do
      test "refuses #{name} at any position" do
        byte = unquote(byte)

        refute FieldValue.valid?(<<byte, "abc">>)
        refute FieldValue.valid?(<<"ab", byte, "c">>)
        refute FieldValue.valid?(<<"abc", byte>>)
      end
    end

    for {name, byte} <- [{"SP", 0x20}, {"HTAB", 0x09}] do
      test "refuses #{name} at either end" do
        byte = unquote(byte)

        refute FieldValue.valid?(<<byte, "abc">>)
        refute FieldValue.valid?(<<"abc", byte>>)
      end
    end

    test "refuses a term that is no binary" do
      refute FieldValue.valid?(nil)
      refute FieldValue.valid?(123)
      refute FieldValue.valid?(~c"text")
    end
  end
end
