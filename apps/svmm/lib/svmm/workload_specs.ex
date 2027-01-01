defmodule Svmm.WorkloadSpecs do
  @moduledoc """
  The workloads of the REST API (design §23.10): the VM somebody wants to exist, by its UUID.

  Only stored: there is no reconciler yet, so nothing here creates, changes or removes a VM. Not to
  be confused with `Svmm.Workloads`, which records the VMs that SVMM manages.

  A record is at `workload_specs/<id>` in EKV: `%{spec, managed_by, cluster_id, generation}`, with
  the `spec` exactly as the client sent it. A delete leaves `%{deleted: true, generation}` behind, so
  that a generation is never used twice for an id.

  A write is a compare-and-set on the version `read/1` gave, so what the caller checked on the
  record (who may see it, its generation, its manager) still holds when the write is done.
  """

  alias Svmm.Agents.VmSpec
  alias Svmm.Topology

  @ekv :svmm_cluster
  @prefix "workload_specs/"

  # How long a write waits for EKV, in milliseconds. Replaceable with
  # `config :svmm, :workload_write_timeout` (the tests do not wait that long).
  @write_timeout 5_000

  # The largest spec, in bytes of JSON: every replica keeps it in memory and on disk.
  @max_spec 64 * 1024

  @choices %{
    "lifecycle" => ~w(create libvirt-autostart cluster),
    "failover" => ~w(none on_goodbye on_loss),
    "power" => ~w(running stopped),
    "orphan" => ~w(enforce strict)
  }
  @fields ~w(placement restart_grace cloud_init) ++ Map.keys(@choices) ++ VmSpec.api_fields()

  # `VmSpec` is lenient, as forms need: a value of the wrong type counts as not given. Here that
  # would store something else than what is meant, so it is refused.
  @texts ~w(name os_variant pool disk_path source_path network uuid)
  @numbers ~w(memory_mib vcpus disk_size_gib)
  @switches ~w(vnc serial)
  @vm_choices %{
    "firmware" => ~w(bios uefi),
    "disk_kind" => ~w(new_qcow2 new_raw existing none),
    "source_kind" => ~w(none iso pxe)
  }

  @typedoc "`cluster_id` is the cluster the workload is in now; `nil` is none (admins only)."
  @type t :: %{
          id: String.t(),
          spec: map(),
          managed_by: String.t(),
          cluster_id: String.t() | nil,
          generation: pos_integer()
        }

  @typedoc "What `read/1` saw, for the write that follows."
  @opaque version :: {term(), non_neg_integer()}

  @typedoc "`:unconfirmed`: the write may have been done or not, only a later read can tell."
  @type write_error :: {:error, :generation_mismatch | :unconfirmed}

  @doc "The workload, or `nil`, and the version to write on."
  @spec read(String.t()) :: {t() | nil, version()}
  def read(id) do
    case EKV.lookup(@ekv, @prefix <> id) do
      nil -> {nil, {nil, 0}}
      {%{deleted: true, generation: n}, vsn} -> {nil, {vsn, n}}
      {stored, vsn} -> {record(id, stored, &host_cluster/1), {vsn, stored.generation}}
    end
  end

  @doc "The workload, or `nil`."
  @spec get(String.t()) :: t() | nil
  def get(id), do: id |> read() |> elem(0)

  @doc "Every workload, by id."
  @spec list() :: [t()]
  def list do
    clusters = Map.new(Topology.list_hosts(), &{&1.uuid, &1.cluster_id})

    records =
      for {@prefix <> id, stored, _vsn} <- EKV.scan(@ekv, @prefix),
          not is_map_key(stored, :deleted),
          do: record(id, stored, &clusters[&1])

    Enum.sort_by(records, & &1.id)
  end

  @doc "Stores a workload with the next generation, if nobody wrote it since `version`."
  @spec put(String.t(), map(), String.t(), String.t() | nil, version()) ::
          {:ok, t()} | write_error()
  def put(id, spec, managed_by, cluster_id, {vsn, generation}) do
    stored = %{
      spec: spec,
      managed_by: managed_by,
      cluster_id: cluster_id,
      generation: generation + 1
    }

    with :ok <- write(id, stored, vsn), do: {:ok, record(id, stored, &host_cluster/1)}
  end

  @doc "Removes a workload, if nobody wrote it since `version`."
  @spec delete(String.t(), version()) :: :ok | write_error()
  def delete(id, {vsn, generation}),
    do: write(id, %{deleted: true, generation: generation}, vsn)

  @doc """
  Checks a spec: its size, the type of each field, the rules of `POST /vms` and those of the
  workload fields. The caller checks `placement`, which depends on who asks.
  """
  @spec check(String.t(), map()) :: :ok | {:error, %{String.t() => String.t()}}
  def check(id, spec) do
    if spec |> JSON.encode_to_iodata!() |> IO.iodata_length() > @max_spec,
      do: {:error, %{"spec" => "must be at most #{div(@max_spec, 1024)} KiB of JSON"}},
      else: check_fields(id, spec)
  end

  defp check_fields(id, spec) do
    vm_errors =
      case VmSpec.from_api(spec) do
        {:ok, _} -> %{}
        {:error, errors} -> Map.new(errors, fn {k, v} -> {to_string(k), v} end)
      end

    unknown = for key <- Map.keys(spec), key not in @fields, into: %{}, do: {key, "unknown field"}

    own =
      for {key, value} <- spec,
          message = type_error(key, value) || field_error(key, value, id, spec),
          into: %{} do
        {key, message}
      end

    case vm_errors |> Map.merge(unknown) |> Map.merge(own) do
      errors when errors == %{} -> :ok
      errors -> {:error, errors}
    end
  end

  # `null` is a field that is not given, as in `POST /vms`.
  defp type_error(_key, nil), do: nil

  defp type_error(key, value) when key in @texts do
    unless is_binary(value), do: "must be a text"
  end

  defp type_error(key, value) when key in @numbers do
    unless whole_number?(value), do: "must be a whole number"
  end

  defp type_error(key, value) when key in @switches do
    unless value in [true, false, "true", "false", "on", "off"], do: "must be true or false"
  end

  defp type_error(key, value) when is_map_key(@vm_choices, key) do
    unless value in @vm_choices[key], do: "must be one of #{Enum.join(@vm_choices[key], ", ")}"
  end

  defp type_error("tuning", value) do
    unless is_map(value), do: "must be an object"
  end

  defp type_error("host_devices", value) do
    unless is_list(value) or is_binary(value), do: "must be a list"
  end

  defp type_error("device_requests", value) do
    unless is_list(value), do: "must be a list"
  end

  defp type_error(_key, _value), do: nil

  defp whole_number?(value) when is_binary(value),
    do: match?({_, ""}, Integer.parse(String.trim(value)))

  defp whole_number?(value), do: is_integer(value)

  defp field_error("lifecycle", "libvirt-autostart", _id, spec) do
    unless match?(%{"placement" => %{"pinned" => _}}, spec),
      do: "libvirt-autostart needs a pinned placement"
  end

  defp field_error(key, value, _id, _spec) when is_map_key(@choices, key) do
    unless value in @choices[key], do: "must be one of #{Enum.join(@choices[key], ", ")}"
  end

  defp field_error("restart_grace", value, _id, _spec) do
    unless whole_number?(value) and not String.starts_with?(String.trim("#{value}"), "-"),
      do: "must be a whole number of seconds, 0 or more"
  end

  # It can hold passwords, and everyone who sees the workload would read them.
  defp field_error("cloud_init", _value, _id, _spec), do: "not supported yet"

  defp field_error("uuid", value, id, _spec) do
    unless value == id, do: "must be the id of the workload"
  end

  defp field_error(_key, _value, _id, _spec), do: nil

  # EKV can also give up (no quorum, a shutdown, a timeout) after the write was sent out, so only a
  # conflict is proof that nothing was stored.
  defp write(id, stored, vsn) do
    timeout = Application.get_env(:svmm, :workload_write_timeout, @write_timeout)

    case EKV.put(@ekv, @prefix <> id, stored, if_vsn: vsn, timeout: timeout) do
      {:ok, _vsn} -> :ok
      {:error, :conflict} -> {:error, :generation_mismatch}
      {:error, _} -> {:error, :unconfirmed}
    end
  catch
    :exit, _ -> {:error, :unconfirmed}
  end

  # The host of a pinned workload may have moved to another cluster since it was stored.
  defp record(id, stored, host_cluster) do
    cluster_id =
      case stored.spec do
        %{"placement" => %{"pinned" => host}} -> host_cluster.(host)
        _ -> stored.cluster_id
      end

    %{stored | cluster_id: cluster_id} |> Map.put(:id, id)
  end

  defp host_cluster(uuid) do
    case Topology.get_host(uuid) do
      nil -> nil
      host -> host.cluster_id
    end
  end
end
