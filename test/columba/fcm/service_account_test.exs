defmodule Columba.FCM.ServiceAccountTest do
  use ExUnit.Case, async: true

  alias Columba.FCM.ServiceAccount

  require Record

  @hrl "public_key/include/public_key.hrl"

  Record.defrecordp(
    :rsa_private_key,
    :RSAPrivateKey,
    Record.extract(:RSAPrivateKey, from_lib: @hrl)
  )

  Record.defrecordp(:rsa_public_key, :RSAPublicKey, Record.extract(:RSAPublicKey, from_lib: @hrl))

  setup_all do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    entry = :public_key.pem_entry_encode(:PrivateKeyInfo, key)
    pem = :public_key.pem_encode([entry])

    account = %{
      "type" => "service_account",
      "project_id" => "myproject-b5ae1",
      "private_key_id" => "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567",
      "private_key" => pem,
      "client_email" => "firebase-adminsdk-x1y2z@myproject-b5ae1.iam.gserviceaccount.com",
      "client_id" => "123456789012345678901",
      "auth_uri" => "https://accounts.google.com/o/oauth2/auth",
      "token_uri" => "https://oauth2.googleapis.com/token",
      "auth_provider_x509_cert_url" => "https://www.googleapis.com/oauth2/v1/certs",
      "client_x509_cert_url" =>
        "https://www.googleapis.com/robot/v1/metadata/x509/firebase-adminsdk-x1y2z%40myproject-b5ae1.iam.gserviceaccount.com"
    }

    %{key: key, account: account}
  end

  defp decode_segment(segment) do
    segment
    |> Base.url_decode64!(padding: false)
    |> JSON.decode!()
  end

  describe "assertion/2" do
    test "carries the documented header and claim set", %{account: account} do
      [header, claims, _signature] =
        account
        |> ServiceAccount.assertion(1_328_550_785)
        |> String.split(".")

      assert decode_segment(header) == %{
               "alg" => "RS256",
               "typ" => "JWT",
               "kid" => "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567"
             }

      assert decode_segment(claims) == %{
               "iss" => "firebase-adminsdk-x1y2z@myproject-b5ae1.iam.gserviceaccount.com",
               "scope" => "https://www.googleapis.com/auth/firebase.messaging",
               "aud" => "https://oauth2.googleapis.com/token",
               "iat" => 1_328_550_785,
               "exp" => 1_328_554_385
             }
    end

    test "is signed with the account's private key", %{account: account, key: key} do
      [header, claims, signature] =
        account
        |> ServiceAccount.assertion(1_328_550_785)
        |> String.split(".")

      rsa_private_key(modulus: modulus, publicExponent: exponent) = key
      public_key = rsa_public_key(modulus: modulus, publicExponent: exponent)
      signature = Base.url_decode64!(signature, padding: false)

      assert :public_key.verify(header <> "." <> claims, :sha256, signature, public_key)
    end
  end

  describe "token_request/2" do
    test "posts the assertion to the account's token URI as a form", %{account: account} do
      {uri, headers, body} = ServiceAccount.token_request(account, 1_328_550_785)
      assertion = ServiceAccount.assertion(account, 1_328_550_785)

      assert uri == URI.parse("https://oauth2.googleapis.com/token")
      assert headers == [{"content-type", "application/x-www-form-urlencoded"}]

      assert body ==
               "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=" <>
                 assertion
    end
  end

  describe "token_response/2" do
    test "reads the documented token response as a Bearer header and its lifetime" do
      body = """
      {
        "access_token": "1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M",
        "scope": "https://www.googleapis.com/auth/firebase.messaging",
        "token_type": "Bearer",
        "expires_in": 3600
      }
      """

      assert ServiceAccount.token_response(200, body) ==
               {:ok, "Bearer 1/8xbJqaOZXSUZbHLl5EOtu1pxz3fmmetKx9W8CV4t79M", 3_600_000}
    end

    test "returns the status and body of a refusal" do
      body = ~s({"error":"invalid_grant","error_description":"Invalid JWT Signature."})

      assert ServiceAccount.token_response(400, body) ==
               {:error, {:token_endpoint, 400, body}}
    end

    test "returns the status and body of a 200 without a token" do
      assert ServiceAccount.token_response(200, "{}") == {:error, {:token_endpoint, 200, "{}"}}
    end
  end
end
