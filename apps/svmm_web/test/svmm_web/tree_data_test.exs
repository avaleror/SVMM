defmodule SvmmWeb.TreeDataTest do
  use SvmmWeb.ConnCase, async: true

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Inventory
  alias SvmmWeb.TreeData

  setup do
    clean_inventory_on_exit()
    :ok
  end

  defp register(agent, host, opts) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: agent,
      received_at: Keyword.get(opts, :now, DateTime.utc_now()),
      payload: %{
        connection_type: Keyword.get(opts, :type, :system),
        user: Keyword.get(opts, :user, ""),
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{
          uuid: host,
          hostname: Keyword.get(opts, :hostname, "host-" <> host),
          os: %{name: "linux", version: "openSUSE", kernel: "6.12"},
          cpu_model: "EPYC",
          cpu_generation: "Rome",
          cpu_vendor: "AMD",
          cpu_count: 8,
          memory_bytes: 32 * 1_073_741_824,
          nics: [],
          capabilities: %{}
        }
      }
    })
  end

  defp add_vm(agent, uuid, name) do
    Ingress.handle(%Event{
      kind: :vm,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :added,
        uuid: uuid,
        name: name,
        state: :running,
        vcpus: 2,
        memory_bytes: 2_147_483_648,
        xml: ~s(<domain type="kvm"><name>#{name}</name></domain>)
      }
    })
  end

  describe "build_tree/2" do
    test "constructs nested hierarchy of clusters, hosts, and vms" do
      {:ok, cluster} = Inventory.create_cluster("Production")
      register("agent-1", "host-1", hostname: "prod-node-1")
      :ok = Inventory.assign_host("host-1", cluster.id)
      add_vm("agent-1", "vm-1", "app-server")

      register("agent-2", "host-2", hostname: "spare-node")

      principal = %{username: "admin", role: "admin", clusters: :all}
      tree = TreeData.build_tree(principal)

      assert %{clusters: clusters, unassigned_hosts: unassigned} = tree

      assert Enum.any?(clusters, fn c ->
               c.id == cluster.id &&
                 Enum.any?(c.hosts, fn h ->
                   h.uuid == "host-1" &&
                     Enum.any?(h.vms, &(&1.uuid == "vm-1"))
                 end)
             end)

      assert Enum.any?(unassigned, fn h -> h.uuid == "host-2" end)
    end
  end
end
