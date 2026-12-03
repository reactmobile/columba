defmodule Columba.Pool do
  @moduledoc false

  use Supervisor

  alias Columba.Connection

  @restarts_per_connection 3

  @type name :: atom()

  @type config :: %{
          name: name(),
          service: module(),
          service_config: map(),
          size: pos_integer(),
          connection: map()
        }

  @type static :: %{service: module(), service_config: map()}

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
  Returns what every push to the pool reads: its service module and that
  service's configuration.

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

  # The registry holds every name and entry below it, and a connection dials
  # through the task supervisor. `:rest_for_one` restarts whatever was started
  # after the child that died.
  @impl Supervisor
  def init(config) do
    static = Map.take(config, [:service, :service_config])
    tasks = tasks(config.name)
    specs = connection_specs(config, tasks)
    flags = connection_flags(config)

    connections = %{
      id: :connections,
      type: :supervisor,
      start: {Supervisor, :start_link, [specs, flags]}
    }

    children = [
      {Registry, keys: :unique, name: config.name, meta: [pool: static]},
      {Task.Supervisor, name: tasks},
      connections
    ]

    Supervisor.init(children, strategy: :rest_for_one)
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
