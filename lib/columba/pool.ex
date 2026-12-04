defmodule Columba.Pool do
  @moduledoc false

  use Supervisor

  alias Columba.Authorization
  alias Columba.Connection

  @restarts_per_connection 3

  @type name :: atom()

  @type config :: %{
          name: name(),
          service: module(),
          service_config: map(),
          authorization: authorization() | nil,
          size: pos_integer(),
          connection: map()
        }

  @type authorization :: %{source: Authorization.source(), source_timeout: pos_integer()}

  @type static :: %{service: module(), service_config: map(), authorized?: boolean()}

  @spec child_spec(config()) :: Supervisor.child_spec()
  def child_spec(config) do
    %{
      id: {__MODULE__, config.name},
      start: {__MODULE__, :start_link, [config]},
      type: :supervisor
    }
  end

  @spec start_link(config()) :: Supervisor.on_start()
  def start_link(config), do: Supervisor.start_link(__MODULE__, config)

  @doc """
  Returns the pool's static configuration: its service module, the service's
  configuration, and whether requests carry an `authorization` header.

  Raises `ArgumentError` when no pool runs under `name`.
  """
  @spec config(name()) :: static()
  def config(name) do
    {:ok, static} = Registry.meta(name, :pool)

    static
  end

  @doc """
  Lists the pool's connections with the entry each one publishes.
  """
  @spec connections(name()) :: [{pid(), Connection.entry()}]
  def connections(name) do
    Registry.select(name, [{{{:connection, :_}, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}])
  end

  @doc """
  Names the pool's task supervisor.
  """
  @spec tasks(name()) :: {:via, Registry, {name(), :tasks}}
  def tasks(name), do: {:via, Registry, {name, :tasks}}

  # Children after the registry register names and entries in it, and
  # children after the task supervisor run blocking calls under it.
  # `:rest_for_one` restarts subsequent children when either terminates.
  @impl Supervisor
  def init(config) do
    static = %{
      service: config.service,
      service_config: config.service_config,
      authorized?: config.authorization != nil
    }

    tasks = tasks(config.name)
    specs = connection_specs(config, tasks)
    flags = connection_flags(config)

    connections = %{
      id: :connections,
      type: :supervisor,
      start: {Supervisor, :start_link, [specs, flags]}
    }

    dependents = dependents(config, tasks, connections)

    children = [
      {Registry, keys: :unique, name: config.name, meta: [pool: static]},
      {Task.Supervisor, name: tasks}
      | dependents
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp dependents(%{authorization: nil}, _tasks, connections), do: [connections]

  defp dependents(config, tasks, connections) do
    wired =
      Map.merge(config.authorization, %{
        registry: config.name,
        tasks: tasks,
        backoff_min: config.connection.backoff_min,
        backoff_max: config.connection.backoff_max
      })

    authorization = Authorization.child_spec(wired)

    authorized = %{
      id: :authorized_connections,
      type: :supervisor,
      start: {Supervisor, :start_link, [[authorization, connections], [strategy: :one_for_one]]}
    }

    [authorized]
  end

  defp connection_specs(config, tasks) do
    for slot <- 1..config.size do
      wired = Map.merge(config.connection, %{registry: config.name, slot: slot, tasks: tasks})

      Connection.child_spec(wired)
    end
  end

  defp connection_flags(config) do
    [strategy: :one_for_one, max_restarts: @restarts_per_connection * config.size, max_seconds: 5]
  end
end
