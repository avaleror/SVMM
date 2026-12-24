defmodule SvmmWeb.API.FilesystemController do
  use SvmmWeb.API.Controller

  @doc "The shared directories (virtiofs) of a VM, read from its XML."
  def index(conn, %{"agent_id" => agent_id, "uuid" => uuid}) do
    with :ok <- authorize(conn, :view),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         {:ok, %{filesystems: filesystems}} <- Svmm.VmDevices.parse(vm.xml) do
      json(conn, %{filesystems: Serializer.devices(filesystems)})
    else
      {:error, :invalid_xml} -> {:error, {:invalid, %{xml: "the VM's XML could not be read"}}}
      other -> other
    end
  end

  @doc """
  Shares a host directory: `{"source_dir", "target" (the mount tag), "readonly"}`. A shut-off VM
  only. Administrators only: any directory of the host can be named, which is what raw XML can do
  too (and raw XML needs an administrator). Answers 202.
  """
  def create(conn, %{"agent_id" => agent_id, "uuid" => uuid} = params) do
    change(conn, :admin, agent_id, uuid, "vm.filesystem_add", :add, params["target"], %{
      source_dir: params["source_dir"] || "",
      readonly: params["readonly"] == true
    })
  end

  @doc "Stops sharing the directory mounted with the tag `target`."
  def delete(conn, %{"agent_id" => agent_id, "uuid" => uuid, "target" => target}) do
    change(conn, :operate, agent_id, uuid, "vm.filesystem_remove", :remove, target, %{})
  end

  defp change(conn, permission, agent_id, uuid, action, op, target, extra) do
    conn = audit(conn, action, uuid, %{target: target})

    with :ok <- authorize(conn, permission),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         :ok <- known_share(vm, op, target),
         {:ok, sent} <-
           SvmmScheduler.submit(
             :change_filesystem,
             Map.merge(extra, %{agent_id: agent_id, vm_uuid: uuid, op: op, target: target || ""})
           ) do
      accepted(conn, sent)
    end
  end

  defp known_share(_vm, :add, _target), do: :ok

  defp known_share(vm, :remove, target) do
    case Svmm.VmDevices.parse(vm.xml) do
      {:ok, %{filesystems: shares}} ->
        if Enum.any?(shares, &(&1.target == target)), do: :ok, else: {:error, :not_found}

      _ ->
        {:error, :not_found}
    end
  end
end
