defmodule Columba.APNSTest do
  use ExUnit.Case, async: true

  alias Columba.APNS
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
                  detail: "BadDeviceToken"
                }}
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
end
