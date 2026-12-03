defmodule Columba.APNS.NotificationTest do
  use ExUnit.Case, async: true

  alias Columba.APNS.Notification

  doctest Columba.APNS.Notification

  @device_token "00fc13adff785122b4ad28809a3420982341241421348097878e577c991de8f0"

  test "new/2 addresses an alert notification to a device token and topic" do
    assert Notification.new(@device_token, "com.example.MyApp") == %Notification{
             device_token: @device_token,
             topic: "com.example.MyApp",
             push_type: :alert,
             payload: %{}
           }
  end

  test "put_aps/3 sets keys of the aps dictionary" do
    notification =
      @device_token
      |> Notification.new("com.example.MyApp")
      |> Notification.put_aps("alert", %{"title" => "Help", "body" => "Lobby"})
      |> Notification.put_aps("sound", "default")

    assert notification.payload == %{
             "aps" => %{"alert" => %{"title" => "Help", "body" => "Lobby"}, "sound" => "default"}
           }
  end

  test "put_custom/3 sets keys beside the aps dictionary" do
    notification =
      @device_token
      |> Notification.new("com.example.MyApp")
      |> Notification.put_aps("alert", "Hello")
      |> Notification.put_custom("event", %{"id" => 7})

    assert notification.payload == %{"aps" => %{"alert" => "Hello"}, "event" => %{"id" => 7}}
  end
end
