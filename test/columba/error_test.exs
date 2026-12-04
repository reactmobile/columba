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

    test "inspects a service detail that is no text" do
      error = %Error{
        class: :rejected,
        reason: :invalid_argument,
        status: 400,
        detail: %{"a" => 1}
      }

      assert Exception.message(error) == ~s|rejected: invalid_argument (HTTP 400, %{"a" => 1})|
    end

    test "names the status alone when the service gave no detail" do
      error = %Error{class: :unavailable, reason: :unrecognized, status: 502}

      assert Exception.message(error) == "unavailable: unrecognized (HTTP 502)"
    end

    test "names the class and reason alone when the service gave no verdict" do
      error = %Error{class: :unconfirmed, reason: :deadline}

      assert Exception.message(error) == "unconfirmed: deadline"
    end

    test "appends the local cause when one is recorded" do
      error = %Error{class: :unavailable, reason: :send_failed, detail: {:send_failed, :closed}}

      assert Exception.message(error) == "unavailable: send_failed ({:send_failed, :closed})"
    end
  end
end
