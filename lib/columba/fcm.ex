defmodule Columba.FCM do
  @moduledoc """
  Firebase Cloud Messaging, through the HTTP v1 API.
  """

  @behaviour Columba.Service

  alias Columba.Error
  alias Columba.FCM.Notification
  alias Columba.Receipt

  @fcm_error "type.googleapis.com/google.firebase.fcm.v1.FcmError"

  @first_retry_ms 1_000
  @quota_retry_ms :timer.minutes(1)

  @codes %{
    "UNSPECIFIED_ERROR" => :unspecified_error,
    "INVALID_ARGUMENT" => :invalid_argument,
    "UNREGISTERED" => :unregistered,
    "SENDER_ID_MISMATCH" => :sender_id_mismatch,
    "QUOTA_EXCEEDED" => :quota_exceeded,
    "UNAVAILABLE" => :unavailable,
    "INTERNAL" => :internal,
    "THIRD_PARTY_AUTH_ERROR" => :third_party_auth_error,
    "THIRD_PARTY_PERMISSION_DENIED" => :third_party_permission_denied
  }

  @rejections [
    :invalid_argument,
    :sender_id_mismatch,
    :third_party_auth_error,
    :third_party_permission_denied
  ]

  @doc """
  Builds the `messages:send` request for one notification.

  `config.project` is the Firebase project ID. `authorization` is the
  `Bearer` access token header.
  """
  @impl Columba.Service
  def request(
        %Notification{target: {kind, value}} = notification,
        %{project: project},
        authorization
      ) do
    path = "/v1/projects/" <> project <> "/messages:send"
    key = Atom.to_string(kind)
    message = Map.put(notification.message, key, value)

    body =
      %{"message" => message}
      |> put_validate_only(notification.validate_only)
      |> JSON.encode_to_iodata!()

    headers = [{"authorization", authorization}, {"content-type", "application/json"}]

    {path, headers, body}
  end

  @doc """
  Reads an FCM response as a receipt or an error.

  The reason comes from the `FcmError` detail, or from the error's `status`
  field when the detail is absent. Codes and first retry waits follow
  Firebase's `ErrorCode` reference.
  """
  @impl Columba.Service
  def response(200, _headers, body) do
    body
    |> JSON.decode()
    |> receipt()
  end

  def response(status, headers, body) do
    body
    |> JSON.decode()
    |> verdict(status, headers)
  end

  defp put_validate_only(body, true), do: Map.put(body, "validate_only", true)
  defp put_validate_only(body, false), do: body

  defp receipt({:ok, %{"name" => name}}) when is_binary(name), do: {:ok, %Receipt{id: name}}
  defp receipt(_unnamed), do: {:ok, %Receipt{}}

  defp verdict({:ok, %{"error" => %{} = error}}, status, headers) do
    reason = reason(error)

    {:error,
     %Error{
       class: class(reason, status),
       reason: reason,
       status: status,
       detail: Map.get(error, "message"),
       retry_after_ms: retry_after_ms(reason, headers)
     }}
  end

  defp verdict(_undecoded, status, headers) do
    {:error,
     %Error{
       class: class(:unrecognized, status),
       reason: :unrecognized,
       status: status,
       retry_after_ms: retry_after_ms(:unrecognized, headers)
     }}
  end

  defp reason(error) do
    status = Map.get(error, "status")

    details =
      error
      |> Map.get("details")
      |> List.wrap()

    codes = for %{"@type" => @fcm_error, "errorCode" => code} <- details, do: code
    code = List.first(codes, status)

    Map.get(@codes, code, :unrecognized)
  end

  defp class(:unregistered, _status), do: :invalid_token

  defp class(reason, _status) when reason in [:quota_exceeded, :unavailable, :internal],
    do: :unavailable

  defp class(reason, _status) when reason in @rejections, do: :rejected
  defp class(_unclassified, 429), do: :unavailable
  defp class(_unclassified, status) when status >= 500, do: :unavailable
  defp class(_unclassified, _status), do: :rejected

  defp retry_after_ms(:quota_exceeded, headers), do: header_ms(headers, @quota_retry_ms)

  defp retry_after_ms(reason, headers) when reason in [:unavailable, :internal] do
    header_ms(headers, @first_retry_ms)
  end

  defp retry_after_ms(_reason, _headers), do: nil

  defp header_ms(headers, default_ms) do
    "retry-after"
    |> :proplists.get_value(headers, "")
    |> Integer.parse()
    |> seconds_to_ms(default_ms)
  end

  defp seconds_to_ms({seconds, ""}, _default_ms) when seconds >= 0, do: :timer.seconds(seconds)
  defp seconds_to_ms(_unparsed, default_ms), do: default_ms
end
