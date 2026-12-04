defmodule Columba.JWS do
  @moduledoc false

  require Record

  @hrl "public_key/include/public_key.hrl"
  @p256 {1, 2, 840, 10_045, 3, 1, 7}

  Record.defrecordp(:ec_private_key, :ECPrivateKey, Record.extract(:ECPrivateKey, from_lib: @hrl))

  @type key :: :public_key.private_key()

  @doc """
  Decodes PEM text that contains one unencrypted private key: PKCS #8 or SEC 1
  for EC keys, PKCS #8 or PKCS #1 for RSA keys.

  `:public_key` raises on PEM or DER it fails to parse, and the error includes
  the input. Malformed or unsupported input returns `:error`.
  """
  @spec key(String.t()) :: {:ok, key()} | :error
  def key(pem) when is_binary(pem) do
    pem
    |> :public_key.pem_decode()
    |> decode()
  rescue
    _malformed -> :error
  end

  @doc """
  Reports whether `key` signs under `algorithm`: `"ES256"` takes a P-256 key
  and `"RS256"` an RSA key.
  """
  @spec signs?(key(), String.t()) :: boolean()
  def signs?(ec_private_key(parameters: {:namedCurve, @p256}), "ES256"), do: true
  def signs?(key, "RS256") when Record.is_record(key, :RSAPrivateKey), do: true
  def signs?(_key, _algorithm), do: false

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

  defp decode([{_type, _der, :not_encrypted} = entry]) do
    entry
    |> :public_key.pem_entry_decode()
    |> private()
  end

  defp decode(_entries), do: :error

  defp private(key)
       when Record.is_record(key, :ECPrivateKey) or Record.is_record(key, :RSAPrivateKey) do
    {:ok, key}
  end

  defp private(_other), do: :error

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
