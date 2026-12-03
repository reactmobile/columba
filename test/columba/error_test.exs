defmodule Columba.ErrorTest do
  use ExUnit.Case, async: true

  alias Columba.Error

  describe "message/1" do
    test "names the class and reason of a service verdict with its status and detail" do
      error = %Error{
        class: :invalid_token,
        reason: :bad_device_token,
        status: 400,
        detail: "BadDeviceToken"
      }

      assert Exception.message(error) ==
               "invalid_token: bad_device_token (HTTP 400, BadDeviceToken)"
    end

    test "names the class and reason alone when the service gave no verdict" do
      error = %Error{class: :unconfirmed, reason: :timeout}

      assert Exception.message(error) == "unconfirmed: timeout"
    end
  end
end
