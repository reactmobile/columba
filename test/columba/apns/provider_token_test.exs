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

  test "sign/4 carries the header and claims APNs documents", %{key: key} do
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

  test "key/1 reads a PKCS #8 PEM, the form of a .p8 file", %{key: key} do
    entry = :public_key.pem_entry_encode(:PrivateKeyInfo, key)
    pem = :public_key.pem_encode([entry])

    assert pem =~ "BEGIN PRIVATE KEY"
    assert ProviderToken.key(pem) == key
  end

  test "key/1 reads a SEC 1 PEM", %{key: key} do
    entry = :public_key.pem_entry_encode(:ECPrivateKey, key)
    pem = :public_key.pem_encode([entry])

    assert pem =~ "BEGIN EC PRIVATE KEY"
    assert ProviderToken.key(pem) == key
  end
end
