defmodule SvmmWeb.API.CommandController do
  use SvmmWeb.API.Controller

  alias Svmm.Agents.Commands
  alias Svmm.Auth.Policy
  alias Svmm.Inventory

  @doc "The recent commands of the clusters the caller sees, newest first (at most 100)."
  def index(conn, _params) do
    with :ok <- authorize(conn, :read) do
      commands =
        Commands.list()
        |> Enum.filter(&allowed?(conn, &1))
        |> Enum.sort_by(& &1.sent_at, {:desc, DateTime})
        |> Enum.take(100)

      json(conn, %{commands: Enum.map(commands, &Serializer.command/1)})
    end
  end

  @doc """
  One command: `pending` until the agent answers, then `ok` or `error`. `timeout` when it does not
  answer in time; it becomes `ok` or `error` if the answer still comes.
  """
  def show(conn, %{"id" => id}) do
    with :ok <- authorize(conn, :read),
         %{} = command <- Commands.get(id) || {:error, :not_found},
         true <- allowed?(conn, command) || {:error, :not_found} do
      json(conn, %{command: Serializer.command(command)})
    end
  end

  defp allowed?(conn, command),
    do: Policy.sees_cluster?(principal(conn), Inventory.cluster_of_agent(command.agent_id))
end
