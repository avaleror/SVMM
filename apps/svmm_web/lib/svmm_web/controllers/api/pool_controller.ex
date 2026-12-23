defmodule SvmmWeb.API.PoolController do
  use SvmmWeb.API.Controller

  @types %{"dir" => :dir, "netfs" => :netfs}
  @ops %{
    "start" => :start,
    "stop" => :stop,
    "delete" => :delete,
    "autostart_on" => :autostart_on,
    "autostart_off" => :autostart_off,
    "refresh" => :refresh
  }

  @doc """
  Defines a storage pool on a connection: `{"name", "type": "dir"|"netfs", "target_path",
  "source_host", "source_dir", "nfs_version" (3 or 4), "owner", "group", "mode", "autostart",
  "start"}`. Needs an administrator. `target_path` may be left out: a directory or NFS pool then goes
  under the directory the agent allows for pools, as `<root>/<name>`; a path the agent does not allow is refused.
  Answers 202 with the command.
  """
  def create(conn, %{"agent_id" => agent_id} = params) do
    conn = audit(conn, "pool.create", "#{agent_id}/#{params["name"]}", %{type: params["type"]})

    with :ok <- authorize(conn, :admin),
         {:ok, _connection} <- fetch_connection(conn, agent_id),
         {:ok, type} <- fetch_type(params["type"]),
         {:ok, sent} <-
           SvmmScheduler.submit(:create_pool, %{
             agent_id: agent_id,
             name: params["name"],
             type: type,
             target_path: params["target_path"] || "",
             source_host: params["source_host"] || "",
             source_dir: params["source_dir"] || "",
             nfs_version: params["nfs_version"] || 0,
             owner: params["owner"] || "",
             group: params["group"] || "",
             mode: params["mode"] || "",
             autostart: params["autostart"] == true,
             start: params["start"] == true
           }) do
      accepted(conn, sent)
    end
  end

  @doc """
  Starts, stops, refreshes or deletes a pool, or sets its autostart: `op` is one of
  `start`, `stop`, `refresh`, `autostart_on`, `autostart_off`, `delete`. `delete` takes
  `{"delete_volumes": true}` to delete the volumes first; the agent refuses a pool a VM uses.
  `delete` needs an administrator, the other operations a power user.
  """
  def run(conn, %{"agent_id" => agent_id, "pool" => pool, "op" => op} = params) do
    conn =
      audit(conn, "pool.#{op}", "#{agent_id}/#{pool}", %{
        delete_volumes: params["delete_volumes"] == true
      })

    with :ok <- authorize(conn, if(op == "delete", do: :admin, else: :manage)),
         {:ok, connection} <- fetch_connection(conn, agent_id),
         true <- Enum.any?(connection.resources.pools, &(&1.name == pool)) || {:error, :not_found},
         {:ok, op} <- fetch_op(op),
         {:ok, sent} <-
           SvmmScheduler.submit(:pool_action, %{
             agent_id: agent_id,
             name: pool,
             op: op,
             delete_volumes: op == :delete and params["delete_volumes"] == true
           }) do
      accepted(conn, sent)
    end
  end

  defp fetch_type(type) do
    case Map.fetch(@types, type) do
      {:ok, _} = ok -> ok
      :error -> {:error, {:invalid, %{type: "one of dir, netfs"}}}
    end
  end

  defp fetch_op(op) do
    case Map.fetch(@ops, op) do
      {:ok, _} = ok -> ok
      :error -> {:error, {:invalid, %{op: "one of " <> Enum.join(Map.keys(@ops), ", ")}}}
    end
  end
end
