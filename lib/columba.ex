defmodule Columba do
  @moduledoc """
  Push notification delivery to APNs and FCM over HTTP/2.
  """

  alias Columba.Authorization
  alias Columba.Connection
  alias Columba.Error
  alias Columba.Pool
  alias Columba.Receipt
  alias Columba.Router

  @default_timeout_ms 10_000
  @attempts_per_budget 3
  @first_pause_ms 25
  @longest_pause_ms 500

  @type notification :: Columba.APNS.Notification.t() | Columba.FCM.Notification.t()

  @type option ::
          {:timeout, pos_integer()}
          | {:attempt_timeout, pos_integer()}
          | {:delivery, :at_most_once | :at_least_once}

  @doc """
  Sends one notification through `pool` and waits for the service's verdict.

  ## Options

    * `:timeout` - the whole budget in milliseconds, default `10_000`
    * `:attempt_timeout` - how long one connection has to send the request in
      milliseconds, default a third of `:timeout`
    * `:delivery` - `:at_most_once` (default) or `:at_least_once`

  A request left unsent by one connection goes to another while the budget
  lasts, then returns `:unavailable`.

  With `:at_most_once` a sent request waits for its reply until `:timeout`
  and then returns `:unconfirmed`.

  With `:at_least_once` a sent request waits until `:attempt_timeout`. It is
  then cancelled and sent again on another connection, and the device may
  receive it more than once.

  Raises `ArgumentError` when no pool runs under `pool`.
  """
  @spec push(Pool.name(), notification(), [option()]) :: {:ok, Receipt.t()} | {:error, Error.t()}
  def push(pool, notification, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout_ms)
    attempt_share = div(timeout, @attempts_per_budget)
    attempt_timeout = Keyword.get(opts, :attempt_timeout, attempt_share)
    delivery = Keyword.get(opts, :delivery, :at_most_once)
    static = Pool.config(pool)
    deadline = System.monotonic_time(:millisecond) + timeout

    attempt(%{
      pool: pool,
      static: static,
      notification: notification,
      deadline: deadline,
      attempt_timeout: attempt_timeout,
      delivery: delivery,
      tried: [],
      attempt: 1
    })
  end

  defp attempt(%{static: %{authorized?: false}} = push), do: route(push, nil)

  defp attempt(push) do
    case Authorization.fetch(push.pool, push.deadline) do
      {:ok, authorization} -> route(push, authorization)
      {:error, :deadline} -> {:error, %Error{class: :unavailable, reason: :no_authorization}}
      {:error, :down} -> again(push, :unavailable, :no_authorization)
    end
  end

  defp route(push, authorization) do
    push.pool
    |> Pool.connections()
    |> Router.pick(push.tried)
    |> post(push, authorization)
  end

  defp post(nil, push, _authorization), do: again(push, :unavailable, :no_connection)

  defp post(connection, push, authorization) do
    %{service: service, service_config: service_config} = push.static
    request = service.request(push.notification, service_config, authorization)
    now = System.monotonic_time(:millisecond)
    send_by = min(now + push.attempt_timeout, push.deadline)
    reply_by = reply_by(push.delivery, send_by, push.deadline)

    connection
    |> Connection.request(request, send_by, reply_by)
    |> conclude(%{push | tried: [connection | push.tried]})
  end

  defp reply_by(:at_most_once, _send_by, deadline), do: deadline
  defp reply_by(:at_least_once, send_by, _deadline), do: send_by

  defp conclude({:ok, status, headers, body}, push) do
    push.static.service.response(status, headers, body)
  end

  defp conclude({:error, :not_sent, cause}, push), do: again(push, :unavailable, cause)

  defp conclude({:error, :unconfirmed, cause}, %{delivery: :at_least_once} = push) do
    again(push, :unconfirmed, cause)
  end

  defp conclude({:error, class, cause}, _push), do: {:error, local_error(class, cause)}

  defp again(push, class, cause) do
    pause = pause_ms(push.attempt)
    remaining = push.deadline - System.monotonic_time(:millisecond)

    resume(push, class, cause, pause, remaining)
  end

  defp resume(push, _class, _cause, pause, remaining) when pause < remaining do
    Process.sleep(pause)

    attempt(%{push | attempt: push.attempt + 1})
  end

  defp resume(_push, class, cause, _pause, _remaining), do: {:error, local_error(class, cause)}

  defp pause_ms(1), do: 0

  defp pause_ms(attempt) do
    doubled = @first_pause_ms * Integer.pow(2, attempt - 2)

    min(doubled, @longest_pause_ms)
  end

  defp local_error(class, cause) when is_atom(cause), do: %Error{class: class, reason: cause}

  defp local_error(class, cause) when is_tuple(cause) do
    %Error{class: class, reason: elem(cause, 0), detail: cause}
  end
end
