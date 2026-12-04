defmodule Columba.FCM.ServiceAccount do
  @moduledoc false

  alias Columba.Crash
  alias Columba.Dial
  alias Columba.JWS
  alias Columba.Service
  alias Mint.HTTP

  @scope "https://www.googleapis.com/auth/firebase.messaging"
  @grant_type "urn:ietf:params:oauth:grant-type:jwt-bearer"
  @assertion_lifetime_s 3600
  @default_timeout_ms 10_000

  @typedoc "The decoded JSON of a service account key file."
  @type t :: %{required(String.t()) => String.t()}

  @type refusal :: {:token_endpoint, 100..599, binary()}
  @type ungranted :: {:token_endpoint, :ungranted, fields :: [String.t()]}
  @type failure :: {:token_endpoint, cause :: term()}

  @doc """
  Checks that `account` has what `fetch/2` reads: `client_email`, an RSA
  `private_key` and an http or https `token_uri`.

  The messages leave the account's values out.
  """
  @spec validate(term()) :: :ok | {:error, String.t()}
  def validate(%{"client_email" => email, "private_key" => pem, "token_uri" => token_uri})
      when is_binary(email) and is_binary(pem) and is_binary(token_uri) do
    with {:ok, key} <- JWS.key(pem),
         true <- JWS.signs?(key, "RS256") do
      token_uri
      |> URI.new()
      |> located()
    else
      _unfit ->
        {:error, "expected private_key to be the PEM text of an unencrypted RSA private key"}
    end
  end

  def validate(_other) do
    {:error, "expected a service account with client_email, private_key and token_uri"}
  end

  @doc """
  Exchanges a fresh assertion for an access token at the account's token URI.

  The exchange runs on its own connection, which is closed on return.

  ## Options

    * `:timeout` - the budget for the whole exchange in milliseconds,
      default `10_000`
    * `:protocols` - the protocols offered to the token endpoint, default
      `[:http1, :http2]`
    * `:transport_opts` - options for the socket
  """
  @spec fetch(t(), keyword()) ::
          {:ok, authorization :: String.t(), expires_in_ms :: pos_integer()}
          | {:error, refusal() | ungranted() | failure()}
  def fetch(account, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout_ms)
    protocols = Keyword.get(opts, :protocols, [:http1, :http2])
    deadline = System.monotonic_time(:millisecond) + timeout
    issued_at = System.os_time(:second)
    {uri, headers, body} = token_request(account, issued_at)
    scheme = scheme(uri.scheme)
    target = target(uri)

    transport_opts =
      opts
      |> Keyword.get(:transport_opts, [])
      |> Keyword.put(:timeout, timeout)

    connect_opts = [mode: :passive, protocols: protocols, transport_opts: transport_opts]

    scheme
    |> connect(uri.host, uri.port, connect_opts)
    |> post(target, headers, body)
    |> collect(deadline)
  end

  @doc """
  Signs the JWT a service account presents to its token endpoint.

  `issued_at` is in seconds since the epoch.
  """
  @spec assertion(t(), integer()) :: String.t()
  def assertion(
        %{"client_email" => email, "private_key" => pem, "token_uri" => token_uri} = account,
        issued_at
      ) do
    {:ok, key} = JWS.key(pem)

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

  A status other than 200 comes back with its body. A 200 without a token and
  an integer lifetime comes back as `:ungranted` with the names of the fields
  it carried, and their values left out.
  """
  @spec token_response(100..599, binary()) ::
          {:ok, authorization :: String.t(), expires_in_ms :: pos_integer()}
          | {:error, refusal() | ungranted()}
  def token_response(200, body) do
    body
    |> JSON.decode()
    |> granted()
  end

  def token_response(status, body), do: {:error, {:token_endpoint, status, body}}

  defp located({:ok, %URI{scheme: scheme, host: host}})
       when scheme in ["https", "http"] and is_binary(host) and host != "" do
    :ok
  end

  defp located(_other), do: {:error, "expected token_uri to be an http or https URI"}

  # `:ssl.connect/4` exits with the terms its process crashed on, and they
  # can include bytes of a key among the socket options.
  defp connect(scheme, host, port, connect_opts) do
    HTTP.connect(scheme, host, port, connect_opts)
  catch
    kind, reason -> {:crashed, Crash.names(kind, reason, __STACKTRACE__)}
  end

  defp scheme("https"), do: :https
  defp scheme("http"), do: :http

  defp target(uri) do
    path = uri.path || "/"

    URI.to_string(%URI{path: path, query: uri.query})
  end

  defp post({:ok, conn}, target, headers, body) do
    case HTTP.request(conn, "POST", target, headers, body) do
      {:ok, conn, ref} -> {:ok, conn, ref}
      {:error, conn, cause} -> abandon(conn, cause)
    end
  end

  defp post({:error, cause}, _target, _headers, _body) do
    reason = Dial.reason(cause.reason)

    {:error, {:token_endpoint, reason}}
  end

  defp post({:crashed, names}, _target, _headers, _body), do: {:error, {:token_endpoint, names}}

  defp collect({:ok, conn, ref}, deadline) do
    collect(conn, ref, deadline, %{status: nil, body: [], done?: false, failure: nil})
  end

  defp collect({:error, _failure} = error, _deadline), do: error

  defp collect(conn, ref, deadline, reply) do
    remaining = deadline - System.monotonic_time(:millisecond)
    wait = max(remaining, 0)

    case HTTP.recv(conn, 0, wait) do
      {:ok, conn, parts} ->
        parts
        |> Enum.reduce(reply, &part(&1, ref, &2))
        |> continue(conn, ref, deadline)

      {:error, conn, cause, _parts} ->
        abandon(conn, cause)
    end
  end

  defp part({:status, ref, status}, ref, reply), do: %{reply | status: status}
  defp part({:data, ref, chunk}, ref, reply), do: %{reply | body: [reply.body, chunk]}
  defp part({:done, ref}, ref, reply), do: %{reply | done?: true}
  defp part({:error, ref, cause}, ref, reply), do: %{reply | failure: cause}
  defp part(_other, _ref, reply), do: reply

  defp continue(%{failure: nil, done?: true} = reply, conn, _ref, _deadline) do
    {:ok, _closed} = HTTP.close(conn)
    body = IO.iodata_to_binary(reply.body)

    token_response(reply.status, body)
  end

  defp continue(%{failure: nil} = reply, conn, ref, deadline) do
    collect(conn, ref, deadline, reply)
  end

  defp continue(%{failure: cause}, conn, _ref, _deadline), do: abandon(conn, cause)

  defp abandon(conn, cause) do
    {:ok, _closed} = HTTP.close(conn)

    {:error, {:token_endpoint, cause.reason}}
  end

  defp header(%{"private_key_id" => key_id}) do
    %{"alg" => "RS256", "typ" => "JWT", "kid" => key_id}
  end

  defp header(_account), do: %{"alg" => "RS256", "typ" => "JWT"}

  defp granted({:ok, %{"access_token" => token, "expires_in" => expires_in}})
       when is_binary(token) and is_integer(expires_in) and expires_in > 0 do
    {:ok, "Bearer " <> token, :timer.seconds(expires_in)}
  end

  defp granted({:ok, %{} = answer}) do
    fields =
      answer
      |> Map.keys()
      |> Enum.sort()

    {:error, {:token_endpoint, :ungranted, fields}}
  end

  defp granted(_undecoded), do: {:error, {:token_endpoint, :ungranted, []}}
end
