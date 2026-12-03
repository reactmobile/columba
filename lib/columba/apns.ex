defmodule Columba.APNS do
  @moduledoc """
  The Apple Push Notification service.
  """

  @behaviour Columba.Service

  alias Columba.APNS.Notification
  alias Columba.Error
  alias Columba.Receipt

  @server_error_retry_ms :timer.minutes(15)

  @reasons %{
    "BadCollapseId" => {:bad_collapse_id, :rejected},
    "BadDeviceToken" => {:bad_device_token, :invalid_token},
    "BadExpirationDate" => {:bad_expiration_date, :rejected},
    "BadMessageId" => {:bad_message_id, :rejected},
    "BadPriority" => {:bad_priority, :rejected},
    "BadTopic" => {:bad_topic, :rejected},
    "DeviceTokenNotForTopic" => {:device_token_not_for_topic, :rejected},
    "DuplicateHeaders" => {:duplicate_headers, :rejected},
    "IdleTimeout" => {:idle_timeout, :unavailable},
    "InvalidPushType" => {:invalid_push_type, :rejected},
    "MissingDeviceToken" => {:missing_device_token, :rejected},
    "MissingTopic" => {:missing_topic, :rejected},
    "PayloadEmpty" => {:payload_empty, :rejected},
    "TopicDisallowed" => {:topic_disallowed, :rejected},
    "BadCertificate" => {:bad_certificate, :rejected},
    "BadCertificateEnvironment" => {:bad_certificate_environment, :rejected},
    "ExpiredProviderToken" => {:expired_provider_token, :unavailable},
    "Forbidden" => {:forbidden, :rejected},
    "InvalidProviderToken" => {:invalid_provider_token, :rejected},
    "MissingProviderToken" => {:missing_provider_token, :rejected},
    "UnrelatedKeyIdInToken" => {:unrelated_key_id_in_token, :rejected},
    "BadEnvironmentKeyIdInToken" => {:bad_environment_key_id_in_token, :rejected},
    "BadPath" => {:bad_path, :rejected},
    "MethodNotAllowed" => {:method_not_allowed, :rejected},
    "ExpiredToken" => {:expired_token, :invalid_token},
    "Unregistered" => {:unregistered, :invalid_token},
    "PayloadTooLarge" => {:payload_too_large, :rejected},
    "TooManyProviderTokenUpdates" => {:too_many_provider_token_updates, :unavailable},
    "TooManyRequests" => {:too_many_requests, :unavailable},
    "InternalServerError" => {:internal_server_error, :unavailable},
    "ServiceUnavailable" => {:service_unavailable, :unavailable},
    "Shutdown" => {:shutdown, :unavailable}
  }

  @doc """
  Builds the request for one notification.

  `authorization` is the `bearer` provider token header on a token connection
  and `nil` on a certificate connection.
  """
  @impl Columba.Service
  def request(%Notification{} = notification, _config, authorization) do
    path = "/3/device/" <> notification.device_token
    body = JSON.encode_to_iodata!(notification.payload)
    push_type = Atom.to_string(notification.push_type)
    expiration = text(notification.expiration)
    priority = text(notification.priority)

    headers =
      [
        {"authorization", authorization},
        {"apns-id", notification.id},
        {"apns-push-type", push_type},
        {"apns-expiration", expiration},
        {"apns-priority", priority},
        {"apns-topic", notification.topic},
        {"apns-collapse-id", notification.collapse_id}
      ]
      |> Enum.reject(&match?({_name, nil}, &1))

    {path, headers, body}
  end

  @doc """
  Reads an APNs response as a receipt or an error.

  Reason strings and the 15 minute wait on a 5XX follow Apple's "Handling
  notification responses from APNs".
  """
  @impl Columba.Service
  def response(200, headers, _body) do
    id = :proplists.get_value("apns-id", headers, nil)

    {:ok, %Receipt{id: id}}
  end

  def response(status, _headers, body) do
    body
    |> JSON.decode()
    |> verdict(status)
  end

  defp verdict({:ok, %{"reason" => wire} = decoded}, status) when is_binary(wire) do
    fallback = {:unrecognized, status_class(status)}
    {reason, class} = Map.get(@reasons, wire, fallback)
    timestamp = Map.get(decoded, "timestamp")

    {:error,
     %Error{
       class: class,
       reason: reason,
       status: status,
       detail: wire,
       retry_after_ms: retry_after_ms(status),
       invalidated_at: invalidated_at(timestamp)
     }}
  end

  defp verdict(_undecoded, status) do
    {:error,
     %Error{
       class: status_class(status),
       reason: :unrecognized,
       status: status,
       retry_after_ms: retry_after_ms(status)
     }}
  end

  defp status_class(410), do: :invalid_token
  defp status_class(429), do: :unavailable
  defp status_class(status) when status >= 500, do: :unavailable
  defp status_class(_status), do: :rejected

  defp retry_after_ms(status) when status >= 500, do: @server_error_retry_ms
  defp retry_after_ms(_status), do: nil

  defp invalidated_at(timestamp) when is_integer(timestamp) do
    DateTime.from_unix!(timestamp, :millisecond)
  end

  defp invalidated_at(_absent), do: nil

  defp text(nil), do: nil
  defp text(integer) when is_integer(integer), do: Integer.to_string(integer)
end
