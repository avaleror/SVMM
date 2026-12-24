defmodule SvmmWeb.API.DiskController do
  use SvmmWeb.API.Controller

  @fields ~w(pool volume path format bus cache discard io)
  @flags ~w(readonly shareable)

  @doc "The disks of a VM, read from its XML."
  def index(conn, %{"agent_id" => agent_id, "uuid" => uuid}) do
    with :ok <- authorize(conn, :view),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         {:ok, %{disks: disks}} <- Svmm.VmDevices.parse(vm.xml) do
      json(conn, %{disks: Serializer.devices(disks)})
    else
      {:error, :invalid_xml} -> {:error, {:invalid, %{xml: "the VM's XML could not be read"}}}
      other -> other
    end
  end

  @doc """
  Adds a disk. Exactly one source: `volume` (with `pool`), `path` (an image) or `size_bytes` (a new
  image in `pool`, with `format`). Optional: `target`, `bus`, `cache`, `discard`, `io`,
  `readonly`, `shareable`. Answers 202. A `path` can name any file of the host (as raw XML can),
  so it is for administrators; a volume of a pool or a new image is for operators.
  """
  def create(conn, %{"agent_id" => agent_id, "uuid" => uuid} = params) do
    change(conn, agent_id, uuid, "vm.disk_add", :add, params, params["target"])
  end

  @doc "Edits a disk of the saved definition: `cache`, `discard`, `io`, `bus`, `readonly`, `shareable`."
  def update(conn, %{"agent_id" => agent_id, "uuid" => uuid, "target" => target} = params) do
    change(conn, agent_id, uuid, "vm.disk_edit", :edit, params, target)
  end

  @doc "Detaches a disk. `delete_image: true` removes its image too (a shut-off VM only)."
  def delete(conn, %{"agent_id" => agent_id, "uuid" => uuid, "target" => target} = params) do
    change(conn, agent_id, uuid, "vm.disk_remove", :remove, params, target)
  end

  defp change(conn, agent_id, uuid, action, op, params, target) do
    conn = audit(conn, action, uuid, %{target: target})

    with :ok <- authorize(conn, permission(op, params)),
         {:ok, vm} <- fetch_vm(conn, agent_id, uuid),
         :ok <- known_disk(vm, op, target),
         {:ok, command} <- command(params, op, target),
         :ok <- check_format(agent_id, command[:format]),
         {:ok, sent} <-
           SvmmScheduler.submit(
             :change_disk,
             Map.merge(command, %{agent_id: agent_id, vm_uuid: uuid})
           ) do
      accepted(conn, sent)
    end
  end

  # A disk by path points at any file the agent can read.
  defp permission(:add, %{"path" => path}) when is_binary(path) and path != "", do: :admin
  defp permission(_op, _params), do: :operate

  defp command(params, op, target) do
    base = %{op: op, target: target || ""}

    strings =
      for k <- @fields,
          is_binary(params[k]),
          into: %{},
          do: {String.to_existing_atom(k), params[k]}

    flags =
      for k <- @flags,
          is_boolean(params[k]),
          into: %{},
          do: {String.to_existing_atom(k), params[k]}

    extra =
      %{}
      |> put_integer(:size_bytes, params["size_bytes"])
      |> Map.put(:delete_image, params["delete_image"] == true)

    {:ok, base |> Map.merge(strings) |> Map.merge(flags) |> Map.merge(extra)}
  end

  defp put_integer(map, key, value) when is_integer(value), do: Map.put(map, key, value)
  defp put_integer(map, _key, _value), do: map

  # An existing disk must be one of the VM's.
  defp known_disk(_vm, :add, _target), do: :ok

  defp known_disk(vm, _op, target) do
    case Svmm.VmDevices.parse(vm.xml) do
      {:ok, %{disks: disks}} ->
        if Enum.any?(disks, &(&1.target == target)), do: :ok, else: {:error, :not_found}

      _ ->
        {:error, :not_found}
    end
  end
end
