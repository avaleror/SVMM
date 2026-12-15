defmodule SvmmWeb.API.VolumeController do
  use SvmmWeb.API.Controller

  alias Svmm.Agents.PoolVolumes

  @doc "The volumes of a pool as last listed (null `reported_at`: never), with their age."
  def index(conn, %{"agent_id" => agent_id, "pool" => pool}) do
    with :ok <- authorize(conn, :read),
         {:ok, _connection} <- pool_of(conn, agent_id, pool) do
      case PoolVolumes.get(agent_id, pool) do
        nil -> json(conn, %{pool: pool, reported_at: nil, truncated: false, volumes: []})
        report -> json(conn, Serializer.volumes(pool, report))
      end
    end
  end

  @doc "Asks the agent to list the pool again; read the answer from `index` afterwards."
  def refresh(conn, %{"agent_id" => agent_id, "pool" => pool}) do
    conn = audit(conn, "volume.list", "#{agent_id}/#{pool}")

    with :ok <- authorize(conn, :operate),
         {:ok, _connection} <- pool_of(conn, agent_id, pool),
         {:ok, sent} <- SvmmScheduler.submit(:list_volumes, %{agent_id: agent_id, pool: pool}) do
      accepted(conn, sent)
    end
  end

  @doc """
  Creates (`{"name", "format", "capacity_bytes", "backing"}`), resizes (`{"capacity_bytes"}`, grow only)
  or clones (`{"clone_to", "new_pool", "format"}`) a volume. Answers 202.
  """
  def create(conn, %{"agent_id" => agent_id, "pool" => pool, "name" => name} = params),
    do: change(conn, agent_id, pool, name, "volume.create", :create, params)

  def resize(conn, %{"agent_id" => agent_id, "pool" => pool, "name" => name} = params),
    do: change(conn, agent_id, pool, name, "volume.resize", :resize, params)

  def clone(conn, %{"agent_id" => agent_id, "pool" => pool, "name" => name} = params),
    do: change(conn, agent_id, pool, name, "volume.clone", :clone, params)

  @doc """
  Fetches an image into a file pool: `{"url", "sha256", "format", "max_bytes"}` (`format` is `qcow2`,
  `raw` or `iso`; `sha256` is required). Administrators only: the agent downloads from the address
  and the image is untrusted input. The agent refuses a URL that is not https or that resolves to a
  private address, a file larger than the limit or the pool's room, a checksum that does not match,
  and a qcow2 with a backing or data file. Answers 202.
  """
  def download(conn, %{"agent_id" => agent_id, "pool" => pool, "name" => name} = params) do
    conn = audit(conn, "volume.download", "#{agent_id}/#{pool}/#{name}")

    with :ok <- authorize(conn, :admin),
         {:ok, _connection} <- pool_of(conn, agent_id, pool),
         {:ok, sent} <-
           SvmmScheduler.submit(:change_volume, %{
             agent_id: agent_id,
             op: :download,
             pool: pool,
             name: name,
             format: string(params["format"]),
             url: string(params["url"]),
             sha256: string(params["sha256"]),
             max_bytes: integer(params["max_bytes"])
           }) do
      accepted(conn, sent)
    end
  end

  defp change(conn, agent_id, pool, name, action, op, params) do
    conn = audit(conn, action, "#{agent_id}/#{pool}/#{name}")

    with :ok <- authorize(conn, :manage),
         {:ok, _connection} <- pool_of(conn, agent_id, pool),
         :ok <- check_format(agent_id, params["format"]),
         {:ok, sent} <-
           SvmmScheduler.submit(:change_volume, %{
             agent_id: agent_id,
             op: op,
             pool: pool,
             name: name,
             format: string(params["format"]),
             capacity_bytes: integer(params["capacity_bytes"]),
             backing: string(params["backing"]),
             new_name: string(params["clone_to"]),
             new_pool: string(params["new_pool"])
           }) do
      accepted(conn, sent)
    end
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: ""
  defp integer(value) when is_integer(value), do: value
  defp integer(_value), do: 0

  @doc "Deletes a volume. The agent refuses one a VM uses; see the command result."
  def delete(conn, %{"agent_id" => agent_id, "pool" => pool, "name" => name}) do
    conn = audit(conn, "volume.delete", "#{agent_id}/#{pool}/#{name}")

    with :ok <- authorize(conn, :manage),
         {:ok, _connection} <- pool_of(conn, agent_id, pool),
         {:ok, sent} <-
           SvmmScheduler.submit(:delete_volume, %{agent_id: agent_id, pool: pool, name: name}) do
      accepted(conn, sent)
    end
  end

  defp pool_of(conn, agent_id, pool) do
    with {:ok, connection} <- fetch_connection(conn, agent_id),
         true <- Enum.any?(connection.resources.pools, &(&1.name == pool)) do
      {:ok, connection}
    else
      _ -> {:error, :not_found}
    end
  end
end
