defmodule Columba.APNS.ProviderToken do
  @moduledoc false

  alias Columba.JWS

  @doc """
  Signs a provider token: an ES256 JWT with `alg` and `kid` in the header and
  `iss` and `iat` in the claims.

  `issued_at` is in seconds since the epoch.
  """
  @spec sign(JWS.key(), String.t(), String.t(), integer()) :: String.t()
  def sign(key, key_id, team_id, issued_at) do
    JWS.sign(%{"alg" => "ES256", "kid" => key_id}, %{"iss" => team_id, "iat" => issued_at}, key)
  end
end
