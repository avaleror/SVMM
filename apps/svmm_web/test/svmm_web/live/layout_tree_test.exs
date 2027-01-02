defmodule SvmmWeb.LayoutTreeTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Inventory

  setup [:register_and_log_in]

  setup do
    clean_inventory_on_exit()
    n = System.unique_integer([:positive])
    agent = "tree-agent-#{n}"
    host = "tree-host-#{n}"
    {:ok, cluster} = Inventory.create_cluster("tree-cluster-#{n}")

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: host, hostname: "tree-kvm-#{n}", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    :ok = Inventory.assign_host(host, cluster.id)
    add_vm(agent, "tree-vm-#{n}", "tree-guest-#{n}")
    {:ok, agent: agent, host: host, cluster: cluster, vm: "tree-vm-#{n}", n: n}
  end

  defp add_vm(agent, uuid, name) do
    send_event(agent, :vm, %{
      change: :added,
      uuid: uuid,
      name: name,
      state: :running,
      vcpus: 1,
      memory_bytes: 1024,
      xml: "<domain type='kvm'><name>#{name}</name><uuid>#{uuid}</uuid></domain>"
    })
  end

  defp send_event(agent, kind, payload) do
    Ingress.handle(%Event{
      kind: kind,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: payload
    })
  end

  test "every signed-in page has the tree with the cluster, host and VM", %{conn: conn} = ctx do
    for path <- ["/", "/clusters", "/hosts", "/vms", "/networks", "/storage"] do
      {:ok, view, _} = live(conn, path)
      assert has_element?(view, "#tree-sidebar"), path
      assert has_element?(view, "#tree-cluster-#{ctx.cluster.id}"), path
      assert has_element?(view, "#tree-host-#{ctx.host}"), path
      assert has_element?(view, "#tree-vm-#{ctx.vm}"), path
    end
  end

  test "the page the user is on is marked in the tree", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.vm}")
    assert has_element?(view, "#tree-vm-#{ctx.vm}[data-selected=true]")
    refute has_element?(view, "#tree-host-#{ctx.host} > summary[data-selected=true]")

    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
    assert has_element?(view, "#tree-host-#{ctx.host} > summary[data-selected=true]")

    {:ok, view, _} = live(conn, ~p"/clusters/#{ctx.cluster.id}")
    assert has_element?(view, "#tree-cluster-#{ctx.cluster.id} > summary[data-selected=true]")
  end

  test "the tree follows what agents report", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms")
    refute has_element?(view, "#tree-vm-late-#{ctx.n}")

    add_vm(ctx.agent, "late-#{ctx.n}", "late-guest")
    # The page and the tree reload 250 ms after an event.
    Process.sleep(500)
    render(view)
    assert has_element?(view, "#tree-vm-late-#{ctx.n}")
  end

  test "a user limited to other clusters does not see this one", ctx do
    {:ok, other} = Inventory.create_cluster("someone-elses-#{ctx.n}")
    %{conn: conn} = log_in_as(Phoenix.ConnTest.build_conn(), ["viewer"], [other.id])
    {:ok, view, _} = live(conn, ~p"/vms")

    assert has_element?(view, "#tree-cluster-#{other.id}")
    refute has_element?(view, "#tree-cluster-#{ctx.cluster.id}")
    refute has_element?(view, "#tree-vm-#{ctx.vm}")
  end
end
