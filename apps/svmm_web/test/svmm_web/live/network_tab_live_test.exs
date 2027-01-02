defmodule SvmmWeb.NetworkTabLiveTest do
  @moduledoc """
  The Networks tab: the virtual networks of every host with their controls, and a reachability
  graph that says which addresses the hosts are reached on and whether a network really spans them.
  """
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}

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

  setup [:register_and_log_in]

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
    end)

    :ok
  end

  defp host(agent, uuid, hostname, ip, networks) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{uuid: uuid, hostname: hostname, os: %{}, cpu_model: "x", cpu_count: 8}
      }
    })

    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        networks: networks,
        pools: [],
        interfaces: [
          %{name: "enp1s0", kind: "physical", link_up: true, addresses: [ip, "fe80::1/64"]}
        ],
        default_route: %{
          present: true,
          gateway: "10.144.72.1",
          interface: "enp1s0",
          gateway_resolved: true
        }
      }
    })
  end

  defp net(name, extra \\ %{}) do
    Map.merge(
      %{
        name: name,
        uuid: "u-" <> name,
        active: false,
        persistent: true,
        autostart: false,
        bridge: "virbr0",
        forward_mode: "nat",
        address: "192.168.122.1/24",
        dhcp: true
      },
      extra
    )
  end

  defp two_hosts(extra \\ %{}) do
    host("agent-a", "host-a", "svmma", "10.144.74.75/22", [net("default", extra)])
    host("agent-b", "host-b", "svmmb", "10.144.74.72/22", [net("default", extra)])
  end

  defp add_vm(agent, uuid, name, mac) do
    xml =
      ~s(<domain type="kvm"><name>#{name}</name><devices>) <>
        ~s(<interface type="network"><source network="default"/><mac address="#{mac}"/></interface>) <>
        ~s(</devices></domain>)

    Ingress.handle(%Event{
      kind: :vm,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :added,
        uuid: uuid,
        name: name,
        state: :running,
        vcpus: 1,
        memory_bytes: 1024,
        xml: xml
      }
    })
  end

  describe "Trace Reachability" do
    test "a VM does not reach the VMs of other hosts in a private (NAT) network", %{conn: conn} do
      two_hosts(%{active: true})
      add_vm("agent-a", "vm-a1", "on-a-1", "52:54:00:00:0a:01")
      add_vm("agent-a", "vm-a2", "on-a-2", "52:54:00:00:0a:02")
      add_vm("agent-b", "vm-b1", "on-b-1", "52:54:00:00:0b:01")

      {:ok, view, _} = live(conn, ~p"/networks")
      render_hook(view, "select_vm", %{"uuid" => "vm-a1"})

      # The VM of the same host shares the network; the one on the other host has its own copy.
      assert has_element?(view, "#vm-vm-a2[data-highlighted=true]")
      refute has_element?(view, "#vm-vm-b1[data-highlighted=true]")
    end

    test "in a network that reaches the physical network VMs of other hosts are reachable",
         %{conn: conn} do
      two_hosts(%{active: true, forward_mode: "bridge", bridge: "br0"})
      add_vm("agent-a", "vm-a1", "on-a-1", "52:54:00:00:0a:01")
      add_vm("agent-b", "vm-b1", "on-b-1", "52:54:00:00:0b:01")

      {:ok, view, _} = live(conn, ~p"/networks")
      render_hook(view, "select_vm", %{"uuid" => "vm-a1"})
      assert has_element?(view, "#vm-vm-b1[data-highlighted=true]")
    end
  end

  describe "the virtual networks view" do
    test "lists the networks of every host and says whether autostart is on", %{conn: conn} do
      host("agent-a", "host-a", "svmma", "10.144.74.75/22", [net("default")])
      host("agent-b", "host-b", "svmmb", "10.144.74.72/22", [net("default", %{autostart: true})])

      {:ok, view, _} = live(conn, ~p"/networks")
      view |> element("#view-toggle-networks") |> render_click()

      assert has_element?(view, "#vnet-host-host-a", "10.144.74.75/22")
      assert has_element?(view, "#vnet-host-host-b", "10.144.74.72/22")
      assert has_element?(view, "#vnet-agent-a-default-autostart-state", "Off")
      assert has_element?(view, "#vnet-agent-a-default-autostart", "Enable autostart")
      assert has_element?(view, "#vnet-agent-b-default-autostart-state", "On")
      assert has_element?(view, "#vnet-agent-b-default-autostart", "Disable autostart")
    end

    test "enabling the default network starts it and sets autostart on the chosen host",
         %{conn: conn} do
      two_hosts()
      {:ok, view, _} = live(conn, ~p"/networks")
      view |> element("#view-toggle-networks") |> render_click()

      view |> element("#vnet-agent-b-default-start") |> render_click()

      assert_receive {:sent, "agent-b",
                      %{action: :network_action, params: %{name: "default", op: :start}}}

      view |> element("#vnet-agent-b-default-autostart") |> render_click()

      assert_receive {:sent, "agent-b",
                      %{action: :network_action, params: %{name: "default", op: :autostart_on}}}

      refute_received {:sent, "agent-a", _}
    end

    test "a network is created on the host chosen in the form", %{conn: conn} do
      two_hosts()
      {:ok, view, _} = live(conn, ~p"/networks")
      view |> element("#view-toggle-networks") |> render_click()

      view
      |> form("#network-create-form", %{
        "network" => %{
          "agent" => "agent-a",
          "name" => "lab",
          "mode" => "isolated",
          "address" => "10.9.0.1/24",
          "dhcp" => "true",
          "autostart" => "true",
          "start" => "true"
        }
      })
      |> render_submit()

      assert_receive {:sent, "agent-a", %{action: :create_network, params: params}}
      assert %{name: "lab", mode: :isolated, autostart: true, start: true} = params
      refute_received {:sent, "agent-b", _}
    end

    test "the host list of the form names the connection, not only the host", %{conn: conn} do
      two_hosts()
      {:ok, view, _} = live(conn, ~p"/networks")
      view |> element("#view-toggle-networks") |> render_click()

      assert has_element?(view, "#network-create-form option[value=agent-a]", "(agent-a)")
      assert has_element?(view, "#network-create-form option[value=agent-b]", "(agent-b)")
    end

    test "a host that is not an option in the form cannot be addressed", %{conn: conn} do
      two_hosts()
      {:ok, view, _} = live(conn, ~p"/networks")
      view |> element("#view-toggle-networks") |> render_click()

      render_hook(view, "create_network", %{
        "network" => %{"agent" => "nobody", "name" => "x", "mode" => "nat"}
      })

      render_hook(view, "network", %{"agent" => "nobody", "name" => "default", "op" => "start"})

      refute_received {:sent, "nobody", _}
      assert render(view) =~ "That network action is not available."
    end
  end

  describe "the reachability check between two ends" do
    test "says that VMs on the NAT network of two hosts should not reach each other",
         %{conn: conn} do
      two_hosts(%{active: true})
      add_vm("agent-a", "vm-a1", "on-a-1", "52:54:00:00:0a:01")
      add_vm("agent-b", "vm-b1", "on-b-1", "52:54:00:00:0b:01")
      {:ok, view, _} = live(conn, ~p"/networks")

      view
      |> form("#reach-form", reach: %{a: "vm:vm-a1", b: "vm:vm-b1"})
      |> render_change()

      assert has_element?(view, "#reach-result[data-verdict=no]", "should not work")
      assert has_element?(view, "#reach-result", "own default network")
    end

    test "says that two hosts in one subnet should reach each other", %{conn: conn} do
      two_hosts(%{active: true})
      {:ok, view, _} = live(conn, ~p"/networks")

      view
      |> form("#reach-form", reach: %{a: "host:host-a", b: "host:host-b"})
      |> render_change()

      assert has_element?(view, "#reach-result[data-verdict=yes]", "should work")
    end

    test "shows nothing until both ends are chosen", %{conn: conn} do
      two_hosts(%{active: true})
      {:ok, view, _} = live(conn, ~p"/networks")

      view
      |> form("#reach-form", reach: %{a: "host:host-a", b: ""})
      |> render_change()

      refute has_element?(view, "#reach-result")
    end
  end

  describe "the way out" do
    test "each network says whether the internet is reachable, by its mode", %{conn: conn} do
      host("agent-a", "host-a", "svmma", "10.144.74.75/22", [
        net("default", %{forward_mode: "nat", active: true}),
        net("lonely", %{forward_mode: "", active: true, bridge: "virbr9"})
      ])

      {:ok, view, _} = live(conn, ~p"/networks")

      assert has_element?(view, "#outbound-default-host-a[data-verdict=yes]", "NAT")
      assert has_element?(view, "#outbound-default-host-a[data-verdict=yes]", "10.144.72.1")
      assert has_element?(view, "#outbound-lonely-host-a[data-verdict=no]", "Isolated")

      view |> element("#view-toggle-graph") |> render_click()
      assert has_element?(view, "#graph-outbound-lonely-host-a[data-verdict=no]", "no way out")
    end

    test "the check can ask about the internet", %{conn: conn} do
      host("agent-a", "host-a", "svmma", "10.144.74.75/22", [
        net("default", %{forward_mode: "nat", active: true})
      ])

      {:ok, view, _} = live(conn, ~p"/networks")

      view
      |> form("#reach-form", reach: %{a: "host:host-a", b: "internet:"})
      |> render_change()

      assert has_element?(view, "#reach-result[data-verdict=yes]", "next hop")
      assert has_element?(view, "#reach-result", "beyond it is not tested")
    end
  end

  describe "the reachability graph" do
    test "a NAT network of two hosts is two fabrics, one on each host", %{conn: conn} do
      two_hosts()
      {:ok, view, _} = live(conn, ~p"/networks")

      assert has_element?(view, "#fabric-default-host-a", "on")
      assert has_element?(view, "#fabric-default-host-b")
      refute has_element?(view, "#fabric-default")
      assert has_element?(view, "#local-copies-default-host-a")
      assert has_element?(view, "#local-copies-default-host-b")

      view |> element("#view-toggle-graph") |> render_click()

      assert has_element?(view, "#graph-fabric-default-host-a")
      assert has_element?(view, "#graph-fabric-default-host-b")
      assert has_element?(view, "#graph-host-default-host-a-host-a", "10.144.74.75/22")
      assert has_element?(view, "#graph-host-default-host-a-host-a", "192.168.122.1/24")
      assert has_element?(view, "#graph-host-default-host-b-host-b", "10.144.74.72/22")
      assert has_element?(view, "#graph-local-default-host-a", "Private to")
      refute has_element?(view, "#graph-host-default-host-a-host-b")
    end

    test "a bridge network is shown as spanning the hosts", %{conn: conn} do
      extra = %{forward_mode: "bridge", bridge: "br0", address: "10.144.74.1/22", active: true}
      two_hosts(extra)
      {:ok, view, _} = live(conn, ~p"/networks")

      refute has_element?(view, "#local-copies-default")

      view |> element("#view-toggle-graph") |> render_click()

      assert has_element?(view, "#spans-default")
      refute has_element?(view, "#graph-local-default")
    end
  end
end
