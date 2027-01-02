defmodule SvmmWeb.ClusterChecksLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Inventory

  setup [:register_and_log_in]

  setup do
    clean_inventory_on_exit()
    n = System.unique_integer([:positive])
    {:ok, n: n}
  end

  defp send_event(agent, kind, payload) do
    Ingress.handle(%Event{
      kind: kind,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: payload
    })
  end

  defp register(agent, host, networks) do
    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: host, hostname: "kvm-" <> host, os: %{}, cpu_model: "x", cpu_count: 4}
    })

    send_event(agent, :host_resources, %{
      networks: networks,
      pools: [],
      devices: [],
      interfaces: []
    })
  end

  defp net(name),
    do: %{
      name: name,
      uuid: name,
      active: true,
      persistent: true,
      autostart: true,
      bridge: "virbr0",
      forward_mode: "nat",
      address: "192.168.122.1/24",
      dhcp: true
    }

  test "the cluster page lists what the hosts disagree on", %{
    conn: conn,
    n: n
  } do
    {:ok, cluster} = Inventory.create_cluster("Lab #{n}")
    a = {"ck-agent-a-#{n}", "ck-host-a-#{n}"}
    b = {"ck-agent-b-#{n}", "ck-host-b-#{n}"}
    register(elem(a, 0), elem(a, 1), [net("lan")])
    register(elem(b, 0), elem(b, 1), [])
    :ok = Inventory.assign_host(elem(a, 1), cluster.id)
    :ok = Inventory.assign_host(elem(b, 1), cluster.id)

    {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")
    assert has_element?(view, "#checks-summary", "0 errors")
    assert has_element?(view, "#checks-summary", "1 warnings")

    assert has_element?(
             view,
             "#check-0[data-severity=warning]",
             "Network lan is not defined on kvm-ck-host-b-#{n}"
           )
  end

  test "an agreeing cluster is reported clean, and the clusters list links to the page", %{
    conn: conn,
    n: n
  } do
    {:ok, cluster} = Inventory.create_cluster("Clean #{n}")
    register("ck-agent-c-#{n}", "ck-host-c-#{n}", [net("lan")])
    :ok = Inventory.assign_host("ck-host-c-#{n}", cluster.id)

    {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")
    assert has_element?(view, "#checks-ok")

    {:ok, list, _} = live(conn, ~p"/clusters")
    assert has_element?(list, "#cluster-link-#{cluster.id}")
  end

  test "an unknown cluster goes back to the list", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/clusters"}}} =
             live(conn, ~p"/clusters/does-not-exist")
  end

  test "the cluster page shows networks and pools by host", %{conn: conn, n: n} do
    {:ok, cluster} = Inventory.create_cluster("Matrix #{n}")
    a = "ck-host-ma-#{n}"
    b = "ck-host-mb-#{n}"
    register("ck-agent-ma-#{n}", a, [net("lan"), net("dmz")])
    register("ck-agent-mb-#{n}", b, [net("lan")])
    :ok = Inventory.assign_host(a, cluster.id)
    :ok = Inventory.assign_host(b, cluster.id)

    {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")

    assert has_element?(view, "#cluster-networks-table")
    assert has_element?(view, "#cluster-network-lan-#{a}", "active")
    assert has_element?(view, "#cluster-network-dmz-#{a}", "active")
    assert has_element?(view, "#cluster-network-dmz-#{b}", "missing")
    assert has_element?(view, "#cluster-pools-empty")
  end

  describe "hosts of the cluster" do
    setup %{n: n} do
      # The test config has no Default cluster; these tests need it.
      Application.put_env(:svmm_topology, :default_cluster, true)
      on_exit(fn -> Application.put_env(:svmm_topology, :default_cluster, false) end)
      Svmm.Topology.ensure_default_cluster()
      {:ok, cluster} = Inventory.create_cluster("Hosts #{n}")
      host = "ch-host-#{n}"
      register("ch-agent-#{n}", host, [net("lan")])
      :ok = Inventory.assign_host(host, cluster.id)
      {:ok, cluster: cluster, host: host}
    end

    test "the page lists them, with links to the VMs of the cluster and of the host", %{
      conn: conn,
      cluster: cluster,
      host: host
    } do
      {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")
      assert has_element?(view, "#cluster-host-#{host}", "kvm-#{host}")
      assert has_element?(view, ~s|#cluster-host-#{host} a[href="/hosts/#{host}"]|)

      assert has_element?(
               view,
               ~s|#cluster-vms-link[href="/vms?cluster=#{cluster.id}"]|
             )

      assert has_element?(
               view,
               ~s|#cluster-host-vms-#{host}[href="/vms?host=#{host}"]|
             )
    end

    test "an admin moves a host to Default, and the cluster no longer lists it", %{
      conn: conn,
      cluster: cluster,
      host: host
    } do
      {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")
      assert has_element?(view, "#move-#{host}[data-confirm*='no automatic placement']")
      view |> element("#move-#{host}") |> render_click()

      refute has_element?(view, "#cluster-host-#{host}")
      assert has_element?(view, "#cluster-hosts-empty")
      assert Inventory.get_host(host).cluster_id == Svmm.Topology.default_cluster_id()
    end

    test "a power user sees the hosts but has no button, and cannot send the event", %{
      conn: conn,
      cluster: cluster,
      host: host
    } do
      %{conn: conn} = log_in_as(conn, ["power_user"], [cluster.id])
      {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")
      assert has_element?(view, "#cluster-host-#{host}")
      refute has_element?(view, "#move-#{host}")

      render_hook(view, "move_to_default", %{"uuid" => host})
      assert Inventory.get_host(host).cluster_id == cluster.id
    end

    test "the Default cluster has no move button", %{conn: conn, host: host} do
      default = Svmm.Topology.default_cluster_id()
      Svmm.Topology.ensure_default_cluster()
      :ok = Inventory.assign_host(host, default)
      {:ok, view, _} = live(conn, ~p"/clusters/#{default}")
      assert has_element?(view, "#cluster-host-#{host}")
      refute has_element?(view, "#move-#{host}")
    end
  end

  test "the VM and host lists show a chip for the cluster of the URL, and it can be removed", %{
    conn: conn,
    n: n
  } do
    {:ok, cluster} = Inventory.create_cluster("Chip #{n}")

    {:ok, view, _} = live(conn, SvmmWeb.ListFilters.vms_path(%{"cluster" => cluster.id}))
    assert has_element?(view, "#scope-cluster", "Chip #{n}")
    view |> element("#scope-cluster-clear") |> render_click()
    refute has_element?(view, "#scope-chips")
    assert_patch(view, "/vms")

    {:ok, view, _} = live(conn, SvmmWeb.ListFilters.hosts_path(%{"cluster" => cluster.id}))
    assert has_element?(view, "#scope-cluster", "Chip #{n}")
  end
end
