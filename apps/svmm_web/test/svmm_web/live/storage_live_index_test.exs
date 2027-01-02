defmodule SvmmWeb.StorageLive.IndexTest do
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

  defp host_resources(agent, pools) do
    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        networks: [],
        pools: pools
      }
    })
  end

  defp add_vm(agent, uuid, name, disk_path) do
    xml =
      ~s(<domain type="kvm"><name>#{name}</name><devices>) <>
        ~s(<disk type="file" device="disk"><source file="#{disk_path}"/><target dev="vda" bus="virtio"/></disk>) <>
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
        vcpus: 2,
        memory_bytes: 2_147_483_648,
        xml: xml
      }
    })
  end

  describe "Storage live view" do
    test "renders empty state when no storage pools exist", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/storage")
      assert has_element?(view, "#storage-empty")
      assert has_element?(view, "#tab-shared")
      assert has_element?(view, "#tab-local")
    end

    test "renders shared pools and local pools with VM disk usage", %{conn: conn} do
      {:ok, cluster} = Inventory.create_cluster("Lab")
      register("agent-1", "host-1")
      :ok = Inventory.assign_host("host-1", cluster.id)

      nfs_pool = %{
        name: "nfs-store",
        type: "netfs",
        active: true,
        autostart: true,
        persistent: true,
        path: "/mnt/nfs",
        capacity_bytes: 2_000_000_000_000,
        available_bytes: 1_200_000_000_000
      }

      host_resources("agent-1", [nfs_pool])
      add_vm("agent-1", "vm-1", "database-primary", "/mnt/nfs/db.qcow2")

      {:ok, view, _html} = live(conn, ~p"/storage")

      assert has_element?(view, "#shared-pools")
      assert has_element?(view, "#pool-nfs-store")
      assert has_element?(view, "#pool-nfs-store", "nfs-store")
      assert has_element?(view, "#pool-nfs-store", "database-primary")

      # Toggle to Local Pools tab
      view |> element("#tab-local") |> render_click()
      assert has_element?(view, "#local-pools")
    end
  end
end
