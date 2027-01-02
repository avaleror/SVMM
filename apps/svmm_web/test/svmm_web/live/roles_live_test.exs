defmodule SvmmWeb.RolesLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Inventory

  defmodule StubTransport do
    @moduledoc false
    @behaviour Svmm.Agents.Transport

    @impl true
    def send_command(agent_id, command) do
      send(Application.fetch_env!(:svmm, :stub_pid), {:sent, agent_id, command})
      :ok
    end

    @impl true
    def connected?(_agent_id), do: true

    @impl true
    def connected_count, do: 1
  end

  setup do
    clean_inventory_on_exit()
    previous = Application.fetch_env(:svmm, :agent_transport)
    Application.put_env(:svmm, :agent_transport, StubTransport)
    Application.put_env(:svmm, :stub_pid, self())

    on_exit(fn ->
      Application.delete_env(:svmm, :stub_pid)

      case previous do
        {:ok, value} -> Application.put_env(:svmm, :agent_transport, value)
        :error -> Application.delete_env(:svmm, :agent_transport)
      end

      for {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, "audit/")),
          do: EKV.delete(:svmm_cluster, key)
    end)

    n = System.unique_integer([:positive])
    {:ok, a} = Inventory.create_cluster("alpha-#{n}")
    {:ok, b} = Inventory.create_cluster("beta-#{n}")
    {:ok, a: a, b: b, vm_a: site(a, "a#{n}"), vm_b: site(b, "b#{n}")}
  end

  defp site(cluster, tag) do
    agent = "agent-#{tag}"
    host = "host-#{tag}"
    uuid = "vm-#{tag}"

    event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: host, hostname: "kvm-#{tag}", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    :ok = Inventory.assign_host(host, cluster.id)

    event(agent, :vm, %{
      change: :added,
      uuid: uuid,
      name: "vm-#{tag}",
      state: :running,
      vcpus: 1,
      memory_bytes: 1024,
      xml: "<domain><name>vm-#{tag}</name><uuid>#{uuid}</uuid></domain>"
    })

    %{agent: agent, uuid: uuid, host: host, name: "vm-#{tag}"}
  end

  defp event(agent, kind, payload) do
    Ingress.handle(%Event{
      kind: kind,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: payload
    })
  end

  defp login(conn, role, clusters), do: log_in_as(conn, [role], clusters).conn

  defp audit_actions do
    for {_k, entry, _vsn} <- EKV.scan(:svmm_cluster, "audit/"), do: {entry.action, entry.outcome}
  end

  describe "a viewer" do
    test "lands on the VMs of their clusters, and only those", %{conn: conn, a: a} = ctx do
      conn = login(conn, "viewer", [a.id])

      assert {:error, {:redirect, %{to: "/vms"}}} = live(conn, ~p"/")

      {:ok, view, _} = live(conn, ~p"/vms")
      assert has_element?(view, "#vm-#{ctx.vm_a.agent}-#{ctx.vm_a.uuid}")
      refute has_element?(view, "#vm-#{ctx.vm_b.agent}-#{ctx.vm_b.uuid}")
      refute has_element?(view, "#nav-hosts")
      refute has_element?(view, "#nav-users")
      refute has_element?(view, "#nav-server")
    end

    test "cannot open pages above their role or VMs of other clusters",
         %{conn: conn, a: a} = ctx do
      conn = login(conn, "viewer", [a.id])

      for path <- ["/hosts", "/clusters", "/server", "/admin/users", "/vms/new"] do
        assert {:error, {:redirect, %{to: "/vms", flash: _}}} = live(conn, path), path
      end

      assert {:error, {:live_redirect, %{to: "/vms"}}} =
               live(conn, ~p"/vms/#{ctx.vm_b.agent}/#{ctx.vm_b.uuid}")

      assert {:ok, _view, _} = live(conn, ~p"/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}")
    end

    test "cannot send a changing event, and the refusal is audited", %{conn: conn, a: a} = ctx do
      conn = login(conn, "viewer", [a.id])
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}")

      render_hook(view, "vm_action", %{"action" => "force_stop"})
      assert has_element?(view, "#flash-error", "role does not allow")
      render_hook(view, "delete_vm", %{})
      refute_receive {:sent, _, _}

      assert {"ui.vm.show.vm_action", :denied} in audit_actions()
    end
  end

  describe "a power user" do
    test "sees and drives only their clusters", %{conn: conn, a: a} = ctx do
      conn = login(conn, "power_user", [a.id])

      {:ok, view, _} = live(conn, ~p"/hosts")
      assert has_element?(view, "#hosts-#{ctx.vm_a.host}") or render(view) =~ "kvm-"
      refute render(view) =~ "kvm-" <> String.replace_prefix(ctx.vm_b.host, "host-", "")

      assert {:error, {:live_redirect, %{to: "/hosts"}}} =
               live(conn, ~p"/hosts/#{ctx.vm_b.host}")

      assert {:ok, _view, _} = live(conn, ~p"/hosts/#{ctx.vm_a.host}")
      assert {:ok, view, _} = live(conn, ~p"/clusters")
      assert render(view) =~ a.name
      refute render(view) =~ ctx.b.name
    end

    test "cannot manage clusters, assign hosts or open the user pages",
         %{conn: conn, a: a} = ctx do
      conn = login(conn, "power_user", [a.id])

      assert {:error, {:redirect, %{to: "/vms"}}} = live(conn, "/admin/users")
      assert {:error, {:redirect, %{to: "/vms"}}} = live(conn, "/server")

      {:ok, view, _} = live(conn, ~p"/clusters")
      render_hook(view, "create", %{"cluster" => %{"name" => "mine"}})
      assert has_element?(view, "#flash-error", "role does not allow")

      {:ok, host, _} = live(conn, ~p"/hosts/#{ctx.vm_a.host}")
      render_hook(host, "assign", %{"cluster_id" => ""})
      assert has_element?(host, "#flash-error", "role does not allow")
      assert Inventory.get_host(ctx.vm_a.host).cluster_id == a.id
    end

    test "power actions are sent and audited", %{conn: conn, a: a} = ctx do
      conn = login(conn, "power_user", [a.id])
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}")
      agent = ctx.vm_a.agent

      render_hook(view, "vm_action", %{"action" => "pause"})
      assert_receive {:sent, ^agent, %{action: :pause_vm}}
      assert {"ui.vm.show.vm_action", :ok} in audit_actions()

      # The event does not name the VM: the page does.
      assert Enum.any?(
               Svmm.Audit.list(action: "ui.vm.show.vm_action"),
               &(&1.target == ctx.vm_a.uuid and &1.outcome == :ok)
             )
    end
  end

  test "an admin sees everything and opens the user page", %{conn: conn} = ctx do
    conn = login(conn, "admin", [])
    {:ok, view, _} = live(conn, ~p"/vms")
    assert has_element?(view, "#vm-#{ctx.vm_a.agent}-#{ctx.vm_a.uuid}")
    assert has_element?(view, "#vm-#{ctx.vm_b.agent}-#{ctx.vm_b.uuid}")
    assert has_element?(view, "#nav-users")
    assert {:ok, _view, _} = live(conn, ~p"/admin/users")
    assert {:ok, _view, _} = live(conn, ~p"/server")
  end

  test "the audit entry of a refused BMC address does not keep its text", %{conn: conn} = ctx do
    %{conn: conn} = log_in_as(conn, ["power_user"], [ctx.a.id])
    {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.vm_a.host}")
    bad = "https://root:s3cret@bmc.example"

    for params <- [%{"address" => bad}, %{"other" => %{"address" => bad}}] do
      render_hook(view, "fencing_save", params)
    end

    entries = Enum.filter(Svmm.Audit.list(), &(&1.target == ctx.vm_a.host))
    assert [%{outcome: :denied}, %{outcome: :denied}] = entries
    assert Enum.all?(entries, &(&1.detail["address"] == "(not valid)"))
  end
end
