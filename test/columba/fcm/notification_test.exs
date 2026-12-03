defmodule Columba.FCM.NotificationTest do
  use ExUnit.Case, async: true

  alias Columba.FCM.Notification

  doctest Columba.FCM.Notification

  test "new/1 addresses an empty message to a target" do
    assert Notification.new({:fid, "dP3xn-abc"}) == %Notification{
             target: {:fid, "dP3xn-abc"},
             message: %{},
             validate_only: false
           }
  end

  test "new/2 carries the other fields of the FCM message resource" do
    message = %{"android" => %{"priority" => "high", "ttl" => "0s"}}

    assert %Notification{target: {:token, "t"}, message: ^message} =
             Notification.new({:token, "t"}, message)
  end
end
