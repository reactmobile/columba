defmodule Columba.FCMTest do
  use ExUnit.Case, async: true

  alias Columba.Error
  alias Columba.FCM
  alias Columba.FCM.Notification
  alias Columba.Receipt

  @fcm_error "type.googleapis.com/google.firebase.fcm.v1.FcmError"

  @codes [
    {400, "INVALID_ARGUMENT", :invalid_argument, :rejected},
    {404, "UNREGISTERED", :unregistered, :invalid_token},
    {403, "SENDER_ID_MISMATCH", :sender_id_mismatch, :rejected},
    {429, "QUOTA_EXCEEDED", :quota_exceeded, :unavailable},
    {503, "UNAVAILABLE", :unavailable, :unavailable},
    {500, "INTERNAL", :internal, :unavailable},
    {401, "THIRD_PARTY_AUTH_ERROR", :third_party_auth_error, :rejected},
    {403, "THIRD_PARTY_PERMISSION_DENIED", :third_party_permission_denied, :rejected},
    {500, "UNSPECIFIED_ERROR", :unspecified_error, :unavailable},
    {400, "UNSPECIFIED_ERROR", :unspecified_error, :rejected}
  ]

  defp fcm_error(status, code) do
    JSON.encode!(%{
      "error" => %{
        "code" => status,
        "message" => "message for #{code}",
        "details" => [%{"@type" => @fcm_error, "errorCode" => code}]
      }
    })
  end

  defp lacking(notification, field), do: Map.delete(notification, field)

  describe "request/2" do
    test "builds the documented send request" do
      notification =
        Notification.new({:token, "bk3RNwTe3H0:CI2k_HHwgIpoDKCIZvvDMExUdFQ3P1"}, %{
          "notification" => %{
            "body" => "This is an FCM notification message!",
            "title" => "FCM Message"
          }
        })

      assert {:ok, {path, headers, body}} =
               FCM.request(notification, %{project: "myproject-b5ae1"})

      assert path == "/v1/projects/myproject-b5ae1/messages:send"
      assert headers == [{"content-type", "application/json"}]

      assert JSON.decode!(IO.iodata_to_binary(body)) == %{
               "message" => %{
                 "token" => "bk3RNwTe3H0:CI2k_HHwgIpoDKCIZvvDMExUdFQ3P1",
                 "notification" => %{
                   "body" => "This is an FCM notification message!",
                   "title" => "FCM Message"
                 }
               }
             }
    end

    for kind <- [:fid, :topic, :condition] do
      test "addresses a #{kind} target under its own message key" do
        notification = Notification.new({unquote(kind), "target-value"})

        assert {:ok, {_path, _headers, body}} = FCM.request(notification, %{project: "p"})

        assert JSON.decode!(IO.iodata_to_binary(body)) == %{
                 "message" => %{unquote(Atom.to_string(kind)) => "target-value"}
               }
      end
    end

    test "percent-encodes a project that is no path segment" do
      notification = Notification.new({:topic, "weather"})

      assert {:ok, {"/v1/projects/my%20project%0A/messages:send", _headers, _body}} =
               FCM.request(notification, %{project: "my project\n"})
    end

    test "asks for validation alone when validate_only is set" do
      notification = %Notification{target: {:topic, "weather"}, validate_only: true}

      assert {:ok, {_path, _headers, body}} = FCM.request(notification, %{project: "p"})

      assert JSON.decode!(IO.iodata_to_binary(body)) == %{
               "validate_only" => true,
               "message" => %{"topic" => "weather"}
             }
    end

    test "names no field for a notification of another service" do
      foreign = Columba.APNS.Notification.new("00fc13ad", "com.example.MyApp")

      assert FCM.request(foreign, %{project: "p"}) == {:error, nil}
    end

    for {field, value} <- [
          target: nil,
          target: {:token, 1234},
          target: {"token", "registration"},
          target: {:token, <<0xFF>>},
          message: "text",
          message: ~D[2024-01-01],
          message: %{"data" => {:key, "value"}},
          validate_only: "true"
        ] do
      test "names the #{field} field for #{inspect(value)}" do
        valid = Notification.new({:topic, "weather"})
        malformed = Map.put(valid, unquote(field), unquote(Macro.escape(value)))

        assert FCM.request(malformed, %{project: "p"}) == {:error, unquote(field)}
      end
    end

    for field <- [:target, :message, :validate_only] do
      test "names the #{field} field for a notification without it" do
        whole = Notification.new({:topic, "weather"})
        partial = lacking(whole, unquote(field))

        assert FCM.request(partial, %{project: "p"}) == {:error, unquote(field)}
      end
    end
  end

  describe "response/3" do
    test "the documented success response carries the message name as the receipt id" do
      body =
        ~s({\n  "name":"projects/myproject-b5ae1/messages/0:1500415314455276%31bd1c9631bd1c96"\n})

      assert FCM.response(200, [], body) ==
               {:ok,
                %Receipt{
                  id: "projects/myproject-b5ae1/messages/0:1500415314455276%31bd1c9631bd1c96"
                }}
    end

    test "the documented invalid registration token error is rejected as invalid_argument" do
      body = """
      {
        "error": {
          "code": 400,
          "message": "The registration token is not a valid FCM registration token",
          "status": "INVALID_ARGUMENT",
          "details": [
            {
              "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError",
              "errorCode": "INVALID_ARGUMENT"
            }
          ]
         }
      }
      """

      assert FCM.response(400, [], body) ==
               {:error,
                %Error{
                  class: :rejected,
                  reason: :invalid_argument,
                  status: 400,
                  detail: "The registration token is not a valid FCM registration token"
                }}
    end

    test "the documented invalid value error takes its reason from the status field" do
      body = """
      {
        "error": {
          "code": 400,
          "message": "Invalid value at 'message.data[0].value' (TYPE_STRING), 12",
          "status": "INVALID_ARGUMENT",
          "details": [
            {
              "@type": "type.googleapis.com/google.rpc.BadRequest",
              "fieldViolations": [
                {
                  "field": "message.data[0].value",
                  "description": "Invalid value at 'message.data[0].value' (TYPE_STRING), 12"
                }
              ]
            }
          ]
        }
      }
      """

      assert {:error, %Error{class: :rejected, reason: :invalid_argument, status: 400}} =
               FCM.response(400, [], body)
    end

    for {status, code, reason, class} <- @codes do
      test "#{status} with FcmError #{code} is #{class} with reason #{reason}" do
        body = fcm_error(unquote(status), unquote(code))

        assert {:error,
                %Error{
                  class: unquote(class),
                  reason: unquote(reason),
                  status: unquote(status),
                  detail: "message for " <> unquote(code)
                }} = FCM.response(unquote(status), [], body)
      end
    end

    test "UNAVAILABLE honours a Retry-After header given in seconds" do
      body = fcm_error(503, "UNAVAILABLE")

      assert {:error, %Error{retry_after_ms: 7_000}} =
               FCM.response(503, [{"retry-after", "7"}], body)
    end

    test "UNAVAILABLE honours a Retry-After header given as an HTTP-date" do
      date =
        DateTime.utc_now()
        |> DateTime.add(120)
        |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

      assert {:error, %Error{retry_after_ms: wait}} =
               FCM.response(503, [{"retry-after", date}], fcm_error(503, "UNAVAILABLE"))

      assert wait in 118_000..120_000
    end

    test "a Retry-After date that has passed leaves the documented first wait" do
      headers = [{"retry-after", "Sun, 06 Nov 1994 08:49:37 GMT"}]

      assert {:error, %Error{retry_after_ms: 1_000}} =
               FCM.response(503, headers, fcm_error(503, "UNAVAILABLE"))
    end

    test "UNAVAILABLE and INTERNAL without Retry-After ask for the documented one second first wait" do
      assert {:error, %Error{retry_after_ms: 1_000}} =
               FCM.response(503, [], fcm_error(503, "UNAVAILABLE"))

      assert {:error, %Error{retry_after_ms: 1_000}} =
               FCM.response(500, [], fcm_error(500, "INTERNAL"))
    end

    test "QUOTA_EXCEEDED asks for the documented one minute first wait" do
      assert {:error, %Error{retry_after_ms: 60_000}} =
               FCM.response(429, [], fcm_error(429, "QUOTA_EXCEEDED"))
    end

    test "a 429 outside the FcmError table honours Retry-After, else asks for a minute" do
      body = ~s({"error":{"code":429,"message":"Quota exceeded.","status":"RESOURCE_EXHAUSTED"}})

      assert {:error, %Error{class: :unavailable, reason: :unrecognized, retry_after_ms: 7_000}} =
               FCM.response(429, [{"retry-after", "7"}], body)

      assert {:error, %Error{class: :unavailable, retry_after_ms: 60_000}} =
               FCM.response(429, [], body)
    end

    test "a 5XX outside the FcmError table honours Retry-After, else asks for a second" do
      assert {:error, %Error{class: :unavailable, retry_after_ms: 30_000}} =
               FCM.response(503, [{"retry-after", "30"}], "<html>unavailable</html>")

      assert {:error, %Error{class: :unavailable, retry_after_ms: 1_000}} =
               FCM.response(502, [], "<html>bad gateway</html>")
    end

    test "a rejection names no wait" do
      assert {:error, %Error{retry_after_ms: nil}} =
               FCM.response(400, [], fcm_error(400, "INVALID_ARGUMENT"))
    end

    test "a status outside the FcmError table is unrecognized with its class from the HTTP status" do
      body =
        ~s({"error":{"code":401,"message":"Request had invalid authentication credentials.","status":"UNAUTHENTICATED"}})

      assert {:error,
              %Error{
                class: :rejected,
                reason: :unrecognized,
                status: 401,
                detail: "Request had invalid authentication credentials."
              }} = FCM.response(401, [], body)
    end

    test "reads the endpoint's refusal of an access token Google never issued" do
      headers = [
        {"www-authenticate",
         ~s(Bearer realm="https://accounts.google.com/", error="invalid_token")},
        {"vary", "X-Origin"},
        {"vary", "Referer"},
        {"vary", "Origin,Accept-Encoding"},
        {"content-type", "application/json; charset=UTF-8"},
        {"date", "Thu, 03 Dec 2026 23:22:39 GMT"},
        {"server", "scaffolding on HTTPServer2"},
        {"x-xss-protection", "0"},
        {"x-frame-options", "SAMEORIGIN"},
        {"x-content-type-options", "nosniff"},
        {"alt-svc", ~s(h3=":443"; ma=2592000,h3-29=":443"; ma=2592000)},
        {"accept-ranges", "none"}
      ]

      body =
        "{\n  \"error\": {\n    \"code\": 401,\n    \"message\": \"Request had invalid authentication credentials. Expected OAuth 2 access token, login cookie or other valid authentication credential. See https://developers.google.com/identity/sign-in/web/devconsole-project.\",\n    \"status\": \"UNAUTHENTICATED\"\n  }\n}\n"

      assert FCM.response(401, headers, body) ==
               {:error,
                %Error{
                  class: :rejected,
                  reason: :unrecognized,
                  status: 401,
                  detail:
                    "Request had invalid authentication credentials. Expected OAuth 2 access token, login cookie or other valid authentication credential. See https://developers.google.com/identity/sign-in/web/devconsole-project."
                }}
    end

    test "a body without the error object leaves the detail empty" do
      assert {:error,
              %Error{class: :unavailable, reason: :unrecognized, status: 502, detail: nil}} =
               FCM.response(502, [], "<html>bad gateway</html>")
    end
  end
end
