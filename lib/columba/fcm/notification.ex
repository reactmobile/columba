defmodule Columba.FCM.Notification do
  @moduledoc """
  One message for one FCM target.

  `target` names the recipient with the key the FCM `Message` resource uses
  for it:

    * `{:token, token}` - a registration token. The `Message` reference
      marks the field deprecated in favour of `fid`.
    * `{:fid, fid}` - a Firebase Installation ID.
    * `{:topic, name}` - a topic name, without the `/topics/` prefix.
    * `{:condition, expression}` - a condition over topics.

  `message` is a map of the remaining `Message` fields under their JSON
  names, such as `"notification"`, `"data"`, `"android"` and `"apns"`. The
  request adds the target to it.

  `validate_only` asks FCM to check the request without delivering it.
  """

  @type target :: {:token | :fid | :topic | :condition, String.t()}

  @type t :: %__MODULE__{
          target: target(),
          message: map(),
          validate_only: boolean()
        }

  @enforce_keys [:target]
  defstruct [:target, message: %{}, validate_only: false]

  @doc """
  Builds a message for a target.

      iex> Columba.FCM.Notification.new({:topic, "weather"}, %{"data" => %{"alert" => "rain"}})
      %Columba.FCM.Notification{
        target: {:topic, "weather"},
        message: %{"data" => %{"alert" => "rain"}},
        validate_only: false
      }

  """
  @spec new(target(), map()) :: t()
  def new({kind, value} = target, message \\ %{})
      when kind in [:token, :fid, :topic, :condition] and is_binary(value) and is_map(message) do
    %__MODULE__{target: target, message: message}
  end
end
