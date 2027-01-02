defmodule Svmm.Grpc.UsagePayloadTest do
  use ExUnit.Case, async: true

  alias Svmm.Agent.V1.{DomainCapabilities, HostCapabilities, HostHardware, Registration, VmUsage}
  alias Svmm.Grpc.Payload

  test "usage samples keep counters and turn an unknown memory use into nil" do
    usage = %VmUsage{
      samples: [
        %VmUsage.Sample{
          vm_uuid: "a",
          observed_at: %Google.Protobuf.Timestamp{seconds: 1_700_000_000, nanos: 500_000_000},
          vcpus: 2,
          cpu_time_ns: 123,
          memory_total_bytes: 1000,
          memory_used_bytes: 400,
          memory_used_known: true
        },
        %VmUsage.Sample{vm_uuid: "b", memory_total_bytes: 1000, memory_used_bytes: 0}
      ]
    }

    assert %{samples: [a, b]} = Payload.from_proto(:vm_usage, usage)

    assert %{vm_uuid: "a", vcpus: 2, cpu_time_ns: 123, memory_used_bytes: 400} = a
    assert a.observed_at == ~U[2023-11-14 22:13:20.500000Z]
    assert b.memory_used_bytes == nil
    assert b.observed_at == nil
  end

  test "host usage keeps its counters" do
    usage = %Svmm.Agent.V1.HostUsage{
      observed_at: %Google.Protobuf.Timestamp{seconds: 1_700_000_000},
      cpu_total_ns: 9,
      cpu_idle_ns: 4,
      memory_total_bytes: 1000,
      memory_available_bytes: 400
    }

    assert Payload.from_proto(:host_usage, usage) == %{
             observed_at: ~U[2023-11-14 22:13:20.000000Z],
             cpu_total_ns: 9,
             cpu_idle_ns: 4,
             memory_total_bytes: 1000,
             memory_available_bytes: 400
           }
  end

  test "registration carries the domain capabilities, or none" do
    domain = %DomainCapabilities{
      arch: "aarch64",
      machine: "virt",
      max_vcpus: 512,
      uefi: true,
      disk_bus_types: ["virtio", "scsi"],
      tpm: false,
      external_snapshot: true
    }

    reg = %Registration{
      host: %HostHardware{uuid: "u"},
      capabilities: %HostCapabilities{libvirt_version: "10.0.0", domain: domain}
    }

    assert %{host: %{capabilities: %{libvirt_version: "10.0.0", domain: d}}} =
             Payload.from_proto(:registration, reg)

    assert %{arch: "aarch64", machine: "virt", max_vcpus: 512, uefi: true, tpm: false} = d
    assert d.disk_bus_types == ["virtio", "scsi"] and d.external_snapshot

    # An agent that could not say leaves the key out, which the gates read as unknown.
    bare = %Registration{host: %HostHardware{uuid: "u"}, capabilities: %HostCapabilities{}}
    assert %{host: %{capabilities: caps}} = Payload.from_proto(:registration, bare)
    refute Map.has_key?(caps, :domain)
    refute Map.has_key?(caps, :domain_error)

    # ... and the reason, when it gave one.
    why = %Registration{
      host: %HostHardware{uuid: "u"},
      capabilities: %HostCapabilities{domain_error: "no emulator for x86_64"}
    }

    assert %{host: %{capabilities: caps}} = Payload.from_proto(:registration, why)
    assert caps.domain_error == "no emulator for x86_64"
    refute Map.has_key?(caps, :domain)
  end

  test "host resources keep the fields of networks and pools" do
    res = %Svmm.Agent.V1.HostResources{
      networks: [
        %Svmm.Agent.V1.HostResources.Network{
          name: "default",
          active: true,
          bridge: "virbr0",
          forward_mode: "nat",
          address: "192.168.122.1/24",
          dhcp: true
        }
      ],
      pools: [
        %Svmm.Agent.V1.HostResources.StoragePool{
          name: "images",
          type: "dir",
          path: "/var/lib/libvirt/images",
          capacity_bytes: 100,
          volume_count: 3,
          source: "nas:/export",
          outside_pool_roots: true
        }
      ]
    }

    assert %{networks: [net], pools: [pool]} = Payload.from_proto(:host_resources, res)

    assert %{name: "default", active: true, bridge: "virbr0", forward_mode: "nat", dhcp: true} =
             net

    assert net.address == "192.168.122.1/24"

    assert %{
             name: "images",
             type: "dir",
             capacity_bytes: 100,
             volume_count: 3,
             active: false,
             source: "nas:/export",
             outside_pool_roots: true
           } =
             pool
  end

  test "the default route of the host is carried over, and absent from an older agent" do
    res = %Svmm.Agent.V1.HostResources{
      default_route: %Svmm.Agent.V1.HostResources.DefaultRoute{
        present: true,
        gateway: "10.0.0.1",
        interface: "br0",
        gateway_resolved: true
      }
    }

    assert %{default_route: %{present: true, gateway: "10.0.0.1", gateway_resolved: true}} =
             Payload.from_proto(:host_resources, res)

    assert %{default_route: nil} =
             Payload.from_proto(:host_resources, %Svmm.Agent.V1.HostResources{})
  end
end
