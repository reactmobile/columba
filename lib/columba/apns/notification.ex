defmodule Columba.APNS.Notification do
  @moduledoc """
  One notification for one device token, as APNs takes it.

  The fields map onto the request Apple documents in "Sending notification
  requests to APNs":

    * `device_token` - the hexadecimal device token in the request path.
    * `topic` - the `apns-topic` header, the app's bundle ID with any suffix
      the push type calls for.
    * `push_type` - the `apns-push-type` header.
    * `id` - the `apns-id` header, a canonical UUID. APNs creates one when it
      is absent.
    * `expiration` - the `apns-expiration` header in UNIX epoch seconds. `0`
      asks for a single delivery attempt without storage.
    * `priority` - the `apns-priority` header: `10`, `5` or `1`.
    * `collapse_id` - the `apns-collapse-id` header, at most 64 bytes.
    * `payload` - the JSON body.

  A `nil` field leaves its header out of the request.
  """

  @type push_type ::
          :accessory
          | :alert
          | :background
          | :complication
          | :controls
          | :fileprovider
          | :liveactivity
          | :location
          | :mdm
          | :pushtotalk
          | :voip
          | :widgets

  @type t :: %__MODULE__{
          device_token: String.t(),
          topic: String.t() | nil,
          push_type: push_type() | nil,
          id: String.t() | nil,
          expiration: non_neg_integer() | nil,
          priority: 1 | 5 | 10 | nil,
          collapse_id: String.t() | nil,
          payload: map()
        }

  @enforce_keys [:device_token]
  defstruct [
    :device_token,
    :topic,
    :id,
    :expiration,
    :priority,
    :collapse_id,
    push_type: :alert,
    payload: %{}
  ]

  @doc """
  Builds an alert notification for a device token and topic.
  """
  @spec new(String.t(), String.t()) :: t()
  def new(device_token, topic) when is_binary(device_token) and is_binary(topic) do
    %__MODULE__{device_token: device_token, topic: topic}
  end

  @doc """
  Sets one key of the payload's `aps` dictionary.

      iex> "00fc13ad"
      ...> |> Columba.APNS.Notification.new("com.example.MyApp")
      ...> |> Columba.APNS.Notification.put_aps("alert", "Hello")
      ...> |> Map.fetch!(:payload)
      %{"aps" => %{"alert" => "Hello"}}

  """
  @spec put_aps(t(), String.t(), term()) :: t()
  def put_aps(%__MODULE__{payload: payload} = notification, key, value) when is_binary(key) do
    aps =
      payload
      |> Map.get("aps", %{})
      |> Map.put(key, value)

    %{notification | payload: Map.put(payload, "aps", aps)}
  end

  @doc """
  Sets one top-level key of the payload, beside the `aps` dictionary.
  """
  @spec put_custom(t(), String.t(), term()) :: t()
  def put_custom(%__MODULE__{payload: payload} = notification, key, value) when is_binary(key) do
    %{notification | payload: Map.put(payload, key, value)}
  end
end
