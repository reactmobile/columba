defmodule Columba do
  @moduledoc """
  Push notification delivery to APNs and FCM over HTTP/2.

  A pool keeps the connections for one push credential. It starts under the
  application's supervisor through `Columba.APNS` or `Columba.FCM`:

      children = [
        {Columba.APNS,
         name: MyApp.APNS,
         authentication: {:token, key: p8, key_id: "ABC123DEFG", team_id: "DEF123GHIJ"}},
        {Columba.FCM, name: MyApp.FCM, authentication: {:service_account, json}}
      ]

  `push/3` sends one notification through a pool and returns the service's
  verdict:

      notification =
        device_token
        |> Columba.APNS.Notification.new("com.example.MyApp")
        |> Columba.APNS.Notification.put_aps("alert", "Front door opened")

      case Columba.push(MyApp.APNS, notification) do
        {:ok, %Columba.Receipt{}} -> :sent
        {:error, %Columba.Error{class: :invalid_token}} -> :drop_the_token
        {:error, %Columba.Error{class: :rejected}} -> :fix_the_notification
        {:error, %Columba.Error{class: :unavailable}} -> :send_again_later
        {:error, %Columba.Error{class: :unconfirmed}} -> :possibly_delivered
      end

  `push_many/3` sends a list under one budget. `Columba.Error` describes the
  error classes and `Columba.Telemetry` the events.
  """

  alias Columba.Authorization
  alias Columba.Backoff
  alias Columba.Connection
  alias Columba.Error
  alias Columba.Pool
  alias Columba.Receipt
  alias Columba.Router

  @attempts_per_budget 3
  @first_pause_ms 25
  @longest_pause_ms 500
  @batch_grace_ms 5_000

  # `receive` waits `0xFFFFFFFF` milliseconds at most. Every wait of a push
  # is its timeout plus a grace of `@batch_grace_ms` or less.
  @longest_timeout_ms 0xFFFFFFFF - @batch_grace_ms

  @push_options [
    timeout: [
      type: {:in, 1..@longest_timeout_ms},
      type_doc: "`t:pos_integer/0`",
      default: 10_000,
      doc: "The whole budget in milliseconds, `4_294_962_295` at most."
    ],
    attempt_timeout: [
      type: :pos_integer,
      doc: """
      How long one connection has to send the request, in milliseconds. The
      default is a third of `:timeout`.
      """
    ],
    delivery: [
      type: {:in, [:at_most_once, :at_least_once]},
      default: :at_most_once,
      doc: "Whether a request that was sent may be sent again."
    ]
  ]

  @batch_options [
    max_concurrency: [
      type: :pos_integer,
      default: 1_000,
      doc: "How many notifications are under way at once."
    ]
  ]

  @push_schema NimbleOptions.new!(@push_options)
  @push_many_schema NimbleOptions.new!(@push_options ++ @batch_options)

  @typedoc "The name a pool runs under, its `:name` option."
  @type pool :: atom()

  @type notification :: Columba.APNS.Notification.t() | Columba.FCM.Notification.t()

  @type option ::
          {:timeout, pos_integer()}
          | {:attempt_timeout, pos_integer()}
          | {:delivery, :at_most_once | :at_least_once}

  @type result :: {:ok, Receipt.t()} | {:error, Error.t()}

  @doc """
  Sends one notification through `pool` and waits for the service's verdict.

  ## Options

  #{NimbleOptions.docs(@push_schema)}

  A request left unsent by one connection goes to another while the budget
  lasts, then returns `:unavailable`.

  With `:at_most_once` a sent request waits for its reply until `:timeout`
  and then returns `:unconfirmed`.

  With `:at_least_once` a sent request waits until `:attempt_timeout`. It is
  then cancelled and sent again on another connection, and the device may
  receive it more than once.

  Once one of its requests was sent, an `:at_least_once` push returns that
  request's `:unconfirmed` error in place of a later `:unavailable` one.

  An `:unavailable` verdict that names a wait is waited out and the request
  posted again while the wait fits the budget. Each further wait is at least
  twice the one before it.

  A notification the pool's service has no request for returns `:rejected`
  with `reason: :invalid_notification`, and nothing is sent.

  Its `detail` is `{:invalid_notification, field}`. `field` names the field
  at fault, and is `nil` for a notification of another service.

  Raises `ArgumentError` when no pool runs under `pool`, and
  `NimbleOptions.ValidationError` for an option outside the list above.
  """
  @spec push(pool(), notification(), [option()]) :: result()
  def push(pool, notification, opts \\ []) do
    opts = NimbleOptions.validate!(opts, @push_schema)
    plan = plan(pool, opts)

    deliver(notification, plan)
  end

  @doc """
  Sends notifications through `pool` side by side and returns one result for
  each, in their order.

  The notifications share one budget: `:timeout` runs from the call for all
  of them. A notification still waiting for its turn when the budget ends
  returns `:unavailable`.

  ## Options

  #{NimbleOptions.docs(@push_many_schema)}

  A notification whose push exits returns an `:unconfirmed` error with
  `reason: :exit` and what the push exited with in `detail`.

  Raises `ArgumentError` when no pool runs under `pool`, and
  `NimbleOptions.ValidationError` for an option outside the list above.
  """
  @spec push_many(pool(), [notification()], [option() | {:max_concurrency, pos_integer()}]) ::
          [result()]
  def push_many(pool, notifications, opts \\ []) do
    opts = NimbleOptions.validate!(opts, @push_many_schema)
    plan = plan(pool, opts)
    timeout = Keyword.fetch!(opts, :timeout)
    max_concurrency = Keyword.fetch!(opts, :max_concurrency)
    sealed = Enum.map(notifications, &sealed/1)

    pool
    |> Pool.tasks()
    |> Task.Supervisor.async_stream_nolink(sealed, &unsealed(&1, plan),
      max_concurrency: max_concurrency,
      timeout: timeout + @batch_grace_ms,
      on_timeout: :kill_task
    )
    |> Enum.map(&outcome/1)
  end

  # The crash report of a task prints the arguments it started with. A
  # function prints without the notification it closes over.
  defp sealed(notification), do: fn -> notification end

  defp unsealed(sealed, plan) do
    notification = sealed.()

    deliver(notification, plan)
  end

  defp plan(pool, opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    third = div(timeout, @attempts_per_budget)
    attempt_share = max(third, 1)
    attempt_timeout = Keyword.get(opts, :attempt_timeout, attempt_share)
    delivery = Keyword.fetch!(opts, :delivery)
    static = Pool.config(pool)
    deadline = System.monotonic_time(:millisecond) + timeout

    %{
      pool: pool,
      static: static,
      deadline: deadline,
      attempt_timeout: attempt_timeout,
      delivery: delivery,
      tried: [],
      attempt: 1,
      waited: 0,
      unconfirmed: nil
    }
  end

  defp deliver(notification, plan) do
    %{service: service, service_config: service_config} = plan.static
    metadata = %{pool: plan.pool, service: service}

    :telemetry.span([:columba, :push], metadata, fn ->
      {result, attempts} =
        notification
        |> service.request(service_config)
        |> start(plan)

      summary = summary(result, attempts)

      {result, Map.merge(metadata, summary)}
    end)
  end

  defp start({:ok, request}, plan) do
    plan
    |> Map.put(:request, request)
    |> attempt()
  end

  defp start({:error, field}, _plan) do
    error = local_error(:rejected, {:invalid_notification, field})

    {{:error, error}, 0}
  end

  defp summary({:ok, _receipt}, attempts), do: %{outcome: :ok, error: nil, attempts: attempts}

  defp summary({:error, error}, attempts) do
    %{outcome: error.class, error: error, attempts: attempts}
  end

  defp finish({:error, %Error{class: :unavailable}}, %{unconfirmed: %Error{} = sent} = push) do
    {{:error, sent}, push.attempt}
  end

  defp finish(result, push), do: {result, push.attempt}

  defp outcome({:ok, result}), do: result

  defp outcome({:exit, reason}) do
    {:error, %Error{class: :unconfirmed, reason: :exit, detail: reason}}
  end

  defp attempt(%{static: %{authorized?: false}} = push), do: route(push, nil)

  defp attempt(push) do
    case Authorization.fetch(push.pool, push.deadline) do
      {:ok, authorization} -> route(push, authorization)
      {:error, {:deadline, failure}} -> unauthorized(failure, push)
      {:error, :down} -> again(push, %Error{class: :unavailable, reason: :no_authorization}, 0)
    end
  end

  defp unauthorized(failure, push) do
    error = %Error{class: :unavailable, reason: :no_authorization, detail: failure}

    finish({:error, error}, push)
  end

  defp route(push, authorization) do
    push.pool
    |> Pool.connections()
    |> Router.pick(push.tried)
    |> post(push, authorization)
  end

  defp post(nil, push, _authorization) do
    again(push, %Error{class: :unavailable, reason: :no_connection}, 0)
  end

  defp post(connection, push, authorization) do
    {path, headers, body} = push.request
    authorized = authorize(headers, authorization)
    now = System.monotonic_time(:millisecond)
    send_by = min(now + push.attempt_timeout, push.deadline)
    reply_by = reply_by(push.delivery, send_by, push.deadline)

    connection
    |> Connection.request({path, authorized, body}, send_by, reply_by)
    |> conclude(%{push | tried: [connection | push.tried]})
  end

  defp authorize(headers, nil), do: headers
  defp authorize(headers, authorization), do: [{"authorization", authorization} | headers]

  defp reply_by(:at_most_once, _send_by, deadline), do: deadline
  defp reply_by(:at_least_once, send_by, _deadline), do: send_by

  defp conclude({:ok, status, headers, body}, push) do
    service = push.static.service

    status
    |> service.response(headers, body)
    |> settle(push)
  end

  defp conclude({:error, :not_sent, cause}, push) do
    error = local_error(:unavailable, cause)

    again(push, error, 0)
  end

  defp conclude({:error, :unconfirmed, cause}, %{delivery: :at_least_once} = push) do
    error = local_error(:unconfirmed, cause)

    again(%{push | unconfirmed: error}, error, 0)
  end

  defp conclude({:error, class, cause}, push) do
    error = local_error(class, cause)

    finish({:error, error}, push)
  end

  defp settle({:error, %Error{class: :unavailable, retry_after_ms: named} = error}, push)
       when is_integer(named) do
    wait = Backoff.wait_ms(named, push.waited)

    again(%{push | waited: wait}, error, wait)
  end

  defp settle(verdict, push), do: finish(verdict, push)

  defp again(push, error, wait) do
    floor = pause_ms(push.attempt)
    jittered = Backoff.jitter_ms(wait)
    pause = max(floor, jittered)
    remaining = push.deadline - System.monotonic_time(:millisecond)

    resume(push, error, pause, remaining)
  end

  defp resume(push, _error, pause, remaining) when pause < remaining do
    Process.sleep(pause)

    attempt(%{push | attempt: push.attempt + 1})
  end

  defp resume(push, error, _pause, _remaining), do: finish({:error, error}, push)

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
