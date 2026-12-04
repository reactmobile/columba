defmodule Columba.RaisingService do
  @moduledoc false

  @behaviour Columba.Service

  alias Columba.APNS
  alias Columba.APNS.Notification

  @impl Columba.Service
  def request(%Notification{topic: "raise"}, _config), do: raise("the service raised")
  def request(notification, config), do: APNS.request(notification, config)

  @impl Columba.Service
  defdelegate response(status, headers, body), to: APNS
end
