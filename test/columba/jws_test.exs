defmodule Columba.JWSTest do
  use ExUnit.Case, async: true

  alias Columba.JWS

  require Record

  @hrl "public_key/include/public_key.hrl"

  Record.defrecordp(:ec_private_key, :ECPrivateKey, Record.extract(:ECPrivateKey, from_lib: @hrl))

  Record.defrecordp(
    :rsa_private_key,
    :RSAPrivateKey,
    Record.extract(:RSAPrivateKey, from_lib: @hrl)
  )

  Record.defrecordp(:rsa_public_key, :RSAPublicKey, Record.extract(:RSAPublicKey, from_lib: @hrl))

  defp segments(token) do
    [header, claims, signature] = String.split(token, ".")

    %{
      signing_input: header <> "." <> claims,
      header: decode_segment(header),
      claims: decode_segment(claims),
      signature: Base.url_decode64!(signature, padding: false)
    }
  end

  defp decode_segment(segment) do
    segment
    |> Base.url_decode64!(padding: false)
    |> JSON.decode!()
  end

  defp mangled(pem, :unended) do
    [kept, _end_line] = String.split(pem, "-----END", parts: 2)

    kept
  end

  defp mangled(pem, :cut) do
    kept = mangled(pem, :unended)
    size = byte_size(kept) - 11

    binary_part(kept, 0, size)
  end

  defp mangled(pem, :shortened) do
    [begin_line, <<_first, rest::binary>>] = String.split(pem, "\n", parts: 2)

    begin_line <> "\n" <> rest
  end

  defp mangled(pem, :starred) do
    [begin_line, <<_first, rest::binary>>] = String.split(pem, "\n", parts: 2)

    begin_line <> "\n*" <> rest
  end

  defp mangled(pem, :begun) do
    [begin_line, _rest] = String.split(pem, "\n", parts: 2)

    begin_line
  end

  describe "sign/3 with ES256" do
    setup do
      %{key: :public_key.generate_key({:namedCurve, :secp256r1})}
    end

    test "serializes the header and claims as unpadded base64url JSON", %{key: key} do
      token = JWS.sign(%{"alg" => "ES256", "kid" => "ABC123DEFG"}, %{"iss" => "DEF123GHIJ"}, key)

      assert %{
               header: %{"alg" => "ES256", "kid" => "ABC123DEFG"},
               claims: %{"iss" => "DEF123GHIJ"}
             } = segments(token)
    end

    test "signs the first two segments as 64 octets of R and S", %{key: key} do
      token = JWS.sign(%{"alg" => "ES256"}, %{"iat" => 1_437_179_036}, key)
      %{signing_input: signing_input, signature: signature} = segments(token)

      assert <<r::unsigned-big-256, s::unsigned-big-256>> = signature

      der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
      ec_private_key(parameters: parameters, publicKey: point) = key
      public_key = {{:ECPoint, point}, parameters}

      assert :public_key.verify(signing_input, :sha256, der, public_key)
    end
  end

  describe "sign/3 with RS256" do
    setup do
      %{key: :public_key.generate_key({:rsa, 2048, 65_537})}
    end

    test "signs the first two segments with RSASSA-PKCS1-v1_5 over SHA-256", %{key: key} do
      token = JWS.sign(%{"alg" => "RS256", "typ" => "JWT"}, %{"iat" => 1_328_550_785}, key)

      %{signing_input: signing_input, signature: signature, header: header} = segments(token)
      rsa_private_key(modulus: modulus, publicExponent: exponent) = key
      public_key = rsa_public_key(modulus: modulus, publicExponent: exponent)

      assert header == %{"alg" => "RS256", "typ" => "JWT"}
      assert byte_size(signature) == 256
      assert :public_key.verify(signing_input, :sha256, signature, public_key)
    end
  end

  describe "key/1" do
    test "reads a PKCS #8 EC key, the form of an APNs .p8 file" do
      key = :public_key.generate_key({:namedCurve, :secp256r1})
      entry = :public_key.pem_entry_encode(:PrivateKeyInfo, key)
      pem = :public_key.pem_encode([entry])

      assert pem =~ "BEGIN PRIVATE KEY"
      assert JWS.key(pem) == {:ok, key}
    end

    test "reads a SEC 1 EC key" do
      key = :public_key.generate_key({:namedCurve, :secp256r1})
      entry = :public_key.pem_entry_encode(:ECPrivateKey, key)
      pem = :public_key.pem_encode([entry])

      assert pem =~ "BEGIN EC PRIVATE KEY"
      assert JWS.key(pem) == {:ok, key}
    end

    test "reads a PKCS #8 RSA key, the form of a service account private_key" do
      key = :public_key.generate_key({:rsa, 2048, 65_537})
      entry = :public_key.pem_entry_encode(:PrivateKeyInfo, key)
      pem = :public_key.pem_encode([entry])

      assert pem =~ "BEGIN PRIVATE KEY"
      assert JWS.key(pem) == {:ok, key}
    end

    test "returns an error for text without a PEM entry" do
      assert JWS.key("not a key") == :error
    end

    test "returns an error for a PEM entry whose content is malformed" do
      pem = "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n"

      assert JWS.key(pem) == :error
    end

    test "returns an error for an encrypted key" do
      key = :public_key.generate_key({:rsa, 2048, 65_537})
      salt = :crypto.strong_rand_bytes(8)
      cipher = {{~c"DES-EDE3-CBC", salt}, ~c"secret"}
      entry = :public_key.pem_entry_encode(:RSAPrivateKey, key, cipher)
      pem = :public_key.pem_encode([entry])

      assert pem =~ "ENCRYPTED"
      assert JWS.key(pem) == :error
    end

    test "returns an error for a public key" do
      ec_private_key(parameters: parameters, publicKey: point) =
        :public_key.generate_key({:namedCurve, :secp256r1})

      entry = :public_key.pem_entry_encode(:SubjectPublicKeyInfo, {{:ECPoint, point}, parameters})
      pem = :public_key.pem_encode([entry])

      assert JWS.key(pem) == :error
    end

    test "returns an error for text with more than one PEM entry" do
      key = :public_key.generate_key({:namedCurve, :secp256r1})
      entry = :public_key.pem_entry_encode(:PrivateKeyInfo, key)
      pem = :public_key.pem_encode([entry, entry])

      assert JWS.key(pem) == :error
    end

    for {label, form} <- [
          {"cut off before its END line", :unended},
          {"cut off inside its body", :cut},
          {"with a character removed from its body", :shortened},
          {"with a character outside base64 in its body", :starred},
          {"that is a BEGIN line alone", :begun}
        ] do
      test "returns an error for a key #{label}" do
        key = :public_key.generate_key({:namedCurve, :secp256r1})
        entry = :public_key.pem_entry_encode(:PrivateKeyInfo, key)
        pem = :public_key.pem_encode([entry])
        text = mangled(pem, unquote(form))

        assert JWS.key(text) == :error
      end
    end
  end

  describe "signs?/2" do
    test "ES256 takes a P-256 key" do
      assert JWS.signs?(:public_key.generate_key({:namedCurve, :secp256r1}), "ES256")
    end

    test "ES256 refuses a key on another curve and an RSA key" do
      refute JWS.signs?(:public_key.generate_key({:namedCurve, :secp384r1}), "ES256")
      refute JWS.signs?(:public_key.generate_key({:rsa, 2048, 65_537}), "ES256")
    end

    test "RS256 takes an RSA key and refuses an EC key" do
      assert JWS.signs?(:public_key.generate_key({:rsa, 2048, 65_537}), "RS256")
      refute JWS.signs?(:public_key.generate_key({:namedCurve, :secp256r1}), "RS256")
    end
  end
end
