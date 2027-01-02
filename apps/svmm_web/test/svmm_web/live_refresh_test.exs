defmodule SvmmWeb.LiveRefreshTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}

  setup [:register_and_log_in]

  setup do
    clean_inventory_on_exit()
    n = System.unique_integer([:positive])
    ctx = %{agent: "refresh-agent-#{n}", host: "refresh-host-#{n}", vm: "refresh-vm-#{n}"}

    register(ctx.agent, ctx.host)

    # The tree lists the VMs of hosts that are in a cluster.
    {:ok, cluster} = Svmm.Inventory.create_cluster("refresh-cluster-#{n}")
    :ok = Svmm.Inventory.assign_host(ctx.host, cluster.id)
    send_event(ctx.agent, :vm, vm_payload(ctx.vm))
    {:ok, ctx}
  end

  defp register(agent, host) do
    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: host, hostname: host, os: %{}, cpu_model: "x", cpu_count: 1}
    })
  end

  defp vm_payload(uuid) do
    %{
      change: :added,
      uuid: uuid,
      name: "guest",
      state: :running,
      vcpus: 1,
      memory_bytes: 1024,
      xml: "<domain type='kvm'><name>guest</name><uuid>#{uuid}</uuid></domain>"
    }
  end

  defp send_event(agent, kind, payload) do
    Ingress.handle(%Event{
      kind: kind,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: payload
    })
  end

  defp send_routine(agent) do
    send_event(agent, :heartbeat, %{agent_version: "0.2.0"})
    send_event(agent, :vm_usage, %{samples: []})
    send_event(agent, :vm_addresses, %{vms: []})
    send_event(agent, :host_resources, %{networks: [], pools: []})
  end

  # What the page is waiting to reload, once it has handled every message sent so far.
  defp pending(view), do: assigns(view).reload_pending

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  test "routine reports do not reload the lists", %{conn: conn} = ctx do
    for path <- ["/", "/clusters", "/hosts", "/vms", "/networks", "/storage"] do
      {:ok, view, _} = live(conn, path)
      send_routine(ctx.agent)
      assert pending(view) == nil, path
    end
  end

  test "the page of a host or a VM follows its own agent, without the tree",
       %{conn: conn} = ctx do
    other = ctx.agent <> "-other"
    register(other, ctx.host <> "-other")

    for path <- ["/hosts/#{ctx.host}", "/vms/#{ctx.agent}/#{ctx.vm}"] do
      {:ok, view, _} = live(conn, path)
      send_routine(other)
      assert pending(view) == nil, path

      send_routine(ctx.agent)
      assert pending(view) == :page, path
    end
  end

  test "a page reload keeps the tree it had, a full one builds it again",
       %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.vm}")
    old = %{clusters: [], unassigned_hosts: []}

    :sys.replace_state(view.pid, fn state ->
      put_in(state.socket, Phoenix.Component.assign(state.socket, :tree, old))
    end)

    send_event(ctx.agent, :vm_usage, %{samples: []})
    assert pending(view) == :page
    send(view.pid, :reload)
    assert %{reload_pending: nil, tree: ^old} = assigns(view)

    send(view.pid, :tick)
    send(view.pid, :reload)
    assert assigns(view).tree != old
  end

  test "a change that arrives while the page waits takes the tree along", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.vm}")
    send_event(ctx.agent, :vm_usage, %{samples: []})
    assert pending(view) == :page

    late = ctx.vm <> "-late"
    send_event(ctx.agent, :vm, vm_payload(late))
    assert pending(view) == :all

    # A routine event after it does not undo that.
    send_event(ctx.agent, :vm_usage, %{samples: []})
    assert pending(view) == :all

    send(view.pid, :reload)
    render(view)
    assert has_element?(view, "#tree-vm-#{late}")
    assert pending(view) == nil
  end

  test "the tick reloads everything", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vms")
    send(view.pid, :tick)
    assert pending(view) == :all
  end
end
