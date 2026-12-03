defmodule Columba.FCM.ServiceAccount do
  @moduledoc false

  alias Columba.JWS
  alias Columba.Service

  @scope "https://www.googleapis.com/auth/firebase.messaging"
  @grant_type "urn:ietf:params:oauth:grant-type:jwt-bearer"
  @assertion_lifetime_s 3600

  @typedoc "The decoded JSON of a service account key file."
  @type t :: %{required(String.t()) => String.t()}

  @doc """
  Signs the JWT a service account presents to its token endpoint.

  `issued_at` is in seconds since the epoch.
  """
  @spec assertion(t(), integer()) :: String.t()
  def assertion(
        %{"client_email" => email, "private_key" => pem, "token_uri" => token_uri} = account,
        issued_at
      ) do
    key = JWS.key(pem)

    claims = %{
      "iss" => email,
      "scope" => @scope,
      "aud" => token_uri,
      "iat" => issued_at,
      "exp" => issued_at + @assertion_lifetime_s
    }

    account
    |> header()
    |> JWS.sign(claims, key)
  end

  @doc """
  Builds the access token request: the token URI, the headers and the form
  body.
  """
  @spec token_request(t(), integer()) :: {URI.t(), Service.headers(), String.t()}
  def token_request(%{"token_uri" => token_uri} = account, issued_at) do
    uri = URI.parse(token_uri)
    assertion = assertion(account, issued_at)
    body = URI.encode_query([{"grant_type", @grant_type}, {"assertion", assertion}])

    {uri, [{"content-type", "application/x-www-form-urlencoded"}], body}
  end

  @doc """
  Reads the token endpoint's response as an `authorization` header value and
  the token's lifetime in milliseconds.
  """
  @spec token_response(100..599, binary()) ::
          {:ok, authorization :: String.t(), expires_in_ms :: pos_integer()}
          | {:error, {:token_endpoint, 100..599, binary()}}
  def token_response(200, body) do
    body
    |> JSON.decode()
    |> granted(body)
  end

  def token_response(status, body), do: {:error, {:token_endpoint, status, body}}

  defp header(%{"private_key_id" => key_id}) do
    %{"alg" => "RS256", "typ" => "JWT", "kid" => key_id}
  end

  defp header(_account), do: %{"alg" => "RS256", "typ" => "JWT"}

  defp granted({:ok, %{"access_token" => token, "expires_in" => expires_in}}, _body)
       when is_binary(token) and is_integer(expires_in) and expires_in > 0 do
    {:ok, "Bearer " <> token, :timer.seconds(expires_in)}
  end

  defp granted(_ungranted, body), do: {:error, {:token_endpoint, 200, body}}
end
