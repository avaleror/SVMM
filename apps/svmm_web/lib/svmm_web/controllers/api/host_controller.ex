defmodule SvmmWeb.API.HostController do
  use SvmmWeb.API.Controller

  alias Svmm.Inventory

  def index(conn, _params) do
    with :ok <- authorize(conn, :read) do
      hosts = Inventory.list_hosts() |> visible(conn, & &1.cluster_id)
      json(conn, %{hosts: Enum.map(hosts, &Serializer.host/1)})
    end
  end

  def show(conn, %{"uuid" => uuid}) do
    with :ok <- authorize(conn, :read),
         {:ok, host} <- fetch_host(conn, uuid) do
      json(conn, %{host: Serializer.host(host)})
    end
  end

  @doc "Moves a host into a cluster (`cluster_id` null: Unassigned)."
  def assign(conn, %{"uuid" => uuid} = params) do
    cluster_id = params["cluster_id"]
    conn = audit(conn, "host.assign", uuid, %{cluster_id: cluster_id})

    adopt? = params["adopt"] not in [false, "false"]

    with :ok <- authorize(conn, :admin),
         {:ok, report} <-
           Inventory.import_host(uuid, cluster_id, adopt: adopt?, by: principal(conn).username)
           |> map_error() do
      json(conn, %{host: Serializer.host(Inventory.get_host(uuid)), adoption: adoption(report)})
    end
  end

  @doc """
  Allows a refused connection (`refused_host_uuid` in the connection) to be a connection of host
  `host_uuid`: a second agent of a host, or a new agent id after a reinstall. An agent that claims
  the UUID of a host that belongs to another agent of the same kind is refused until an
  administrator says so here; its next registration then goes through.
  """
  def bind(conn, %{"agent_id" => agent_id} = params) do
    uuid = params["host_uuid"]
    conn = audit(conn, "connection.bind", agent_id, %{host_uuid: uuid})

    with :ok <- authorize(conn, :admin),
         true <- (is_binary(uuid) and Inventory.get_host(uuid) != nil) || {:error, :not_found},
         :ok <- Svmm.Topology.bind(agent_id, uuid) do
      json(conn, %{agent_id: agent_id, host_uuid: uuid})
    end
  end

  # What the move did to the host's VMs: how many were adopted, which were left and why.
  defp adoption(%{adopted: n, held: held}) do
    %{
      adopted: n,
      held:
        for h <- held do
          Map.merge(Map.take(h, [:uuid, :agent_id, :name, :reasons]), %{
            reason_texts: Enum.map(h.reasons, &Svmm.Adoption.reason_text/1)
          })
        end
    }
  end

  defp map_error({:error, :host_not_found}), do: {:error, :not_found}
  defp map_error({:error, :cluster_not_found}), do: {:error, {:invalid, %{cluster_id: "unknown"}}}
  defp map_error(other), do: other
end
