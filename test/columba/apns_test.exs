defmodule Columba.APNSTest do
  use ExUnit.Case, async: true

  alias Columba.APNS
  alias Columba.APNS.Notification
  alias Columba.Error
  alias Columba.Receipt

  @reasons [
    {400, "BadCollapseId", :bad_collapse_id, :rejected},
    {400, "BadDeviceToken", :bad_device_token, :invalid_token},
    {400, "BadExpirationDate", :bad_expiration_date, :rejected},
    {400, "BadMessageId", :bad_message_id, :rejected},
    {400, "BadPriority", :bad_priority, :rejected},
    {400, "BadTopic", :bad_topic, :rejected},
    {400, "DeviceTokenNotForTopic", :device_token_not_for_topic, :rejected},
    {400, "DuplicateHeaders", :duplicate_headers, :rejected},
    {400, "IdleTimeout", :idle_timeout, :unavailable},
    {400, "InvalidPushType", :invalid_push_type, :rejected},
    {400, "MissingDeviceToken", :missing_device_token, :rejected},
    {400, "MissingTopic", :missing_topic, :rejected},
    {400, "PayloadEmpty", :payload_empty, :rejected},
    {400, "TopicDisallowed", :topic_disallowed, :rejected},
    {403, "BadCertificate", :bad_certificate, :rejected},
    {403, "BadCertificateEnvironment", :bad_certificate_environment, :rejected},
    {403, "ExpiredProviderToken", :expired_provider_token, :unavailable},
    {403, "Forbidden", :forbidden, :rejected},
    {403, "InvalidProviderToken", :invalid_provider_token, :rejected},
    {403, "MissingProviderToken", :missing_provider_token, :rejected},
    {403, "UnrelatedKeyIdInToken", :unrelated_key_id_in_token, :rejected},
    {403, "BadEnvironmentKeyIdInToken", :bad_environment_key_id_in_token, :rejected},
    {404, "BadPath", :bad_path, :rejected},
    {405, "MethodNotAllowed", :method_not_allowed, :rejected},
    {410, "ExpiredToken", :expired_token, :invalid_token},
    {410, "Unregistered", :unregistered, :invalid_token},
    {413, "PayloadTooLarge", :payload_too_large, :rejected},
    {429, "TooManyProviderTokenUpdates", :too_many_provider_token_updates, :unavailable},
    {429, "TooManyRequests", :too_many_requests, :unavailable},
    {500, "InternalServerError", :internal_server_error, :unavailable},
    {503, "ServiceUnavailable", :service_unavailable, :unavailable},
    {503, "Shutdown", :shutdown, :unavailable}
  ]

  defp lacking(notification, field), do: Map.delete(notification, field)

  describe "response/3" do
    test "a 200 carries the apns-id as the receipt id" do
      headers = [{"apns-id", "eabeae54-14a8-11e5-b60b-1697f925ec7b"}]

      assert APNS.response(200, headers, "") ==
               {:ok, %Receipt{id: "eabeae54-14a8-11e5-b60b-1697f925ec7b"}}
    end

    test "the documented error sample marks the device token invalid" do
      headers = [
        {"content-type", "application/json"},
        {"apns-id", "eabeae54-14a8-11e5-b60b-1697f925ec7b"}
      ]

      body = ~s({ "reason" : "BadDeviceToken" })

      assert APNS.response(400, headers, body) ==
               {:error,
                %Error{
                  class: :invalid_token,
                  reason: :bad_device_token,
                  status: 400,
                  detail: "BadDeviceToken",
                  id: "eabeae54-14a8-11e5-b60b-1697f925ec7b"
                }}
    end

    test "reads the sandbox's refusal of a provider token signed with an unregistered key" do
      headers = [{"apns-id", "7F1DAADF-E772-A555-23D0-4AD6AB1190E2"}]
      body = ~s({"reason":"InvalidProviderToken"})

      assert APNS.response(403, headers, body) ==
               {:error,
                %Error{
                  class: :rejected,
                  reason: :invalid_provider_token,
                  status: 403,
                  detail: "InvalidProviderToken",
                  id: "7F1DAADF-E772-A555-23D0-4AD6AB1190E2"
                }}
    end

    test "reads the sandbox's refusal of a request without a provider token" do
      headers = [{"apns-id", "6F7C0781-A9E7-F8B0-8B8C-4B90F1B10121"}]
      body = ~s({"reason":"MissingProviderToken"})

      assert APNS.response(403, headers, body) ==
               {:error,
                %Error{
                  class: :rejected,
                  reason: :missing_provider_token,
                  status: 403,
                  detail: "MissingProviderToken",
                  id: "6F7C0781-A9E7-F8B0-8B8C-4B90F1B10121"
                }}
    end

    test "an error without a decodable body still carries the apns-id" do
      headers = [{"apns-id", "eabeae54-14a8-11e5-b60b-1697f925ec7b"}]

      assert {:error, %Error{id: "eabeae54-14a8-11e5-b60b-1697f925ec7b"}} =
               APNS.response(503, headers, "<html>upstream</html>")
    end

    test "an error response without the apns-id header leaves the id empty" do
      assert {:error, %Error{id: nil}} = APNS.response(400, [], ~s({"reason":"BadTopic"}))
    end

    for {status, wire, reason, class} <- @reasons do
      test "#{status} #{wire} is #{class} with reason #{reason}" do
        body = JSON.encode!(%{"reason" => unquote(wire)})

        assert {:error,
                %Error{
                  class: unquote(class),
                  reason: unquote(reason),
                  status: unquote(status),
                  detail: unquote(wire)
                }} = APNS.response(unquote(status), [], body)
      end
    end

    test "a 410 carries the time APNs confirmed the token invalid, given in milliseconds" do
      body = ~s({"reason":"Unregistered","timestamp":1454402113000})

      assert {:error, %Error{invalidated_at: ~U[2016-02-02 08:35:13.000Z]}} =
               APNS.response(410, [], body)
    end

    test "a timestamp outside the calendar leaves invalidated_at empty" do
      body = ~s({"reason":"Unregistered","timestamp":99999999999999999})

      assert {:error, %Error{class: :invalid_token, invalidated_at: nil}} =
               APNS.response(410, [], body)
    end

    test "a 5XX asks for the 15 minute wait APNs documents" do
      body = ~s({"reason":"Shutdown"})

      assert {:error, %Error{retry_after_ms: 900_000}} = APNS.response(503, [], body)
    end

    test "TooManyRequests names no wait" do
      body = ~s({"reason":"TooManyRequests"})

      assert {:error, %Error{retry_after_ms: nil}} = APNS.response(429, [], body)
    end

    test "a reason outside the documented table keeps its text and takes its class from the status" do
      assert {:error, %Error{class: :rejected, reason: :unrecognized, detail: "FutureReason"}} =
               APNS.response(400, [], ~s({"reason":"FutureReason"}))

      assert {:error, %Error{class: :invalid_token, reason: :unrecognized}} =
               APNS.response(410, [], ~s({"reason":"FutureReason"}))

      assert {:error, %Error{class: :unavailable, reason: :unrecognized}} =
               APNS.response(502, [], ~s({"reason":"FutureReason"}))
    end

    test "a body that carries no reason leaves the detail empty" do
      assert {:error,
              %Error{class: :unavailable, reason: :unrecognized, status: 503, detail: nil}} =
               APNS.response(503, [], "<html>upstream</html>")
    end
  end

  describe "request/2" do
    @device_token "00fc13adff785122b4ad28809a3420982341241421348097878e577c991de8f0"

    test "builds the documented sample request, less its authorization header" do
      notification = %Notification{
        device_token: @device_token,
        topic: "com.example.MyApp",
        id: "eabeae54-14a8-11e5-b60b-1697f925ec7b",
        push_type: :alert,
        expiration: 0,
        priority: 10,
        payload: %{"aps" => %{"alert" => "Hello"}}
      }

      assert {:ok, {path, headers, body}} = APNS.request(notification, %{})
      assert path == "/3/device/" <> @device_token

      assert headers == [
               {"apns-id", "eabeae54-14a8-11e5-b60b-1697f925ec7b"},
               {"apns-push-type", "alert"},
               {"apns-expiration", "0"},
               {"apns-priority", "10"},
               {"apns-topic", "com.example.MyApp"}
             ]

      assert JSON.decode!(IO.iodata_to_binary(body)) == %{"aps" => %{"alert" => "Hello"}}
    end

    test "omits every unset header" do
      notification = %Notification{
        device_token: @device_token,
        payload: %{"aps" => %{"alert" => "Hello"}}
      }

      assert {:ok, {_path, [{"apns-push-type", "alert"}], _body}} =
               APNS.request(notification, %{})
    end

    test "leaves the push type header out for a nil push type" do
      notification = %Notification{
        device_token: @device_token,
        push_type: nil,
        topic: "com.example.MyApp"
      }

      assert {:ok, {_path, [{"apns-topic", "com.example.MyApp"}], _body}} =
               APNS.request(notification, %{})
    end

    test "names no field for a notification of another service" do
      foreign = Columba.FCM.Notification.new({:token, "registration"})

      assert APNS.request(foreign, %{}) == {:error, nil}
    end

    for {field, value} <- [
          device_token: nil,
          device_token: 1234,
          push_type: "alert",
          push_type: :"al\rert",
          id: 42,
          id: "eabeae54\0",
          topic: 42,
          topic: " com.example.MyApp",
          collapse_id: 42,
          collapse_id: "session\n1",
          expiration: "0",
          priority: 10.0,
          payload: "text",
          payload: %{"aps" => {:alert, "Hello"}},
          payload: %{"aps" => %{"alert" => <<0xFF>>}}
        ] do
      test "names the #{field} field for #{inspect(value)}" do
        valid = %Notification{device_token: @device_token}
        malformed = Map.put(valid, unquote(field), unquote(Macro.escape(value)))

        assert APNS.request(malformed, %{}) == {:error, unquote(field)}
      end
    end

    for field <- [
          :device_token,
          :push_type,
          :id,
          :topic,
          :collapse_id,
          :expiration,
          :priority,
          :payload
        ] do
      test "names the #{field} field for a notification without it" do
        whole = %Notification{device_token: @device_token, topic: "com.example.MyApp"}
        partial = lacking(whole, unquote(field))

        assert APNS.request(partial, %{}) == {:error, unquote(field)}
      end
    end

    test "percent-encodes a device token that is no path segment" do
      notification = %Notification{device_token: "ab cd/ef\n"}

      assert {:ok, {"/3/device/ab%20cd%2Fef%0A", _headers, _body}} =
               APNS.request(notification, %{})
    end

    test "sends the collapse id and the push type as header text" do
      notification = %Notification{
        device_token: @device_token,
        topic: "com.example.MyApp.voip",
        push_type: :voip,
        collapse_id: "session-1"
      }

      assert {:ok, {_path, headers, _body}} = APNS.request(notification, %{})

      assert headers == [
               {"apns-push-type", "voip"},
               {"apns-topic", "com.example.MyApp.voip"},
               {"apns-collapse-id", "session-1"}
             ]
    end
  end
end
