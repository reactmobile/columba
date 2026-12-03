defmodule Columba.JWS do
  @moduledoc false

  @type key :: :public_key.private_key()

  @doc """
  Decodes the PEM text of a private key: PKCS #8 or SEC 1 for EC keys, PKCS #8
  or PKCS #1 for RSA keys.
  """
  @spec key(String.t()) :: key()
  def key(pem) when is_binary(pem) do
    [entry] = :public_key.pem_decode(pem)

    :public_key.pem_entry_decode(entry)
  end

  @doc """
  Signs `claims` into a JWS compact serialization.

  `header["alg"]` selects the algorithm: `"ES256"` with a P-256 key or
  `"RS256"` with an RSA key.
  """
  @spec sign(%{required(String.t()) => term()}, %{required(String.t()) => term()}, key()) ::
          String.t()
  def sign(%{"alg" => algorithm} = header, claims, key) do
    signing_input = segment(header) <> "." <> segment(claims)

    signature =
      signing_input
      |> :public_key.sign(:sha256, key)
      |> octets(algorithm)
      |> Base.url_encode64(padding: false)

    signing_input <> "." <> signature
  end

  defp segment(fields) do
    fields
    |> JSON.encode!()
    |> Base.url_encode64(padding: false)
  end

  # JWS ES256 carries R and S as two 32-octet big-endian integers. OTP signs
  # into the DER `ECDSA-Sig-Value` sequence.
  defp octets(der, "ES256") do
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)

    <<r::unsigned-big-256, s::unsigned-big-256>>
  end

  defp octets(signature, "RS256"), do: signature
end
