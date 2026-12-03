defmodule Columba.Receipt do
  @moduledoc """
  The push service's acceptance of one notification.

  `id` is the identifier the service assigned: the `apns-id` header for APNs,
  the message `name` for FCM.
  """

  @type t :: %__MODULE__{id: String.t() | nil}

  defstruct [:id]
end
