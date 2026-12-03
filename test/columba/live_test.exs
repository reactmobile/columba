defmodule Columba.LiveTest do
  use ExUnit.Case, async: true

  alias Columba.APNS
  alias Columba.Error
  alias Columba.FCM

  @moduletag :live

  @device_token "00fc13adff785122b4ad28809a3420982341241421348097878e577c991de8f0"

  describe "the APNs sandbox" do
    test "refuses a provider token signed with a key Apple never issued" do
      key = :public_key.generate_key({:namedCurve, :secp256r1})
      entry = :public_key.pem_entry_encode(:PrivateKeyInfo, key)
      pem = :public_key.pem_encode([entry])
      token = {:token, key: pem, key_id: "ABC123DEFG", team_id: "DEF123GHIJ"}
      opts = [name: __MODULE__.APNS, environment: :development, authentication: token]
      start_supervised!({APNS, opts})

      notification =
        @device_token
        |> APNS.Notification.new("com.example.MyApp")
        |> APNS.Notification.put_aps("alert", "Hello")

      assert {:error, %Error{} = error} = Columba.push(__MODULE__.APNS, notification)
      assert %Error{class: :rejected, reason: :invalid_provider_token, status: 403} = error
      assert <<_uuid::binary-36>> = error.id
    end
  end

  describe "FCM" do
    test "refuses an access token Google never issued" do
      lifetime_ms = :timer.minutes(5)
      source = fn -> {:ok, "Bearer unissued", lifetime_ms} end
      opts = [name: __MODULE__.FCM, project: "example-project", authentication: {:source, source}]
      start_supervised!({FCM, opts})

      notification =
        FCM.Notification.new({:token, "unregistered"}, %{"data" => %{"key" => "value"}})

      assert {:error, %Error{} = error} = Columba.push(__MODULE__.FCM, notification)
      assert %Error{class: :rejected, reason: :unrecognized, status: 401} = error
    end
  end
end
