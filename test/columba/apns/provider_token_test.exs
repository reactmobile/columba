defmodule Columba.APNS.ProviderTokenTest do
  use ExUnit.Case, async: true

  alias Columba.APNS.ProviderToken

  require Record

  Record.defrecordp(
    :ec_private_key,
    :ECPrivateKey,
    Record.extract(:ECPrivateKey, from_lib: "public_key/include/public_key.hrl")
  )

  setup do
    key = :public_key.generate_key({:namedCurve, :secp256r1})

    %{key: key}
  end

  defp segments(token) do
    [header, claims, signature] = String.split(token, ".")

    %{header: header, claims: claims, signature: signature}
  end

  defp decode_segment(segment) do
    segment
    |> Base.url_decode64!(padding: false)
    |> JSON.decode!()
  end

  test "sign/4 encodes the header and claims documented by APNs", %{key: key} do
    token = ProviderToken.sign(key, "ABC123DEFG", "DEF123GHIJ", 1_437_179_036)
    %{header: header, claims: claims} = segments(token)

    assert decode_segment(header) == %{"alg" => "ES256", "kid" => "ABC123DEFG"}
    assert decode_segment(claims) == %{"iss" => "DEF123GHIJ", "iat" => 1_437_179_036}
  end

  test "sign/4 signs the first two segments with ES256", %{key: key} do
    token = ProviderToken.sign(key, "ABC123DEFG", "DEF123GHIJ", 1_437_179_036)
    %{header: header, claims: claims, signature: signature} = segments(token)

    <<r::unsigned-big-256, s::unsigned-big-256>> = Base.url_decode64!(signature, padding: false)
    der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
    ec_private_key(parameters: parameters, publicKey: point) = key
    public_key = {{:ECPoint, point}, parameters}

    assert :public_key.verify(header <> "." <> claims, :sha256, der, public_key)
  end
end
