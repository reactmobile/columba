defmodule Columba.Error do
  @moduledoc """
  A notification without a confirmed delivery to the push service.

  `class` names what the sender does next:

    * `:invalid_token` - the service reports the device token as invalid or
      unregistered. The sender drops the token.
    * `:rejected` - the service refused the notification or the credentials,
      or the pool's service has no request for the notification. The same
      input fails the same way on a later attempt.
    * `:unavailable` - the service did not process the notification. A later
      attempt is safe.
    * `:unconfirmed` - the notification went out on a connection and no verdict
      came back. The device may still receive it.

  `reason` is the service's error in snake case, or a local cause such as
  `:deadline` or `:connection_lost`. `:unrecognized` marks an error outside
  the service's documented table.

  `status` and `detail` are the HTTP status and the service's own text. For
  a local cause `status` is `nil` and `detail` is the cause in full.

  With `:no_authorization`, `detail` is what the pool's credential source
  last failed with, or `nil` when the source is still running.

  A source that crashed is `{:exit, names}`. `names` are the tags, the
  exception module and the first stack frame of what it crashed with,
  with every other value left out.

  `retry_after_ms` is the wait before another attempt: an FCM response's
  `retry-after` header, or the wait the service's documentation gives for
  the error.

  `invalidated_at` is the time APNs confirmed the token invalid.

  `id` is the `apns-id` header of an APNs error response, the identifier
  APNs knows the notification by.
  """

  @type class :: :invalid_token | :rejected | :unavailable | :unconfirmed

  @type t :: %__MODULE__{
          class: class(),
          reason: atom(),
          status: 100..599 | nil,
          detail: term(),
          retry_after_ms: non_neg_integer() | nil,
          invalidated_at: DateTime.t() | nil,
          id: String.t() | nil
        }

  defexception [:class, :reason, :status, :detail, :retry_after_ms, :invalidated_at, :id]

  @impl Exception
  def message(%__MODULE__{class: class, reason: reason, status: status, detail: detail}) do
    "#{class}: #{reason}" <> particulars(status, detail)
  end

  defp particulars(nil, nil), do: ""
  defp particulars(nil, detail), do: " (#{inspect(detail)})"
  defp particulars(status, nil), do: " (HTTP #{status})"
  defp particulars(status, detail) when is_binary(detail), do: " (HTTP #{status}, #{detail})"
  defp particulars(status, detail), do: " (HTTP #{status}, #{inspect(detail)})"
end
