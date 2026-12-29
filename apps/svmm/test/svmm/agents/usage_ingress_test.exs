defmodule Svmm.Agents.UsageIngressTest do
  use ExUnit.Case, async: false

  alias Svmm.Agents.{Event, Ingress, VmUsage}

  test "usage events are stored, shown in the inventory and dropped with the VM" do
    agent = "ingress-usage-#{System.unique_integer([:positive])}"
    uuid = "usage-vm"
    now = DateTime.utc_now()

    reg = %{connection_type: :system, host: %{uuid: agent <> "-host", hostname: "h"}}

    vm = %{
      change: :added,
      uuid: uuid,
      name: "n",
      state: :running,
      vcpus: 2,
      memory_bytes: 1000,
      xml: "<domain/>"
    }

    sample = fn secs, cpu_s ->
      %{
        vm_uuid: uuid,
        observed_at: DateTime.add(now, secs),
        vcpus: 2,
        cpu_time_ns: cpu_s * 1_000_000_000,
        memory_total_bytes: 1000,
        memory_used_bytes: 250
      }
    end

    send_event = fn kind, payload ->
      Ingress.handle(%Event{kind: kind, agent_id: agent, payload: payload, received_at: now})
    end

    send_event.(:registration, reg)
    send_event.(:vm, vm)
    send_event.(:vm_usage, %{samples: [sample.(0, 0)]})
    send_event.(:vm_usage, %{samples: [sample.(10, 5)]})

    view = Svmm.Inventory.get_vm(agent, uuid)
    assert %{memory_used_bytes: 250, memory_total_bytes: 1000, cpu_percent: pct} = view.usage
    assert_in_delta pct, 25.0, 0.01

    # A VM that is not running has no usage, whatever was reported before.
    send_event.(:vm, %{vm | change: :modified, state: :shutoff})
    assert Svmm.Inventory.get_vm(agent, uuid).usage == nil

    send_event.(:vm, %{vm | change: :removed})
    assert VmUsage.get(agent, uuid) == nil
    Svmm.Topology.delete_vm(agent, uuid)
    EKV.delete(:svmm_cluster, "topology/connections/" <> agent)
    EKV.delete(:svmm_cluster, "topology/hosts/" <> agent <> "-host")
  end
end
