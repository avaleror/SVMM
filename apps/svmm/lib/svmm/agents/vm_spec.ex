defmodule Svmm.Agents.VmSpec do
  @moduledoc """
  The options for a new VM (what Cockpit's "Create VM" dialog asks for), checked
  and normalized before they go to an agent in a `:create_vm` command.

  The agent builds the libvirt XML from the spec and validates it again; this
  module exists so the UI and the API can show field errors without a round trip.

  A normalized spec is a map with atom keys:

      %{
        name: "web-1",
        memory_bytes: 2_147_483_648,
        vcpus: 2,
        os_variant: "",
        firmware: :bios | :uefi,
        disk: %{kind: :new_qcow2 | :new_raw | :existing | :none, size_bytes: 0, pool: "", path: ""},
        source: %{kind: :none | :iso | :pxe, path: ""},
        network: "",
        vnc: true,
        serial: true,
        tuning: nil | %{...},
        uuid: "",
        host_devices: ["0000:41:00.0"],
        device_requests: [%{vendor_id: "10de", product_id: "2684", count: 1}]
      }

  `uuid` is empty (libvirt assigns one) or the VM's identity in lowercase: the agent writes it on
  the domain and refuses to define a VM when a domain on the host already has it. Empty `pool` and `network` mean the host's `default`. `tuning` is `nil` or a map, see
  `Svmm.Agents.VmTuning`.

  `host_devices` (PCI addresses, lowercase) and `device_requests` (a vendor id, a product id or
  `""` for any, and a count, at most 8 of each) ask for PCI passthrough; see `Svmm.Passthrough`. The
  scheduler turns both into the addresses of the host it chooses, with each IOMMU group whole,
  before the spec goes to the agent.
  """

  @mib 1024 * 1024
  @gib 1024 * @mib
  @min_memory 64 * @mib
  @max_vcpus 1024
  @default_disk_size 10 * @gib

  @name ~r/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/
  @pci ~r/^[0-9a-f]{4,8}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$/
  @pci_id ~r/^[0-9a-f]{4}$/
  @max_devices 8
  @os ~r/^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$/

  @type t :: %{
          name: String.t(),
          memory_bytes: pos_integer(),
          vcpus: pos_integer(),
          os_variant: String.t(),
          firmware: :bios | :uefi,
          disk: map(),
          source: map(),
          network: String.t(),
          vnc: boolean(),
          serial: boolean(),
          tuning: Svmm.Agents.VmTuning.t() | nil,
          uuid: String.t(),
          host_devices: [String.t()],
          device_requests: [Svmm.Passthrough.request()]
        }

  @doc "The smallest memory the agent accepts, in bytes."
  @spec min_memory() :: pos_integer()
  def min_memory, do: @min_memory

  @doc "Size of a new disk when none is given, in bytes."
  @spec default_disk_size() :: pos_integer()
  def default_disk_size, do: @default_disk_size

  @doc """
  Validates `params` (atom or string keys; numbers may be strings, as from a form)
  and returns the normalized spec, or a map of field => message.

  Field keys are `:name`, `:memory_bytes`, `:vcpus`, `:os_variant`, `:disk`,
  `:disk_size`, `:disk_path`, `:pool`, `:source_path`, `:network` and `:base`
  (the combination does not boot).
  """
  @spec normalize(map()) :: {:ok, t()} | {:error, %{atom() => String.t()}}
  def normalize(params) when is_map(params) do
    params = atomize(params)
    disk_kind = enum(params[:disk_kind], [:new_qcow2, :new_raw, :existing, :none], :new_qcow2)
    source_kind = enum(params[:source_kind], [:none, :iso, :pxe], :none)

    spec = %{
      name: text(params[:name]),
      memory_bytes: integer(params[:memory_bytes]),
      vcpus: integer(params[:vcpus]),
      os_variant: text(params[:os_variant]),
      firmware: enum(params[:firmware], [:bios, :uefi], :bios),
      disk: %{
        kind: disk_kind,
        size_bytes: integer(params[:disk_size_bytes]),
        pool: text(params[:pool]),
        path: text(params[:disk_path])
      },
      source: %{kind: source_kind, path: text(params[:source_path])},
      network: text(params[:network]),
      vnc: bool(params[:vnc], true),
      serial: bool(params[:serial], true),
      tuning: nil,
      uuid: uuid(params[:uuid]),
      host_devices: host_devices(params[:host_devices]),
      device_requests: device_requests(params[:device_requests])
    }

    spec = default_disk_size(spec)

    {tuning, tuning_errors} = tuning(params[:tuning], spec)

    case Map.merge(errors(spec), tuning_errors) do
      errors when map_size(errors) == 0 -> {:ok, %{spec | tuning: tuning}}
      errors -> {:error, errors}
    end
  end

  @api_fields ~w(name memory_mib vcpus os_variant firmware disk_kind disk_size_gib pool disk_path
                 source_kind source_path network vnc serial tuning uuid host_devices device_requests)

  @doc "The fields a VM has in the REST API."
  @spec api_fields() :: [String.t()]
  def api_fields, do: @api_fields

  @doc """
  `normalize/1` for a VM as the REST API takes it: string keys, `memory_mib` and `disk_size_gib`.
  The errors name those fields. Other keys are ignored.
  """
  @spec from_api(map()) :: {:ok, t()} | {:error, %{atom() => String.t()}}
  def from_api(vm) when is_map(vm) do
    attrs =
      vm
      |> Map.take(@api_fields)
      |> Map.put("memory_bytes", scaled(vm["memory_mib"], @mib))
      |> Map.put("disk_size_bytes", scaled(vm["disk_size_gib"], @gib))

    with {:error, errors} <- normalize(attrs) do
      {:error,
       Map.new(errors, fn
         {:memory_bytes, m} -> {:memory_mib, m}
         {:disk_size, m} -> {:disk_size_gib, m}
         other -> other
       end)}
    end
  end

  defp scaled(n, unit) when is_integer(n) and n > 0, do: n * unit

  defp scaled(n, unit) when is_binary(n) do
    case Integer.parse(String.trim(n)) do
      {n, ""} when n > 0 -> n * unit
      _ -> 0
    end
  end

  defp scaled(_, _), do: 0

  @doc "True when `spec` is already a valid normalized spec."
  @spec valid?(term()) :: boolean()
  def valid?(%{disk: %{}, source: %{}} = spec),
    do: errors(spec) == %{} and elem(tuning(Map.get(spec, :tuning), spec), 1) == %{}

  def valid?(_), do: false

  # The tuning is checked against the vCPUs and memory of the spec; with those wrong, the other
  # errors say so and the tuning waits.
  defp tuning(nil, _spec), do: {nil, %{}}

  defp tuning(raw, %{vcpus: vcpus, memory_bytes: memory}) when vcpus > 0 and memory > 0 do
    case Svmm.Agents.VmTuning.normalize(raw, vcpus, memory) do
      {:ok, tuning} -> {tuning, %{}}
      {:error, errors} -> {nil, errors}
    end
  end

  defp tuning(_raw, _spec), do: {nil, %{}}

  defp default_disk_size(%{disk: %{kind: kind, size_bytes: 0} = disk} = spec)
       when kind in [:new_qcow2, :new_raw],
       do: %{spec | disk: %{disk | size_bytes: @default_disk_size}}

  defp default_disk_size(spec), do: spec

  defp errors(spec) do
    %{}
    |> check(:name, spec.name =~ @name, "use letters, digits, '.', '_' or '-' (at most 64)")
    |> check(
      :memory_bytes,
      is_integer(spec.memory_bytes) and spec.memory_bytes >= @min_memory,
      "at least 64 MiB"
    )
    |> check(
      :vcpus,
      is_integer(spec.vcpus) and spec.vcpus in 1..@max_vcpus,
      "between 1 and #{@max_vcpus}"
    )
    |> check(
      :uuid,
      Map.get(spec, :uuid, "") in ["", nil] or uuid?(spec.uuid),
      "not a UUID like 123e4567-e89b-12d3-a456-426614174000"
    )
    |> check(
      :host_devices,
      Enum.all?(Map.get(spec, :host_devices, []), &(is_binary(&1) and &1 =~ @pci)) and
        Map.get(spec, :host_devices, []) == Enum.uniq(Map.get(spec, :host_devices, [])),
      "PCI addresses such as 0000:41:00.0, each once"
    )
    |> check(
      :device_requests,
      Enum.all?(Map.get(spec, :device_requests, []), &request?/1) and
        length(Map.get(spec, :device_requests, [])) <= @max_devices,
      "each a vendor_id (4 hex digits), an optional product_id and a count from 1 to #{@max_devices}"
    )
    |> check(
      :host_devices,
      length(Map.get(spec, :host_devices, [])) <= @max_devices,
      "at most #{@max_devices}"
    )
    |> check(:os_variant, spec.os_variant == "" or spec.os_variant =~ @os, "not a valid OS id")
    |> check(:network, spec.network == "" or spec.network =~ @name, "not a valid network name")
    |> disk_errors(spec.disk)
    |> source_errors(spec.source)
    |> boot_errors(spec)
  end

  defp disk_errors(errors, %{kind: kind} = disk) when kind in [:new_qcow2, :new_raw] do
    errors
    |> check(:disk_size, is_integer(disk.size_bytes) and disk.size_bytes > 0, "must be positive")
    |> check(:pool, disk.pool == "" or disk.pool =~ @name, "not a valid pool name")
  end

  defp disk_errors(errors, %{kind: :existing, path: path}),
    do: check(errors, :disk_path, absolute?(path), "an absolute path is required")

  defp disk_errors(errors, _none), do: errors

  defp source_errors(errors, %{kind: :iso, path: path}),
    do: check(errors, :source_path, absolute?(path), "an absolute path to the ISO is required")

  defp source_errors(errors, _source), do: errors

  # Something has to boot: a disk, an ISO or the network.
  defp boot_errors(errors, %{disk: %{kind: :none}, source: %{kind: :none}}),
    do: Map.put(errors, :base, "Nothing to boot from: add a disk, an ISO or choose network boot.")

  defp boot_errors(errors, _spec), do: errors

  defp check(errors, _field, true, _message), do: errors
  defp check(errors, field, _false, message), do: Map.put_new(errors, field, message)

  defp absolute?(path),
    do:
      is_binary(path) and String.starts_with?(path, "/") and
        not Enum.member?(Path.split(path), "..") and not String.contains?(path, <<0>>)

  @fields ~w(name memory_bytes vcpus os_variant firmware disk_kind disk_size_bytes pool
             disk_path source_kind source_path network vnc serial tuning uuid host_devices
             device_requests)a

  # Keeps the known fields, given as atoms or strings; anything else is ignored.
  defp atomize(params) do
    for field <- @fields, into: %{} do
      {field, Map.get(params, field, Map.get(params, Atom.to_string(field)))}
    end
  end

  # PCI addresses, as a list or one comma separated string (a form); lowercase, as hosts report them.
  defp host_devices(list) when is_list(list),
    do: list |> Enum.map(&device_text/1) |> Enum.reject(&(&1 == ""))

  defp host_devices(text) when is_binary(text), do: host_devices(String.split(text, ","))
  defp host_devices(_), do: []

  defp device_text(%{} = d), do: device_text(Map.get(d, :address, Map.get(d, "address")))
  defp device_text(v) when is_binary(v), do: v |> String.trim() |> String.downcase()
  defp device_text(_), do: :invalid

  defp device_requests(list) when is_list(list) do
    for r <- list do
      if is_map(r) do
        get = &Map.get(r, &1, Map.get(r, Atom.to_string(&1)))

        %{
          vendor_id: hex_id(get.(:vendor_id)),
          product_id: hex_id(get.(:product_id)),
          count: integer(get.(:count) || 1)
        }
      else
        :invalid
      end
    end
  end

  defp device_requests(_), do: []

  defp hex_id(v) when is_binary(v),
    do: v |> String.trim() |> String.downcase() |> String.replace_prefix("0x", "")

  defp hex_id(_), do: ""

  defp request?(%{vendor_id: v, product_id: p, count: n}),
    do: v =~ @pci_id and (p == "" or p =~ @pci_id) and n in 1..@max_devices

  defp request?(_), do: false

  # The UUID in lowercase, as libvirt writes it. The nil UUID is not an identity.
  defp uuid(v) when is_binary(v), do: v |> String.trim() |> String.downcase()
  defp uuid(_), do: ""

  @doc "True for a lowercase 8-4-4-4-12 UUID other than the nil one."
  @spec uuid?(String.t()) :: boolean()
  def uuid?(v),
    do:
      v =~ ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/ and
        v != "00000000-0000-0000-0000-000000000000"

  defp text(v) when is_binary(v), do: String.trim(v)
  defp text(_), do: ""

  defp integer(v) when is_integer(v), do: v

  defp integer(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, ""} -> n
      _ -> 0
    end
  end

  defp integer(_), do: 0

  defp bool(v, _default) when is_boolean(v), do: v
  defp bool(v, _default) when v in ["true", "on"], do: true
  defp bool(v, _default) when v in ["false", "off"], do: false
  defp bool(_v, default), do: default

  defp enum(v, allowed, default) when is_binary(v) do
    Enum.find(allowed, default, &(Atom.to_string(&1) == v))
  end

  defp enum(v, allowed, default), do: if(v in allowed, do: v, else: default)
end
