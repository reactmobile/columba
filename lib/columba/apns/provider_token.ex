defmodule Columba.APNS.ProviderToken do
  @moduledoc false

  @doc """
  Decodes the PEM text of an APNs token signing key, the content of a `.p8`
  file.
  """
  @spec key(String.t()) :: :public_key.private_key()
  def key(pem) when is_binary(pem) do
    [entry] = :public_key.pem_decode(pem)

    :public_key.pem_entry_decode(entry)
  end

  @doc """
  Signs a provider token: an ES256 JWT with `alg` and `kid` in the header and
  `iss` and `iat` in the claims.

  `issued_at` is in seconds since the epoch.
  """
  @spec sign(:public_key.private_key(), String.t(), String.t(), integer()) :: String.t()
  def sign(key, key_id, team_id, issued_at) do
    header = segment(%{"alg" => "ES256", "kid" => key_id})
    claims = segment(%{"iss" => team_id, "iat" => issued_at})
    signing_input = header <> "." <> claims

    signature =
      signing_input
      |> :public_key.sign(:sha256, key)
      |> concatenated()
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
  defp concatenated(der) do
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)

    <<r::unsigned-big-256, s::unsigned-big-256>>
  end
end
