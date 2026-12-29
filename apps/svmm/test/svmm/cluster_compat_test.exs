defmodule Svmm.ClusterCompatTest do
  use ExUnit.Case, async: true

  alias Svmm.ClusterCompat

  @domain %{
    machine: "q35",
    uefi: true,
    tpm: true,
    vnc: true,
    spice: true,
    disk_snapshot: true,
    external_snapshot: true,
    disk_bus_types: ["virtio", "sata"],
    filesystem: true,
    filesystem_drivers: ["virtiofs"],
    memory_backing_sources: ["memfd"]
  }

  @caps %{
    libvirt_version: "10.10.0",
    hypervisor_type: "QEMU",
    hypervisor_version: "9.1.0",
    hardware_virtualization: true,
    guest_architectures: ["x86_64"],
    available_tools: ["qemu-img", "swtpm", "virtiofsd"],
    image_formats: ["qcow2", "raw"],
    domain: @domain
  }

  defp host(uuid, changes \\ %{}, host_changes \\ %{}) do
    caps =
      Enum.reduce(changes, @caps, fn
        {{:domain, key}, v}, acc -> put_in(acc, [:domain, key], v)
        {key, v}, acc -> Map.put(acc, key, v)
      end)

    Map.merge(
      %{
        uuid: uuid,
        hostname: uuid,
        cpu_model: "AMD EPYC 7302",
        cpu_generation: "Zen 2",
        capabilities: caps
      },
      host_changes
    )
  end

  defp subjects(findings), do: findings |> Enum.map(& &1.subject) |> Enum.sort()

  test "identical hosts are homogeneous, and so are hosts that did not report" do
    assert ClusterCompat.check([host("a"), host("b")]) == []
    assert ClusterCompat.check([host("a"), host("b", %{}, %{capabilities: %{}})]) == []
    assert ClusterCompat.check([host("a"), host("b", %{}, %{capabilities: nil})]) == []
    assert ClusterCompat.check([host("a")]) == []
  end

  test "what a VM needs and one host lacks is an error that names both hosts" do
    b = host("b", %{{:domain, :tpm} => false, available_tools: ["qemu-img"]})
    findings = ClusterCompat.check([host("a"), b])

    # virtiofs needs virtiofsd, so it differs with the tools
    assert ["helper tools", "shared directories (virtiofs)", "virtual TPM"] = subjects(findings)

    assert %{severity: :error, kind: :host_incompatible, hosts: ["a", "b"], message: msg} =
             Enum.find(findings, &(&1.subject == "virtual TPM"))

    assert msg =~ "yes on a"
    assert msg =~ "no on b"
  end

  test "architecture, hypervisor, machine type, buses and formats are compared" do
    b =
      host("b", %{
        :guest_architectures => ["aarch64"],
        :hypervisor_type => "Xen",
        :image_formats => ["raw"],
        {:domain, :machine} => "virt",
        {:domain, :disk_bus_types} => ["virtio"]
      })

    assert [
             "default machine type",
             "disk bus types",
             "disk image formats",
             "guest architectures",
             "hypervisor"
           ] == subjects(ClusterCompat.check([host("a"), b]))
  end

  test "the CPU vendor is an error, the model and versions only warnings" do
    b =
      host("b", %{hypervisor_version: "8.2.0", libvirt_version: "9.0.0"}, %{
        cpu_model: "AMD EPYC 9654",
        cpu_generation: "Zen 4"
      })

    findings = ClusterCompat.check([host("a"), b])
    assert Enum.all?(findings, &(&1.severity == :warning))

    assert ["CPU generation", "CPU model", "hypervisor version", "libvirt version"] =
             subjects(findings)

    intel = host("c", %{}, %{cpu_model: "Intel(R) Xeon(R) Gold 6338"})

    assert [%{subject: "CPU vendor"}] =
             [host("a"), intel] |> ClusterCompat.check() |> Enum.filter(&(&1.severity == :error))
  end

  test "the CPU vendor the agent reported wins over the model; the model is only a fallback" do
    reported = host("b", %{}, %{cpu_vendor: "AMD", cpu_model: "x86_64"})

    assert [] =
             [host("a", %{}, %{cpu_vendor: "AMD", cpu_model: "EPYC"}), reported]
             |> ClusterCompat.check()
             |> Enum.filter(&(&1.subject == "CPU vendor"))

    # The reported vendor decides even when the model says otherwise.
    assert [%{subject: "CPU vendor"}] =
             [
               host("a", %{}, %{cpu_vendor: "AMD"}),
               host("b", %{}, %{cpu_vendor: "GenuineIntel", cpu_model: "AMD EPYC"})
             ]
             |> ClusterCompat.check()
             |> Enum.filter(&(&1.subject == "CPU vendor"))

    # GenuineIntel and Intel are the same vendor.
    assert [] =
             [
               host("a", %{}, %{cpu_vendor: "GenuineIntel"}),
               host("b", %{}, %{cpu_vendor: "intel"})
             ]
             |> ClusterCompat.check()
             |> Enum.filter(&(&1.subject == "CPU vendor"))
  end

  test "without a reported vendor the model gives it only when it names one" do
    vendor = fn model ->
      [
        host("a", %{}, %{cpu_vendor: "", cpu_model: model}),
        host("b", %{}, %{cpu_vendor: "", cpu_model: "Intel Xeon"})
      ]
      |> ClusterCompat.check()
      |> Enum.filter(&(&1.subject == "CPU vendor"))
    end

    assert [%{subject: "CPU vendor"}] = vendor.("AMD EPYC 7302")
    assert [] = vendor.("Intel(R) Xeon(R) Gold 6338")

    # An architecture says nothing about the maker: unknown is not a difference.
    for arch <- ["x86_64", "aarch64", "i686", ""] do
      assert [] = vendor.(arch)
    end
  end

  test "a feature the agent did not describe is not guessed at" do
    no_domain = host("b", %{domain: nil})
    assert ClusterCompat.check([host("a"), no_domain]) == []
  end

  @vhostmd_ok %{
    installed: true,
    active: true,
    virtio_transport: true,
    channel_path: "/run/libvirt/qemu/channel",
    libvirt_channel_dir: "/run/libvirt/qemu/channel"
  }

  describe "vhostmd is a requirement of every host" do
    test "a host that is known not to be ready is an error, even when all hosts alike" do
      broken = %{@vhostmd_ok | active: false}
      hosts = [host("a", %{vhostmd: broken}), host("b", %{vhostmd: broken})]

      findings = ClusterCompat.check(hosts)

      assert [
               %{severity: :error, kind: :host_requirement, hosts: ["a"], message: msg},
               %{hosts: ["b"]}
             ] =
               findings

      assert msg =~ "service is not running"
      assert msg =~ "SAP requires it"
    end

    test "a ready host, and a host that did not report vhostmd, are fine" do
      assert ClusterCompat.check([
               host("a", %{vhostmd: @vhostmd_ok}),
               host("b", %{vhostmd: @vhostmd_ok})
             ]) ==
               []

      assert ClusterCompat.check([host("a"), host("b")]) == []
    end

    test "a host without a working vhostmd cannot join, not even an empty cluster or one that is as broken" do
      broken = %{@vhostmd_ok | installed: false}
      c = host("c", %{vhostmd: broken})

      assert {:error, [%{kind: :host_requirement, hosts: ["c"], message: msg}]} =
               ClusterCompat.join(c, [])

      assert msg =~ "not installed"

      assert {:error, [%{kind: :host_requirement}]} =
               ClusterCompat.join(c, [host("a", %{vhostmd: broken})])

      assert :ok = ClusterCompat.join(host("c", %{vhostmd: @vhostmd_ok}), [host("a")])
    end

    test "where it is not required, hosts without it are only a warning once a host has it running" do
      none = %{@vhostmd_ok | installed: false}
      hosts = [host("a", %{vhostmd: @vhostmd_ok}), host("b", %{vhostmd: none}), host("c")]

      findings = ClusterCompat.check(hosts, require_vhostmd: false)
      assert [%{severity: :warning, subject: subject}] = findings
      assert subject =~ "vhostmd"
      refute Enum.any?(findings, &(&1.severity == :error))

      # Nobody has it: nothing to flag. Everybody has it: nothing either.
      assert ClusterCompat.check([host("b", %{vhostmd: none}), host("d", %{vhostmd: none})],
               require_vhostmd: false
             ) == []

      assert ClusterCompat.check(
               [host("a", %{vhostmd: @vhostmd_ok}), host("e", %{vhostmd: @vhostmd_ok})],
               require_vhostmd: false
             ) == []
    end

    test "a cluster that does not require vhostmd accepts hosts without it" do
      broken = %{@vhostmd_ok | installed: false}
      hosts = [host("a", %{vhostmd: broken}), host("b", %{vhostmd: broken})]

      assert ClusterCompat.check(hosts, require_vhostmd: false) == []
      assert ClusterCompat.requirement_findings(hosts, require_vhostmd: false) == []
      assert :ok = ClusterCompat.join(host("c", %{vhostmd: broken}), [], require_vhostmd: false)

      # The same hosts are errors where it is required, which is the default.
      assert [%{kind: :host_requirement}, %{kind: :host_requirement}] =
               ClusterCompat.requirement_findings(hosts)

      assert {:error, [%{kind: :host_requirement}]} =
               ClusterCompat.join(host("c", %{vhostmd: broken}), [], require_vhostmd: true)
    end

    test "a host that did not report vhostmd does not stop one that did from joining" do
      assert :ok =
               ClusterCompat.join(host("c", %{vhostmd: @vhostmd_ok}), [host("a", %{vhostmd: nil})])
    end
  end

  describe "join/2" do
    test "an alike host may join, an unlike one is refused with what differs" do
      members = [host("a"), host("b")]
      assert :ok = ClusterCompat.join(host("c"), members)
      assert :ok = ClusterCompat.join(host("c"), [])

      assert {:error, [%{subject: "virtual TPM"}]} =
               ClusterCompat.join(host("c", %{{:domain, :tpm} => false}), members)
    end

    test "warnings do not stop a host and old differences are not charged to the new one" do
      assert :ok = ClusterCompat.join(host("c", %{libvirt_version: "9.0.0"}), [host("a")])

      odd = host("a", %{{:domain, :tpm} => false})
      assert :ok = ClusterCompat.join(host("c", %{{:domain, :tpm} => false}), [odd, host("b")])
    end

    test "a member is not compared with itself" do
      members = [host("a"), host("b")]
      assert :ok = ClusterCompat.join(host("a"), members)
    end
  end
end
