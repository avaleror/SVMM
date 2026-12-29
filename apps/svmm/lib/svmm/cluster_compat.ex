defmodule Svmm.ClusterCompat do
  @moduledoc """
  Is a cluster homogeneous?

  A cluster is a set of hosts a VM can be created on, started on and, later, migrated to, so any
  VM must be able to run on any of its hosts. The one exception is a VM that uses a device of one
  host (a passed-through PCI or USB device), which is tied to that host. This module compares
  what the hosts reported (`host.capabilities`, CPU) and says where they differ:

    * **`:error`**: a VM made with the feature on one host cannot be created, started or moved
      on another: architecture, hypervisor, hardware virtualization, CPU vendor, machine type,
      firmware (UEFI), TPM, graphics, disk buses, image formats, shared directories, snapshots
      and the helper tools (`swtpm`, `virtiofsd`, `qemu-img`).
    * **`:warning`**: it will probably work but a live migration may be refused: CPU model or
      generation (VMs use the host CPU), hypervisor and libvirt versions.

  Besides being alike, every host of a cluster must have a working **vhostmd** (the host metrics
  SAP requires, `Svmm.Vhostmd`): a host that is known not to be ready is an `:error` and cannot
  join. This is a requirement of the host, not a difference between hosts, so it holds for the
  first host of a cluster too. A host whose agent does not report vhostmd (an older agent, a
  session connection) is not guessed at.

  Only hosts that reported their capabilities are compared; an older agent that did not is not
  guessed at. `check/1` is pure and returns findings in the shape of `Svmm.ClusterCheck`;
  `join/2` is the question "may this host enter this cluster?".
  """

  alias Svmm.Capabilities

  @type host :: map()
  @type finding :: Svmm.ClusterCheck.finding()

  # {subject, severity, value of a host}. A value of `:unknown` leaves the host out of the
  # comparison of that attribute.
  @vhostmd_subject "vhostmd (host metrics for SAP)"

  @attributes [
    {"guest architectures", :error, :guest_architectures},
    {"hypervisor", :error, :hypervisor_type},
    {"hardware virtualization", :error, :hardware_virtualization},
    {"CPU vendor", :error, :cpu_vendor},
    {"default machine type", :error, :machine},
    {"UEFI firmware", :error, {:domain, :uefi}},
    {"virtual TPM", :error, {:domain, :tpm}},
    {"VNC", :error, {:domain, :vnc}},
    {"SPICE", :error, {:domain, :spice}},
    {"disk bus types", :error, {:domain_list, :disk_bus_types}},
    {"disk snapshots", :error, {:domain, :disk_snapshot}},
    {"external snapshots", :error, {:domain, :external_snapshot}},
    {"shared directories (virtiofs)", :error, {:gate, :shared_directories}},
    {"disk image formats", :error, :image_formats},
    {"helper tools", :error, :available_tools},
    {@vhostmd_subject, :warning, :vhostmd},
    {"CPU model", :warning, :cpu_model},
    {"CPU generation", :warning, :cpu_generation},
    {"hypervisor version", :warning, :hypervisor_version},
    {"libvirt version", :warning, :libvirt_version}
  ]

  @doc "The differences between hosts, as findings (worst first); `[]` for a homogeneous set."
  @spec check([host()], keyword()) :: [finding()]
  def check(hosts, opts \\ []) do
    hosts = Enum.filter(hosts, &reported?/1)

    differences =
      for {subject, severity, attr} <- @attributes,
          finding = compare(hosts, subject, severity, attr),
          do: finding

    requirement_findings(hosts, opts) ++ differences
  end

  @doc """
  What every host of a cluster must have, whatever the other hosts have: vhostmd working (SAP
  requires it), unless the cluster was made without that requirement (`require_vhostmd: false`;
  the default is `true`).
  """
  @spec requirement_findings([host()], keyword()) :: [finding()]
  def requirement_findings(hosts, opts \\ []) do
    if Keyword.get(opts, :require_vhostmd, true),
      do: Enum.flat_map(hosts, &vhostmd_findings/1),
      else: []
  end

  defp vhostmd_findings(host) do
    case Svmm.Vhostmd.status(host) do
      {:not_ready, _reason, text} ->
        [
          %{
            severity: :error,
            kind: :host_requirement,
            subject: @vhostmd_subject,
            message:
              "#{name(host)} cannot serve host metrics: #{text} A cluster needs vhostmd " <>
                "working on every host (SAP requires it; a cluster made without that requirement does " <>
                "not need it).",
            hosts: [host.uuid]
          }
        ]

      _ ->
        []
    end
  end

  @doc """
  May `host` join the hosts of `cluster`? `:ok`, or `{:error, findings}` with the differences
  that would make the cluster inhomogeneous (errors only: a warning does not stop anyone). The
  host itself is ignored when it is already a member.
  """
  @spec join(host(), [host()], keyword()) :: :ok | {:error, [finding()]}
  def join(host, members, opts \\ []) do
    members = Enum.reject(members, &(&1.uuid == host.uuid))

    differences =
      members
      |> Kernel.++([host])
      |> check(opts)
      |> Enum.filter(&blocking?(&1, host, members, opts))

    case requirement_findings([host], opts) ++
           Enum.reject(differences, &(&1.kind == :host_requirement)) do
      [] -> :ok
      findings -> {:error, findings}
    end
  end

  # A difference counts only when it was not there already and the new host takes part in it.
  defp blocking?(
         %{severity: :error, hosts: uuids, kind: kind, subject: subject},
         host,
         members,
         opts
       ) do
    host.uuid in uuids and
      not Enum.any?(check(members, opts), &(&1.kind == kind and &1.subject == subject))
  end

  defp blocking?(_finding, _host, _members, _opts), do: false

  defp reported?(host),
    do: match?(%{} = caps when map_size(caps) > 0, Map.get(host, :capabilities))

  defp compare(hosts, subject, severity, attr) do
    values =
      for host <- hosts, (v = value(host, attr)) != :unknown, do: {host, v}

    groups = values |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))

    if map_size(groups) < 2 do
      nil
    else
      parts =
        groups
        |> Enum.sort_by(fn {v, _} -> inspect(v) end)
        |> Enum.map_join("; ", fn {v, hs} -> "#{show(v)} on #{names(hs)}" end)

      %{
        severity: severity,
        kind: :host_incompatible,
        subject: subject,
        message: "The hosts differ in #{subject}: #{parts}. " <> consequence(severity),
        hosts: values |> Enum.map(fn {h, _} -> h.uuid end) |> Enum.sort()
      }
    end
  end

  defp consequence(:error),
    do: "A VM that uses it cannot be created, started or moved on every host of the cluster."

  defp consequence(:warning), do: "A live migration between them may be refused."

  defp names(hosts), do: hosts |> Enum.map(&name/1) |> Enum.sort() |> Enum.join(", ")

  defp name(host), do: host[:hostname] || host[:name] || host.uuid

  defp show(list) when is_list(list), do: if(list == [], do: "none", else: Enum.join(list, "/"))
  defp show(true), do: "yes"
  defp show(false), do: "no"
  defp show(value), do: to_string(value)

  # --- the value of an attribute on a host ---

  defp value(host, key) when key in [:hypervisor_type, :hypervisor_version, :libvirt_version],
    do: text(host.capabilities[key])

  defp value(host, :guest_architectures),
    do: list(host.capabilities[:guest_architectures])

  defp value(host, :hardware_virtualization) do
    case host.capabilities[:hardware_virtualization] do
      v when is_boolean(v) -> v
      _ -> :unknown
    end
  end

  defp value(host, :vhostmd) do
    case Svmm.Vhostmd.status(host) do
      :ready -> true
      :unknown -> :unknown
      {:not_ready, _, _} -> false
    end
  end

  defp value(host, :image_formats), do: list(host.capabilities[:image_formats])
  defp value(host, :available_tools), do: list(host.capabilities[:available_tools])

  defp value(host, :machine), do: text(get_in(host.capabilities, [:domain, :machine]))

  defp value(host, {:domain, key}) do
    case Capabilities.gate(host.capabilities, gate_of(key)) do
      :yes -> true
      :no -> false
      :unknown -> :unknown
    end
  end

  defp value(host, {:domain_list, key}), do: list(get_in(host.capabilities, [:domain, key]))

  defp value(host, {:gate, feature}) do
    case Capabilities.gate(host.capabilities, feature) do
      :yes -> true
      :no -> false
      :unknown -> :unknown
    end
  end

  defp value(host, :cpu_vendor) do
    case vendor(host[:cpu_vendor]) do
      :unknown -> vendor_from_model(host[:cpu_model])
      vendor -> vendor
    end
  end

  defp value(host, :cpu_model), do: text(host[:cpu_model])
  defp value(host, :cpu_generation), do: text(host[:cpu_generation])

  # The vendor the agent reported, written the same way for every host.
  defp vendor(v) when is_binary(v) do
    case v |> String.trim() |> String.downcase() do
      "" ->
        :unknown

      "genuineintel" ->
        "Intel"

      "authenticamd" ->
        "AMD"

      other ->
        String.capitalize(other)
        |> then(&if(other in ["amd", "ibm"], do: String.upcase(other), else: &1))
    end
  end

  defp vendor(_), do: :unknown

  # An agent that did not report the vendor: only a model that says it (a brand name). libvirt
  # often gives the architecture as the model ("x86_64"), which says nothing about the maker.
  defp vendor_from_model(model) do
    model = model |> to_string() |> String.downcase()

    cond do
      String.contains?(model, ["intel", "xeon", "core(tm)"]) -> "Intel"
      String.contains?(model, ["amd", "epyc", "ryzen", "opteron"]) -> "AMD"
      String.contains?(model, ["neoverse", "cortex", "ampere", "graviton"]) -> "ARM"
      true -> :unknown
    end
  end

  defp gate_of(:uefi), do: :uefi
  defp gate_of(:tpm), do: :tpm
  defp gate_of(:vnc), do: :vnc
  defp gate_of(:spice), do: :spice
  defp gate_of(:disk_snapshot), do: :snapshots
  defp gate_of(:external_snapshot), do: :external_snapshots

  defp text(v) when is_binary(v) and v != "", do: v
  defp text(_), do: :unknown

  # A list the agent did not send is unknown; an empty one is a statement (no `qemu-img`).
  defp list(l) when is_list(l), do: Enum.sort(l)
  defp list(_), do: :unknown
end
