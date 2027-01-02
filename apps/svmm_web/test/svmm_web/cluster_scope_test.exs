defmodule SvmmWeb.ClusterScopeTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Inventory
  alias SvmmWeb.Scope

  setup [:register_and_log_in]

  setup do
    clean_inventory_on_exit()
    n = System.unique_integer([:positive])
    {:ok, a} = Inventory.create_cluster("scope-a-#{n}")
    {:ok, b} = Inventory.create_cluster("scope-b-#{n}")
    one = vm_in(a, "scope-one-#{n}", n)
    two = vm_in(b, "scope-two-#{n}", n)
    {:ok, a: a, b: b, one: one, two: two, n: n}
  end

  defp vm_in(cluster, name, n) do
    agent = "agent-#{name}"
    host = "host-#{name}"

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: host, hostname: host, os: %{}, cpu_model: "x", cpu_count: 1}
    })

    :ok = Inventory.assign_host(host, cluster.id)

    send_event(agent, :vm, %{
      change: :added,
      uuid: "uuid-#{name}-#{n}",
      name: name,
      state: :running,
      vcpus: 1,
      memory_bytes: 1024,
      xml: "<domain type='kvm'><name>#{name}</name></domain>"
    })

    %{agent: agent, host: host, name: name, uuid: "uuid-#{name}-#{n}"}
  end

  defp send_event(agent, kind, payload) do
    Ingress.handle(%Event{
      kind: kind,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: payload
    })
  end

  defp pick(conn, cluster, return_to \\ "/vms"),
    do: put(conn, ~p"/scope/cluster?#{[cluster: cluster.id, return_to: return_to]}")

  describe "SvmmWeb.Scope" do
    test "a picked cluster narrows what an admin sees", %{a: a, one: one, two: two} do
      admin = %{username: "root", roles: ["admin"], clusters: []}
      all = Scope.new(admin)
      picked = Scope.new(admin, a.id)

      names = fn scope -> Inventory.list_vms() |> Scope.vms(scope) |> Enum.map(& &1.name) end
      assert one.name in names.(all) and two.name in names.(all)
      assert one.name in names.(picked)
      refute two.name in names.(picked)
      assert Scope.view_principal(picked).clusters == [a.id]
      assert Scope.view_principal(all).clusters == :all
    end

    test "a cluster the user may not see, or that does not exist, is no pick", %{a: a, b: b} do
      user = %{username: "ann", roles: ["viewer"], clusters: [a.id]}
      assert Scope.new(user, b.id).cluster_id == nil
      assert Scope.new(user, "no-such-cluster").cluster_id == nil
      assert Scope.new(user, a.id).cluster_id == a.id
    end
  end

  describe "the header" do
    test "no pick: a quiet bar with every cluster to pick", %{conn: conn, a: a, b: b} do
      {:ok, view, _} = live(conn, ~p"/vms")
      assert has_element?(view, "#scope-bar[data-scope=all]")
      assert has_element?(view, "#scope-pick-#{a.id}")
      assert has_element?(view, "#scope-pick-#{b.id}")
      refute has_element?(view, "#scope-active")
    end

    test "the pick is kept, shown and narrows the lists and the tree",
         %{conn: conn, a: a, b: b, one: one, two: two} do
      conn = pick(conn, a)
      assert redirected_to(conn) == "/vms"

      {:ok, view, html} = live(recycle(conn), ~p"/vms")
      assert has_element?(view, "#scope-bar[data-scope=cluster]")
      assert has_element?(view, "#scope-active", a.name)
      assert has_element?(view, "#scope-clear")
      assert html =~ one.name
      refute html =~ two.name
      assert has_element?(view, "#tree-cluster-#{a.id}")
      refute has_element?(view, "#tree-cluster-#{b.id}")

      {:ok, _hosts, hosts_html} = live(recycle(conn), ~p"/hosts")
      assert hosts_html =~ one.host
      refute hosts_html =~ two.host
    end

    test "back to all clusters", %{conn: conn, a: a, two: two} do
      conn = conn |> pick(a) |> recycle() |> delete(~p"/scope/cluster?#{[return_to: "/hosts"]}")
      assert redirected_to(conn) == "/hosts"
      {:ok, _view, html} = live(recycle(conn), ~p"/vms")
      assert html =~ two.name
    end

    test "the page to return to must be a path of this server", %{conn: conn, a: a} do
      # A control character is dropped by browsers: `/<tab>/evil` would become `//evil`.
      assert redirected_to(pick(conn, a, "/\t/evil.example/x")) == "/"
      assert redirected_to(pick(conn, a, "/%09/evil.example/x")) == "/"
      assert redirected_to(pick(conn, a, "/vms\nSet-Cookie: x=1")) == "/"
      assert redirected_to(pick(conn, a, "//evil.example/x")) == "/"
      assert redirected_to(pick(conn, a, "https://evil.example")) == "/"
      assert redirected_to(pick(conn, a, "/\\evil.example")) == "/"
    end

    test "a user cannot pick a cluster they may not see", %{conn: conn, a: a, b: b, two: two} do
      %{conn: conn} = log_in_as(conn, ["viewer"], [a.id])
      conn = pick(conn, b)
      {:ok, _view, html} = live(recycle(conn), ~p"/vms")
      refute html =~ two.name
      refute has_element?(live_view_of(conn), "#scope-active")
    end
  end

  describe "the pick under a page" do
    test "the networks page lists the VMs of the picked cluster only",
         %{conn: conn, a: a, one: one, two: two} do
      {:ok, _view, all} = live(conn, ~p"/networks")
      assert all =~ one.name and all =~ two.name

      {:ok, _view, html} = live(recycle(pick(conn, a)), ~p"/networks")
      assert html =~ one.name
      refute html =~ two.name
    end

    test "a deleted cluster that was picked is no pick any more", %{conn: conn} do
      {:ok, empty} = Inventory.create_cluster("scope-empty")
      {:ok, view, _} = live(recycle(pick(conn, empty)), ~p"/vms")
      assert has_element?(view, "#scope-active")

      :ok = Inventory.delete_cluster(empty.id)
      send(view.pid, :tick)
      send(view.pid, :reload)

      refute has_element?(view, "#scope-active")
      assert :sys.get_state(view.pid).socket.assigns.current_scope.cluster_id == nil
    end

    test "a full reload follows the agents of an open host page", %{conn: conn, one: one} do
      {:ok, view, _} = live(conn, ~p"/hosts/#{one.host}")
      assert :sys.get_state(view.pid).socket.assigns.routine_agents == [one.agent]

      # An agent that is gone is dropped, one that is missing is added.
      :ok = Phoenix.PubSub.subscribe(Svmm.PubSub, Svmm.Agents.Ingress.agent_topic("ghost"))

      :sys.replace_state(view.pid, fn state ->
        put_in(state.socket, Phoenix.Component.assign(state.socket, :routine_agents, ["ghost"]))
      end)

      send(view.pid, :tick)
      send(view.pid, :reload)
      render(view)
      assert :sys.get_state(view.pid).socket.assigns.routine_agents == [one.agent]
    end

    test "a user cannot learn that a host exists in a cluster they may not see",
         %{conn: conn, a: a, two: two} do
      %{conn: viewer} = log_in_as(conn, ["viewer"], [a.id])
      viewer = pick(viewer, a)

      # The forbidden host, and one that does not exist, leave the pick alone alike.
      for host <- [two.host, "no-such-host"] do
        denied = get(recycle(viewer), ~p"/hosts/#{host}")
        assert denied.status in [200, 302]
        {:ok, view, _} = live(recycle(denied), ~p"/vms")
        assert has_element?(view, "#scope-bar[data-scope=cluster]"), host
      end
    end

    test "a live navigation to a host of another cluster asks for the page over HTTP",
         %{a: a, one: one, two: two} do
      admin = %{username: "root", roles: ["admin"], clusters: []}

      socket = fn scope ->
        %Phoenix.LiveView.Socket{
          transport_pid: self(),
          assigns: %{__changed__: %{}, current_scope: scope}
        }
      end

      host = fn h -> %{type: :host, id: h.host} end
      vm = fn v -> %{type: :vm, id: v.uuid, agent_id: v.agent} end

      picked = socket.(Scope.new(admin, a.id))
      # Another cluster's host or VM: yes (the page then drops the pick). Its own: no.
      assert SvmmWeb.LiveRefresh.foreign_cluster?(picked, host.(two))
      assert SvmmWeb.LiveRefresh.foreign_cluster?(picked, vm.(two))
      refute SvmmWeb.LiveRefresh.foreign_cluster?(picked, host.(one))
      refute SvmmWeb.LiveRefresh.foreign_cluster?(picked, vm.(one))
      # Nothing to leave without a pick, on a page that is not a host or VM, or for a host that
      # does not exist.
      refute SvmmWeb.LiveRefresh.foreign_cluster?(socket.(Scope.new(admin)), host.(two))
      refute SvmmWeb.LiveRefresh.foreign_cluster?(picked, %{type: :cluster, id: a.id})
      refute SvmmWeb.LiveRefresh.foreign_cluster?(picked, nil)
      refute SvmmWeb.LiveRefresh.foreign_cluster?(picked, %{type: :host, id: "no-such-host"})

      # Not on the first render: the plug has seen it, and a redirect there would loop.
      refute SvmmWeb.LiveRefresh.foreign_cluster?(%{picked | transport_pid: nil}, host.(two))

      # A user who may not see the other cluster is not told that the host exists.
      viewer = %{username: "ann", roles: ["viewer"], clusters: [a.id]}
      refute SvmmWeb.LiveRefresh.foreign_cluster?(socket.(Scope.new(viewer, a.id)), host.(two))
    end
  end

  describe "a host or VM opened by its URL" do
    test "drops the pick of another cluster, like All clusters", %{
      conn: conn,
      a: a,
      one: one,
      two: two
    } do
      conn = conn |> pick(a) |> recycle() |> get(~p"/hosts/#{two.host}")
      assert html_response(conn, 200) =~ ~s(data-scope="all")
      refute html_response(conn, 200) =~ "scope-active"
      # The browser keeps the cleared session: the next page shows every cluster again.
      {:ok, vms, html} = live(recycle(conn), ~p"/vms")
      assert has_element?(vms, "#scope-bar[data-scope=all]")
      assert html =~ one.name and html =~ two.name
    end

    test "a VM of another cluster does the same", %{conn: conn, a: a, two: two} do
      conn = pick(conn, a)
      {:ok, view, _} = live(recycle(conn), ~p"/vms/#{two.agent}/#{two.uuid}")
      assert has_element?(view, "#scope-bar[data-scope=all]")
    end

    test "keeps the pick when the page is of the picked cluster", %{conn: conn, a: a, one: one} do
      conn = pick(conn, a)
      {:ok, view, _} = live(recycle(conn), ~p"/hosts/#{one.host}")
      assert has_element?(view, "#scope-bar[data-scope=cluster]")
      {:ok, view, _} = live(recycle(conn), ~p"/vms/#{one.agent}/#{one.uuid}")
      assert has_element?(view, "#scope-bar[data-scope=cluster]")
    end

    test "a host that does not exist leaves the pick alone", %{conn: conn, a: a} do
      conn = pick(conn, a)
      conn = get(recycle(conn), ~p"/hosts/no-such-host")
      assert conn.status in [200, 302]
      {:ok, view, _} = live(recycle(conn), ~p"/vms")
      assert has_element?(view, "#scope-bar[data-scope=cluster]")
    end
  end

  describe "the VM list is a stream that follows the inventory" do
    test "a state change updates its row and a removed VM leaves", %{
      conn: conn,
      one: one,
      two: two
    } do
      {:ok, view, _} = live(conn, ~p"/vms")
      row = "#vm-#{one.agent}-#{one.uuid}"
      assert has_element?(view, row, "running")

      send_event(one.agent, :vm, %{
        change: :modified,
        uuid: one.uuid,
        name: one.name,
        state: :shutoff,
        vcpus: 1,
        memory_bytes: 1024,
        xml: "<domain type='kvm'><name>#{one.name}</name></domain>"
      })

      send(view.pid, :reload)
      assert render(view) =~ "shutoff"
      assert has_element?(view, row, "shutoff")
      assert has_element?(view, "#vm-#{two.agent}-#{two.uuid}")

      send_event(two.agent, :vm, %{change: :removed, uuid: two.uuid, name: two.name})
      send(view.pid, :reload)
      render(view)
      refute has_element?(view, "#vm-#{two.agent}-#{two.uuid}")
      assert has_element?(view, row)
    end
  end

  defp live_view_of(conn) do
    {:ok, view, _} = live(recycle(conn), ~p"/vms")
    view
  end
end
