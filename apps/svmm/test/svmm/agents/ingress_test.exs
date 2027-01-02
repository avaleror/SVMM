defmodule Svmm.Agents.IngressTest do
  use ExUnit.Case, async: false

  alias Phoenix.PubSub
  alias Svmm.Agents.{Command, Commands, Event, Ingress, Registry}

  test "handle touches registry and broadcasts to PubSub" do
    PubSub.subscribe(Svmm.PubSub, "agents")

    event = %Event{
      kind: :registration,
      agent_id: "test-agent-ingress",
      payload: %{connection_type: :system, user: "", agent_version: "0.2.0", host: nil},
      received_at: DateTime.utc_now()
    }

    assert Ingress.handle(event) == :ok
    assert_receive %Event{kind: :registration, agent_id: "test-agent-ingress"}

    agent = Registry.get_agent("test-agent-ingress")
    assert agent != nil
    assert agent.status == :online
  end

  test "routine events go to the topic of their agent only" do
    PubSub.subscribe(Svmm.PubSub, "agents")
    PubSub.subscribe(Svmm.PubSub, Ingress.agent_topic("routine-agent"))
    PubSub.subscribe(Svmm.PubSub, Ingress.agent_topic("other-agent"))

    payloads = %{
      heartbeat: %{agent_version: "0.2.0"},
      vm_usage: %{samples: []},
      host_usage: %{
        observed_at: nil,
        cpu_total_ns: 2,
        cpu_idle_ns: 1,
        memory_total_bytes: 2,
        memory_available_bytes: 1
      },
      vm_addresses: %{vms: []},
      host_resources: %{networks: [], pools: []}
    }

    for kind <- Ingress.routine_kinds() do
      :ok =
        Ingress.handle(%Event{
          kind: kind,
          agent_id: "routine-agent",
          payload: Map.fetch!(payloads, kind),
          received_at: DateTime.utc_now()
        })

      assert_receive %Event{kind: ^kind, agent_id: "routine-agent"}
    end

    # Not to everybody, and not to the topic of another agent.
    refute_receive %Event{}, 50
  end

  test "the other events go to the topic of their agent and to everybody" do
    PubSub.subscribe(Svmm.PubSub, "agents")
    PubSub.subscribe(Svmm.PubSub, Ingress.agent_topic("goodbye-agent"))

    :ok =
      Ingress.handle(%Event{
        kind: :goodbye,
        agent_id: "goodbye-agent",
        payload: %{reason: :reboot, message: "", expected_seconds: 0},
        received_at: DateTime.utc_now()
      })

    assert_receive %Event{kind: :goodbye}
    assert_receive %Event{kind: :goodbye}
  end

  describe "inventory ingestion" do
    setup do
      on_exit(fn ->
        for prefix <- ["topology/hosts/", "topology/connections/", "topology/vms/"],
            {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, prefix)),
            String.contains?(key, "ingress") do
          EKV.delete(:svmm_cluster, key)
        end
      end)
    end

    defp ev(kind, payload),
      do: %Event{
        kind: kind,
        agent_id: "ingress-agent",
        payload: payload,
        received_at: DateTime.utc_now()
      }

    test "registration, vm and sync events populate the inventory" do
      reg = %{connection_type: :system, host: %{uuid: "ingress-host", hostname: "h"}}
      assert :ok = Ingress.handle(ev(:registration, reg))

      assert :ok =
               Ingress.handle(
                 ev(:vm, %{change: :added, uuid: "ingress-v1", name: "a", xml: "<d/>"})
               )

      assert :ok =
               Ingress.handle(
                 ev(:vm, %{change: :added, uuid: "ingress-v2", name: "b", xml: "<d/>"})
               )

      assert Svmm.Topology.get_vm("ingress-agent", "ingress-v1")

      assert :ok = Ingress.handle(ev(:vm_sync_complete, %{vm_uuids: ["ingress-v1"]}))
      assert Svmm.Topology.get_vm("ingress-agent", "ingress-v1")
      refute Svmm.Topology.get_vm("ingress-agent", "ingress-v2")

      # Large payloads stay out of the in-memory registry.
      assert Registry.get_agent("ingress-agent").metadata
             |> Map.keys()
             |> Enum.all?(&(&1 in [:agent_version, :connection_type, :user]))
    end

    test "snapshots are replaced by each report and forgotten with the VM" do
      snap = fn name, at ->
        %{
          name: name,
          parent: "",
          description: "",
          state: "shutoff",
          created_at: at,
          current: false,
          kind: "internal",
          memory: false
        }
      end

      first = ~U[2026-01-01 10:00:00Z]
      second = ~U[2026-01-02 10:00:00Z]

      Ingress.handle(
        ev(:vm_snapshots, %{
          vm_uuid: "ingress-s1",
          snapshots: [snap.("b", second), snap.("a", first)]
        })
      )

      assert ["a", "b"] =
               "ingress-agent" |> Svmm.Agents.VmSnapshots.get("ingress-s1") |> Enum.map(& &1.name)

      Ingress.handle(ev(:vm_snapshots, %{vm_uuid: "ingress-s1", snapshots: [snap.("c", first)]}))

      assert ["c"] =
               "ingress-agent" |> Svmm.Agents.VmSnapshots.get("ingress-s1") |> Enum.map(& &1.name)

      # A full refresh without the VM forgets its snapshots, an empty list too.
      Ingress.handle(ev(:vm_sync_complete, %{vm_uuids: []}))
      assert Svmm.Agents.VmSnapshots.get("ingress-agent", "ingress-s1") == []

      Ingress.handle(ev(:vm_snapshots, %{vm_uuid: "ingress-s2", snapshots: [snap.("x", first)]}))
      Ingress.handle(ev(:vm_snapshots, %{vm_uuid: "ingress-s2", snapshots: []}))
      assert Svmm.Agents.VmSnapshots.get("ingress-agent", "ingress-s2") == []
      assert :ok = Svmm.Agents.VmSnapshots.put("ingress-agent", %{bogus: true})
    end

    test "an agent that claims the host of another says nothing about that host" do
      reg = fn uuid, cpus ->
        %{connection_type: :system, host: %{uuid: uuid, hostname: "h", cpu_count: cpus}}
      end

      other = fn kind, payload -> %{ev(kind, payload) | agent_id: "ingress-rogue"} end

      assert :ok = Ingress.handle(ev(:registration, reg.("ingress-host-c", 16)))
      assert :ok = Ingress.handle(other.(:registration, reg.("ingress-host-c", 99)))

      # Nothing of the rogue is written: not the host, not the VMs it reports.
      assert Svmm.Topology.get_host("ingress-host-c").cpu_count == 16
      assert Svmm.Topology.refused?("ingress-rogue")

      assert :ok =
               Ingress.handle(
                 other.(:vm, %{change: :added, uuid: "ingress-fake", name: "fake", xml: "<d/>"})
               )

      refute Svmm.Topology.get_vm("ingress-rogue", "ingress-fake")
      assert :ok = Ingress.handle(other.(:host_usage, %{}))
      refute Svmm.Agents.HostUsage.get("ingress-rogue")

      # An administrator allows it: it then registers and is heard.
      assert :ok = Svmm.Topology.bind("ingress-rogue", "ingress-host-c")
      assert :ok = Ingress.handle(other.(:registration, reg.("ingress-host-c", 16)))

      assert :ok =
               Ingress.handle(
                 other.(:vm, %{change: :added, uuid: "ingress-real", name: "real", xml: "<d/>"})
               )

      assert Svmm.Topology.get_vm("ingress-rogue", "ingress-real")
    end

    test "malformed registration and vm events do not crash" do
      assert :ok = Ingress.handle(ev(:registration, %{hostname: "old-shape"}))
      assert :ok = Ingress.handle(ev(:vm, %{uuid: ""}))
    end
  end

  describe "command progress" do
    test "is recorded on the pending command and kept off the agents topic" do
      PubSub.subscribe(Svmm.PubSub, Commands.topic())
      PubSub.subscribe(Svmm.PubSub, "agents")

      :ok =
        Commands.track(
          %Command{id: "ingress-prog", action: :change_volume, params: %{}},
          "ingress-agent"
        )

      Ingress.handle(%Event{
        kind: :command_progress,
        agent_id: "ingress-agent",
        payload: %{
          command_id: "ingress-prog",
          step: "copying",
          message: "Copying a",
          percent: 25,
          bytes_done: 1,
          bytes_total: 4,
          step_index: 0,
          step_count: 0
        },
        received_at: DateTime.utc_now()
      })

      assert %{status: :pending, progress: %{step: "copying", percent: 25}} =
               Commands.get("ingress-prog")

      assert_receive {:command_updated, %{id: "ingress-prog", progress: %{percent: 25}}}
      # Several a second must not make every page that follows "agents" reload.
      refute_receive %Event{kind: :command_progress}, 50
    end

    test "for an unknown command or another agent is ignored" do
      :ok =
        Commands.track(%Command{id: "ingress-prog2", action: :ping, params: %{}}, "ingress-agent")

      for {agent, id} <- [
            {"ingress-agent", "unknown"},
            {"someone-else", "ingress-prog2"},
            {"ingress-agent", nil}
          ] do
        assert :ok =
                 Ingress.handle(%Event{
                   kind: :command_progress,
                   agent_id: agent,
                   payload: %{
                     command_id: id,
                     step: "x",
                     message: "",
                     percent: nil,
                     bytes_done: 0,
                     bytes_total: 0,
                     step_index: 0,
                     step_count: 0
                   },
                   received_at: DateTime.utc_now()
                 })
      end

      assert %{progress: nil} = Commands.get("ingress-prog2")
    end
  end

  describe "command results" do
    test "complete the pending command and are broadcast" do
      PubSub.subscribe(Svmm.PubSub, Commands.topic())
      cmd = %Command{id: "ingress-cmd", action: :ping, params: %{echo: ""}}
      :ok = Commands.track(cmd, "ingress-agent")

      Ingress.handle(%Event{
        kind: :command_result,
        agent_id: "ingress-agent",
        payload: %{
          command_id: "ingress-cmd",
          status: :ok,
          error_code: nil,
          message: "",
          data: %{"echo" => "x"}
        },
        received_at: DateTime.utc_now()
      })

      assert %{status: :ok, result: %{data: %{"echo" => "x"}}} =
               Commands.get("ingress-cmd")

      assert_receive {:command_updated, %{id: "ingress-cmd", status: :ok}}
    end

    test "a VM cloned by a command that had timed out is marked as made by SVMM" do
      uuid = "ingress-late-#{System.unique_integer([:positive])}"
      on_exit(fn -> Svmm.Workloads.unmark(uuid) end)
      :ok = Commands.track(%Command{id: uuid, action: :clone_vm, params: %{}}, "ingress-agent")
      :ok = Commands.sweep(Commands, DateTime.add(DateTime.utc_now(), 61))
      assert %{status: :timeout} = Commands.get(uuid)

      Ingress.handle(%Event{
        kind: :command_result,
        agent_id: "ingress-agent",
        payload: %{
          command_id: uuid,
          status: :ok,
          error_code: nil,
          message: "",
          data: %{"vm_uuid" => uuid}
        },
        received_at: DateTime.utc_now()
      })

      assert %{status: :ok} = Commands.get(uuid)
      assert %{source: :created} = Svmm.Workloads.get(uuid)
    end

    test "results for unknown commands or from another agent are ignored" do
      cmd = %Command{id: "ingress-cmd2", action: :ping, params: %{echo: ""}}
      :ok = Commands.track(cmd, "ingress-agent")

      for {agent, id} <- [
            {"ingress-agent", "unknown"},
            {"someone-else", "ingress-cmd2"},
            {"ingress-agent", nil}
          ] do
        assert :ok =
                 Ingress.handle(%Event{
                   kind: :command_result,
                   agent_id: agent,
                   payload: %{
                     command_id: id,
                     status: :ok,
                     error_code: nil,
                     message: "",
                     data: %{}
                   },
                   received_at: DateTime.utc_now()
                 })
      end

      assert %{status: :pending} = Commands.get("ingress-cmd2")
    end
  end
end
