defmodule SvmmWeb.API.SnapshotController do
  @moduledoc """
  Snapshots, autostart and undefine of a VM. Each answers 202 with the command; the VM's own
  agent runs it. A request the VM or its host cannot do now fails early with 409 (or 422 when the
  request itself is wrong), before any command is sent.
  """
  use SvmmWeb.API.Controller

  alias Svmm.VmActions

  @doc "The snapshots the agent last listed for the VM."
  def index(conn, %{"agent_id" => agent_id, "uuid" => uuid}) do
    with :ok <- authorize(conn, :view),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid) do
      json(conn, %{
        snapshots: Enum.map(Svmm.Agents.VmSnapshots.get(vm.agent_id, uuid), &snapshot/1)
      })
    end
  end

  @doc """
  Takes a snapshot: `name` (optional), `description`, `kind` (`internal` or `external`),
  `memory` (a running VM only) and `quiesce`.
  """
  def create(conn, %{"agent_id" => agent_id, "uuid" => uuid} = params) do
    conn = audit(conn, "vm.snapshot_create", uuid, %{name: params["name"]})

    with :ok <- authorize(conn, :operate),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         {:ok, kind} <- kind(params["kind"]),
         {:ok, flags} <- flags(params, ~w(memory quiesce)),
         command =
           Map.merge(flags, %{
             kind: kind,
             name: string(params["name"]),
             description: string(params["description"])
           }),
         :ok <- VmActions.check_snapshot_create(vm, command) |> failure(),
         {:ok, sent} <- submit(:create_snapshot, agent_id, uuid, command) do
      accepted(conn, sent)
    end
  end

  @doc "Reverts to the snapshot: `start` runs the VM afterwards, `force` accepts a risky revert."
  def revert(conn, %{"agent_id" => agent_id, "uuid" => uuid, "name" => name} = params) do
    conn = audit(conn, "vm.snapshot_revert", uuid, %{name: name})

    with :ok <- authorize(conn, :operate),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         {:ok, flags} <- flags(params, ~w(start force)),
         :ok <- VmActions.check_snapshot_existing(vm, name, :revert) |> failure(),
         {:ok, sent} <- submit(:revert_snapshot, agent_id, uuid, Map.put(flags, :name, name)) do
      accepted(conn, sent)
    end
  end

  @doc "Deletes the snapshot: `with_children`, `children_only` or `metadata_only` (keeps the data)."
  def delete(conn, %{"agent_id" => agent_id, "uuid" => uuid, "name" => name} = params) do
    conn = audit(conn, "vm.snapshot_delete", uuid, %{name: name})

    with :ok <- authorize(conn, :operate),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         {:ok, flags} <- flags(params, ~w(with_children children_only metadata_only)),
         :ok <- VmActions.check_snapshot_existing(vm, name, :delete, flags) |> failure(),
         {:ok, sent} <- submit(:delete_snapshot, agent_id, uuid, Map.put(flags, :name, name)) do
      accepted(conn, sent)
    end
  end

  @doc "Sets whether the VM starts with its host: `{\"autostart\": true}`."
  def autostart(conn, %{"agent_id" => agent_id, "uuid" => uuid} = params) do
    conn = audit(conn, "vm.autostart", uuid, %{autostart: params["autostart"]})

    with :ok <- authorize(conn, :operate),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         true <-
           is_boolean(params["autostart"]) || {:error, {:invalid, %{autostart: "is required"}}},
         :ok <- VmActions.check_autostart(vm) |> failure(),
         {:ok, sent} <- submit(:set_autostart, agent_id, uuid, %{autostart: params["autostart"]}) do
      accepted(conn, sent)
    end
  end

  @doc """
  Removes the definition of the VM only: its disks stay. `require_shutoff` (default true),
  `remove_nvram` and `remove_snapshot_metadata`. A VM that cannot be defined again is gone from
  libvirt, so this needs the `manage` role.
  """
  def undefine(conn, %{"agent_id" => agent_id, "uuid" => uuid} = params) do
    conn = audit(conn, "vm.undefine", uuid)

    with :ok <- authorize(conn, :manage),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         {:ok, flags} <- flags(params, ~w(require_shutoff remove_nvram remove_snapshot_metadata)),
         command = Map.merge(%{require_shutoff: true}, flags),
         :ok <- VmActions.check_undefine(vm, command) |> failure(),
         conn = audit(conn, "vm.undefine", uuid, %{name: vm.name}),
         {:ok, sent} <- submit(:undefine_vm, agent_id, uuid, command) do
      accepted(conn, sent)
    end
  end

  # --- helpers ---

  defp submit(action, agent_id, uuid, params),
    do: SvmmScheduler.submit(action, Map.merge(params, %{agent_id: agent_id, vm_uuid: uuid}))

  defp failure(:ok), do: :ok
  defp failure({:error, _} = error), do: error

  defp kind(nil), do: {:ok, :internal}
  defp kind("internal"), do: {:ok, :internal}
  defp kind("external"), do: {:ok, :external}
  defp kind(_), do: {:error, {:invalid, %{kind: "one of internal, external"}}}

  # The flags named that the request carries, as booleans; anything else is refused.
  defp flags(params, names) do
    Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, acc} ->
      case Map.fetch(params, name) do
        :error ->
          {:cont, {:ok, acc}}

        {:ok, v} when is_boolean(v) ->
          {:cont, {:ok, Map.put(acc, String.to_existing_atom(name), v)}}

        {:ok, _} ->
          {:halt, {:error, {:invalid, %{name => "must be true or false"}}}}
      end
    end)
  end

  defp string(v) when is_binary(v), do: v
  defp string(_), do: ""

  defp snapshot(s) do
    Map.take(s, [:name, :parent, :description, :state, :created_at, :current, :kind, :memory])
  end
end
