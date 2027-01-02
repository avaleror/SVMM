defmodule SvmmWeb.NetworkLive.IndexTest do
  use SvmmWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Inventory

  setup [:register_and_log_in]

  setup do
    clean_inventory_on_exit()
    :ok
  end

  defp register(agent, host) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{
          uuid: host,
          hostname: "host-" <> host,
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

  defp host_resources(agent, networks) do
    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        networks: networks,
        pools: []
      }
    })
  end

  defp add_vm(agent, uuid, name, ifaces) do
    xml =
      ~s(<domain type="kvm"><name>#{name}</name><devices>) <>
        Enum.map_join(ifaces, fn i ->
          ~s(<interface type="#{i.type}"><source #{i.type}="#{i.source}"/><mac address="#{i.mac}"/></interface>)
        end) <> ~s(</devices></domain>)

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
        xml: xml
      }
    })
  end

  defp vm_addresses(agent, uuid, ifaces) do
    Ingress.handle(%Event{
      kind: :vm_addresses,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        vms: [
          %{
            vm_uuid: uuid,
            interfaces: ifaces
          }
        ]
      }
    })
  end

  describe "Networks live view" do
    test "renders empty state when no networks exist", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/networks")
      assert has_element?(view, "#networks-empty")
      assert has_element?(view, "#view-toggle-matrix")
      assert has_element?(view, "#view-toggle-graph")
    end

    test "renders matrix view and toggles to SVG reachability graph", %{conn: conn} do
      {:ok, cluster} = Inventory.create_cluster("Lab")
      register("agent-1", "host-1")
      :ok = Inventory.assign_host("host-1", cluster.id)

      net = %{
        name: "ovirtmgmt",
        active: true,
        autostart: true,
        persistent: true,
        bridge: "br0",
        forward_mode: "bridge",
        address: "10.0.0.1/24"
      }

      host_resources("agent-1", [net])

      add_vm("agent-1", "vm-1", "web-server", [
        %{type: "network", source: "ovirtmgmt", mac: "52:54:00:22:33:44"}
      ])

      vm_addresses("agent-1", "vm-1", [
        %{
          name: "eth0",
          mac: "52:54:00:22:33:44",
          addresses: [%{ip: "10.0.0.50", prefix: 24, family: "ipv4"}]
        }
      ])

      {:ok, view, _html} = live(conn, ~p"/networks")

      # Matrix view is default
      assert has_element?(view, "#network-matrix")
      assert has_element?(view, "#fabric-ovirtmgmt")
      assert has_element?(view, "#vm-vm-1", "web-server")
      assert has_element?(view, "#vm-vm-1", "10.0.0.50")

      # Select VM in Matrix View to highlight reachability
      view |> element("#select-vm-vm-1") |> render_click()
      assert has_element?(view, "#vm-vm-1[data-highlighted='true']")

      # Toggle to Graph view
      view |> element("#view-toggle-graph") |> render_click()
      assert has_element?(view, "#reachability-graph")
      assert has_element?(view, "svg")
    end
  end
end
