defmodule SvmmWeb.InventoryLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Inventory

  setup [:register_and_log_in]

  setup do
    clean_inventory_on_exit()
    :ok
  end

  # Everything goes through Ingress, exactly as events from a real agent do.
  defp register(agent, host, opts \\ []) do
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
          hostname: Keyword.get(opts, :hostname, "kvm-" <> host),
          os: %{name: "linux", version: "Fedora 42", kernel: "6.14"},
          cpu_model: "EPYC",
          cpu_generation: "EPYC-Rome",
          cpu_vendor: "AMD",
          cpu_count: 16,
          memory_bytes: 64 * 1_073_741_824,
          nics: [%{name: "eno1", mac: "aa:bb:cc", link_up: true, addresses: ["10.0.0.2/24"]}],
          capabilities: Keyword.get(opts, :capabilities, %{})
        }
      }
    })
  end

  # `:at` is when the agent sent the event; a VM event counts as contact with the agent.
  defp vm(agent, uuid, attrs \\ %{}, at \\ DateTime.utc_now()) do
    Ingress.handle(%Event{
      kind: :vm,
      agent_id: agent,
      received_at: at,
      payload:
        Map.merge(
          %{
            change: :added,
            uuid: uuid,
            name: "vm-" <> uuid,
            state: :running,
            vcpus: 2,
            memory_bytes: 2_147_483_648,
            xml: ~s(<domain type="kvm"><name>vm-#{uuid}</name></domain>)
          },
          attrs
        )
    })
  end

  describe "server page" do
    test "shows nodes, counts and health", %{conn: conn} do
      register("a1", "h1")
      {:ok, view, html} = live(conn, ~p"/server")

      assert html =~ "SVMM nodes"
      assert has_element?(view, "#nodes tr", "(this node)")
      assert has_element?(view, "#stat-primaries")
      assert has_element?(view, "#stat-replicas")
      assert has_element?(view, "#health", "EKV store")
      assert has_element?(view, "#inventory", "1 alive / 1")
      assert has_element?(view, "#nav-server[aria-current=page]")
    end
  end

  describe "overview page" do
    test "counts what exists and says when all is well", %{conn: conn} do
      register("a1", "h1")
      {:ok, view, _} = live(conn, ~p"/")

      assert has_element?(view, "#stat-hosts", "1 alive")
      assert has_element?(view, "#attention-none")
      assert has_element?(view, "#nav-overview[aria-current=page]")
      refute has_element?(view, "#nav-server[aria-current=page]")
      assert has_element?(view, "#nav-server")
    end

    test "lists a host seen through a session connection only", %{conn: conn} do
      register("a1", "h1", type: :session, user: "alice")
      {:ok, view, _} = live(conn, ~p"/")

      assert has_element?(view, "#attention-limited-h1", "session connection")
      refute has_element?(view, "#attention-none")
    end
  end

  describe "clusters" do
    test "create, reject duplicates, rename and delete", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/clusters")
      assert has_element?(view, "#cluster-unassigned")

      view |> form("#cluster-form", cluster: %{name: "Prod"}) |> render_submit()
      assert has_element?(view, "#clusters", "Prod")

      view |> form("#cluster-form", cluster: %{name: "prod"}) |> render_submit()
      assert render(view) =~ "already exists"

      view |> form("#cluster-form", cluster: %{name: " "}) |> render_submit()
      assert render(view) =~ "cannot be empty"

      [c] = Inventory.list_clusters()
      view |> element("button[phx-click=edit]") |> render_click()
      view |> form("#clusters form", name: "Production") |> render_submit()
      assert has_element?(view, "#cluster-#{c.id}", "Production")

      view |> element("button[phx-click=delete]") |> render_click()
      refute has_element?(view, "#cluster-#{c.id}")
    end

    test "cancel edit and refuse to delete a cluster with hosts", %{conn: conn} do
      {:ok, c} = Inventory.create_cluster("Lab")
      register("a1", "h1")
      :ok = Inventory.assign_host("h1", c.id)
      {:ok, view, _} = live(conn, ~p"/clusters")

      assert has_element?(view, "#cluster-#{c.id} button[disabled]", "Delete")
      render_click(view, "delete", %{"id" => c.id})
      assert render(view) =~ "Only empty clusters"
      assert Inventory.get_cluster(c.id)

      view |> element("button[phx-click=edit]") |> render_click()
      view |> element("button[phx-click=cancel_edit]") |> render_click()
      refute has_element?(view, "#clusters form")
    end

    test "deleting a cluster that vanished shows an error", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/clusters")
      render_click(view, "delete", %{"id" => "gone"})
      assert render(view) =~ "no longer exists"
    end
  end

  describe "hosts" do
    test "empty state", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/hosts")
      assert has_element?(view, "#hosts-empty")
    end

    test "lists hosts with state, connections and counts", %{conn: conn} do
      register("a1", "h1", hostname: "alpha")
      register("a2", "h1", type: :session, user: "alice", hostname: "alpha")
      vm("a1", "v1")
      register("a3", "h2", hostname: "beta", now: DateTime.add(DateTime.utc_now(), -3600))

      {:ok, view, _} = live(conn, ~p"/hosts")
      assert has_element?(view, "#host-h1", "alpha")
      assert has_element?(view, "#host-h1", "system")
      assert has_element?(view, "#host-h1", "session")
      assert has_element?(view, "#host-h1 [data-alive=true]")
      assert has_element?(view, "#host-h2 [data-alive=false]")
      assert has_element?(view, "#host-h1 td:nth-child(8)", "1")
    end

    test "an agent without libvirt shows under agents without a host", %{conn: conn} do
      Ingress.handle(%Event{
        kind: :registration,
        agent_id: "svma-nolibvirt",
        received_at: DateTime.utc_now(),
        payload: %{
          host: nil,
          connection_type: :unknown,
          libvirt_status: :unavailable,
          libvirt_error: "no socket",
          agent_version: "0.2.0"
        }
      })

      {:ok, view, _} = live(conn, ~p"/hosts")
      html = render(view)
      assert has_element?(view, "#hostless-svma-nolibvirt")
      assert html =~ "no socket"

      {:ok, server, _} = live(conn, ~p"/server")
      assert render(server) =~ "1 without libvirt"
    end

    test "keeps the VMs of a session that ended because the system agent came", %{conn: conn} do
      register("a1", "h1", type: :session, user: "alice")
      vm("a1", "v1")
      register("a2", "h1")
      Svmm.Agents.Registry.mark_offline("a1", :disconnected)

      {:ok, view, _} = live(conn, ~p"/hosts/h1")
      assert has_element?(view, "#vm-a1-v1", "in the session of alice, not managed")
      assert has_element?(view, "#vm-a1-v1", "unknown (session closed)")
      refute has_element?(view, "#vm-a1-v1-start")
      assert has_element?(view, "#conn-a1", "this host has a system agent")
      refute has_element?(view, "#conn-a2", "this host has a system agent")

      {:ok, vm_page, _} = live(conn, ~p"/vms/a1/v1")
      assert render(vm_page) =~ "The session of alice is closed"
      refute render(vm_page) =~ "The host is offline"

      # Without the system agent it is an agent that is away, like any other.
      Svmm.Agents.Registry.mark_offline("a2", :disconnected)
      {:ok, view, _} = live(conn, ~p"/hosts/h1")
      refute has_element?(view, "#vm-a1-v1", "not managed")
    end

    test "flags a session-only host as limited visibility", %{conn: conn} do
      register("a1", "h1", type: :session, user: "alice")
      {:ok, view, _} = live(conn, ~p"/hosts")
      assert has_element?(view, "#host-h1", "limited visibility")
    end

    test "filters by state, cluster and search", %{conn: conn} do
      {:ok, c} = Inventory.create_cluster("Lab")
      register("a1", "h1", hostname: "alpha")
      register("a2", "h2", hostname: "beta", now: DateTime.add(DateTime.utc_now(), -3600))
      :ok = Inventory.assign_host("h1", c.id)

      {:ok, view, _} = live(conn, ~p"/hosts?state=offline")
      refute has_element?(view, "#host-h1")
      assert has_element?(view, "#host-h2")

      {:ok, view, _} = live(conn, ~p"/hosts?cluster=#{c.id}")
      assert has_element?(view, "#host-h1")
      refute has_element?(view, "#host-h2")

      {:ok, view, _} = live(conn, ~p"/hosts?cluster=unassigned")
      assert has_element?(view, "#host-h2")

      {:ok, view, _} = live(conn, ~p"/hosts?q=BET")
      assert has_element?(view, "#host-h2")
      refute has_element?(view, "#host-h1")

      {:ok, view, _} = live(conn, ~p"/hosts?q=zzz")
      assert has_element?(view, "#hosts-no-match")
    end

    test "the filter form patches the URL", %{conn: conn} do
      register("a1", "h1")
      {:ok, view, _} = live(conn, ~p"/hosts")
      view |> form("#host-filters", filters: %{state: "alive"}) |> render_change()
      assert_patch(view, ~p"/hosts?#{%{state: "alive"}}")
    end

    test "detail shows hardware, connections, nics and VMs, and assigns a cluster", %{conn: conn} do
      {:ok, c} = Inventory.create_cluster("Lab")
      register("a1", "h1", hostname: "alpha")
      vm("a1", "v1")

      {:ok, view, _} = live(conn, ~p"/hosts/h1")
      assert has_element?(view, "#hardware", "Fedora 42")
      assert has_element?(view, "#hardware", "16 CPUs")
      assert has_element?(view, "#hw-cpu-generation", "EPYC-Rome")
      assert has_element?(view, "#hw-cpu-vendor", "AMD")
      assert has_element?(view, "#hardware", "64.0 GiB")
      assert has_element?(view, "#conn-a1", "system")
      assert has_element?(view, "#nic-eno1", "10.0.0.2/24")
      assert has_element?(view, "#host-vms", "vm-v1")

      view |> form("#assign-form", cluster_id: c.id) |> render_change()
      assert Inventory.get_host("h1").cluster_id == c.id

      view |> form("#assign-form", cluster_id: "") |> render_change()
      assert Inventory.get_host("h1").cluster_id == nil
    end

    test "detail of an unknown host redirects", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/hosts"}}} = live(conn, ~p"/hosts/missing")
    end

    test "a deleted cluster id cannot be assigned", %{conn: conn} do
      register("a1", "h1")
      {:ok, view, _} = live(conn, ~p"/hosts/h1")
      render_click(view, "assign", %{"cluster_id" => "gone"})
      assert render(view) =~ "Could not assign"
    end
  end

  describe "vms" do
    test "empty state", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/vms")
      assert has_element?(view, "#vms-empty")
    end

    test "lists VMs with host, cluster and state counts", %{conn: conn} do
      {:ok, c} = Inventory.create_cluster("Lab")
      register("a1", "h1", hostname: "alpha")
      :ok = Inventory.assign_host("h1", c.id)
      vm("a1", "v1")
      vm("a1", "v2", %{state: :shutoff})

      {:ok, view, _} = live(conn, ~p"/vms")
      assert has_element?(view, "#vm-a1-v1", "alpha")
      assert has_element?(view, "#vm-a1-v1", "Lab")
      assert has_element?(view, "#vm-a1-v2", "shutoff")
      assert has_element?(view, "#vm-state-counts", "running")
      assert has_element?(view, "#vm-state-counts", "shutoff")
    end

    test "offline host: state is unknown", %{conn: conn} do
      long_ago = DateTime.add(DateTime.utc_now(), -3600)
      register("a1", "h1", now: long_ago)
      vm("a1", "v1", %{}, long_ago)
      {:ok, view, _} = live(conn, ~p"/vms")
      assert has_element?(view, "#vm-a1-v1", "unknown (host offline)")
    end

    test "filters and sorting", %{conn: conn} do
      register("a1", "h1", hostname: "alpha")
      register("a2", "h2", hostname: "beta")
      vm("a1", "v1", %{name: "zeta", vcpus: 8})
      vm("a2", "v2", %{name: "alpha-vm", vcpus: 1, state: :paused})

      {:ok, view, _} = live(conn, ~p"/vms?host=h1")
      assert has_element?(view, "#vm-a1-v1")
      refute has_element?(view, "#vm-a2-v2")

      {:ok, view, _} = live(conn, ~p"/vms?state=paused")
      assert has_element?(view, "#vm-a2-v2")
      refute has_element?(view, "#vm-a1-v1")

      {:ok, view, _} = live(conn, ~p"/vms?q=zeta")
      assert has_element?(view, "#vm-a1-v1")

      {:ok, view, _} = live(conn, ~p"/vms?cluster=unassigned")
      assert has_element?(view, "#vm-a1-v1")

      {:ok, view, _} = live(conn, ~p"/vms?q=nothing")
      assert has_element?(view, "#vms-no-match")

      {:ok, view, _} = live(conn, ~p"/vms?sort=vcpus&dir=desc")
      html = render(view)
      assert :binary.match(html, "zeta") < :binary.match(html, "alpha-vm")

      {:ok, view, _} = live(conn, ~p"/vms?sort=vcpus&dir=asc")
      html = render(view)
      assert :binary.match(html, "alpha-vm") < :binary.match(html, "zeta")

      view |> element("th button[phx-value-col=name]") |> render_click()
      assert_patch(view, ~p"/vms?#{%{sort: "name", dir: "asc"}}")
      view |> form("#vm-filters", filters: %{state: "paused"}) |> render_change()
      assert_patch(view)
    end

    test "invalid sort params fall back to the default", %{conn: conn} do
      register("a1", "h1")
      vm("a1", "v1")
      {:ok, view, _} = live(conn, ~p"/vms?sort=evil&dir=sideways")
      assert has_element?(view, "#vm-a1-v1")
    end

    test "every sortable column works", %{conn: conn} do
      register("a1", "h1")
      vm("a1", "v1")

      for col <- ~w(name state host cluster vcpus memory) do
        {:ok, view, _} = live(conn, ~p"/vms?sort=#{col}&dir=asc")
        assert has_element?(view, "#vm-a1-v1")
      end
    end

    test "detail shows the highlighted raw XML", %{conn: conn} do
      register("a1", "h1", hostname: "alpha")

      vm("a1", "v1", %{
        xml: ~s[<domain type="kvm"><name>x</name><script>alert(1)</script></domain>]
      })

      {:ok, summary, _} = live(conn, ~p"/vms/a1/v1")
      assert has_element?(summary, "#vm-summary", "alpha")

      {:ok, view, _} = live(conn, ~p"/vms/a1/v1?tab=advanced")
      assert has_element?(view, "#vm-xml .text-success", "kvm")
      assert has_element?(view, "#copy-xml")
      assert has_element?(view, "#xml-updated")
      refute render(view) =~ "<script>alert"
    end

    test "host page shows the reported capabilities", %{conn: conn} do
      register("a1", "h1",
        capabilities: %{
          libvirt_version: "10.10.2",
          hypervisor_type: "QEMU",
          hypervisor_version: "9.1.0",
          hardware_virtualization: true,
          max_vcpus: 512,
          guest_architectures: ["aarch64", "x86_64"],
          available_tools: ["qemu-img", "swtpm"],
          tuned_profile: "sap-hana"
        }
      )

      {:ok, view, _} = live(conn, ~p"/hosts/h1")
      assert has_element?(view, "#cap-hypervisor", "QEMU 9.1.0")
      assert has_element?(view, "#cap-libvirt", "10.10.2")
      assert has_element?(view, "#cap-hardware-virt .text-success")
      assert has_element?(view, "#cap-max-vcpus", "512")
      assert has_element?(view, "#cap-archs", "aarch64, x86_64")
      assert has_element?(view, "#cap-tools", "qemu-img, swtpm")
      assert has_element?(view, "#cap-tuned", "sap-hana")
    end

    test "host page says whether vhostmd can serve SAP VMs", %{conn: conn} do
      register("a1", "h1",
        capabilities: %{
          vhostmd: %{
            installed: true,
            active: true,
            virtio_transport: false,
            channel_path: "/run/x",
            libvirt_channel_dir: "/run/x"
          }
        }
      )

      register("a2", "h2",
        capabilities: %{
          vhostmd: %{
            installed: true,
            active: true,
            virtio_transport: true,
            channel_path: "/var/run/x",
            libvirt_channel_dir: "/run/x"
          }
        }
      )

      register("a3", "h3", capabilities: %{libvirt_version: "10.10.2"})

      {:ok, view, _} = live(conn, ~p"/hosts/h1")
      assert has_element?(view, "#cap-vhostmd", "virtio transport")
      {:ok, view, _} = live(conn, ~p"/hosts/h2")
      assert has_element?(view, "#cap-vhostmd", "ready")
      {:ok, view, _} = live(conn, ~p"/hosts/h3")
      assert has_element?(view, "#cap-vhostmd", "unknown")
    end

    test "host page shows disk and shared directory capabilities", %{conn: conn} do
      register("a1", "h1",
        capabilities: %{
          libvirt_version: "10.10.2",
          available_tools: ["virtiofsd"],
          image_formats: ["raw", "qcow2"],
          domain: %{
            arch: "x86_64",
            machine: "q35",
            max_vcpus: 255,
            uefi: true,
            firmware_values: [],
            cpu_models: [],
            cpu_host_model: "",
            disk_bus_types: ["virtio"],
            disk_devices: ["disk", "cdrom", "lun"],
            disk_models: ["virtio"],
            filesystem: true,
            filesystem_drivers: ["path", "virtiofs"],
            memory_backing_sources: ["memfd"]
          }
        }
      )

      {:ok, view, _} = live(conn, ~p"/hosts/h1")
      assert has_element?(view, "#guest-disk-devices", "disk, cdrom, lun")
      assert has_element?(view, "#guest-disk-models", "virtio")
      assert has_element?(view, "#guest-shared-dirs", "path, virtiofs")
      refute has_element?(view, "#guest-shared-dirs", "not found")
      assert has_element?(view, "#cap-image-formats", "raw, qcow2")
      assert has_element?(view, "#gate-shared_directories[data-answer=yes]")
    end

    test "host page says when virtiofsd is missing or sharing is unsupported", %{conn: conn} do
      domain = %{
        arch: "x86_64",
        machine: "q35",
        max_vcpus: 1,
        uefi: true,
        firmware_values: [],
        cpu_models: [],
        cpu_host_model: "",
        disk_bus_types: ["virtio"],
        filesystem: true,
        filesystem_drivers: ["virtiofs"]
      }

      register("a1", "h1",
        capabilities: %{libvirt_version: "10.10.2", available_tools: [], domain: domain}
      )

      {:ok, view, _} = live(conn, ~p"/hosts/h1")
      assert has_element?(view, "#guest-shared-dirs", "virtiofsd not found")
      assert has_element?(view, "#gate-shared_directories[data-answer=no]")

      register("a2", "h2",
        capabilities: %{libvirt_version: "10.10.2", domain: %{domain | filesystem: false}}
      )

      {:ok, view, _} = live(conn, ~p"/hosts/h2")
      assert has_element?(view, "#guest-shared-dirs", "not supported")
    end

    test "host page warns when hardware virtualization is missing", %{conn: conn} do
      register("a1", "h1", capabilities: %{hardware_virtualization: false, available_tools: []})

      {:ok, view, _} = live(conn, ~p"/hosts/h1")
      assert has_element?(view, "#cap-hardware-virt .text-warning")
      assert has_element?(view, "#cap-tools", "none")
      assert has_element?(view, "#cap-libvirt", "unknown")
    end

    test "host page says so when an older agent reported no capabilities", %{conn: conn} do
      register("a1", "h1")
      {:ok, view, _} = live(conn, ~p"/hosts/h1")
      assert has_element?(view, "#capabilities-empty")
      refute has_element?(view, "#capabilities")
    end

    test "detail of an offline VM keeps the XML", %{conn: conn} do
      long_ago = DateTime.add(DateTime.utc_now(), -3600)
      register("a1", "h1", now: long_ago)
      vm("a1", "v1", %{}, long_ago)
      {:ok, view, html} = live(conn, ~p"/vms/a1/v1?tab=advanced")
      assert html =~ "unknown (host offline)"
      assert has_element?(view, "#vm-xml", "domain")
    end

    test "detail of an unknown VM redirects", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/vms"}}} = live(conn, ~p"/vms/a/none")
    end

    test "a VM removed while the page is open is still shown, with a notice", %{conn: conn} do
      register("a1", "h1")
      vm("a1", "v1")
      {:ok, view, _} = live(conn, ~p"/vms/a1/v1")

      vm("a1", "v1", %{change: :removed})
      assert render_async_until(view, "#vm-removed")
      assert has_element?(view, "#vm-summary")
    end

    test "VM without XML says so", %{conn: conn} do
      register("a1", "h1")
      vm("a1", "v1", %{xml: ""})
      {:ok, _view, html} = live(conn, ~p"/vms/a1/v1?tab=advanced")
      assert html =~ "did not report any XML"
    end
  end

  describe "live updates" do
    test "a new host and VM appear without reloading", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/hosts")
      assert has_element?(view, "#hosts-empty")

      register("a1", "h1", hostname: "alpha")
      vm("a1", "v1")

      Phoenix.PubSub.broadcast(Svmm.PubSub, "agents", %Svmm.Agents.Event{
        kind: :heartbeat,
        agent_id: "a1"
      })

      assert render_async_until(view, "#host-h1")
    end

    test "the tick re-evaluates liveness", %{conn: conn} do
      register("a1", "h1")
      {:ok, view, _} = live(conn, ~p"/hosts")
      assert has_element?(view, "#host-h1 [data-alive=true]")

      send(view.pid, :tick)
      assert render_async_until(view, "#host-h1 [data-alive=true]")
    end
  end

  defp render_async_until(view, selector, tries \\ 20) do
    cond do
      has_element?(view, selector) -> true
      tries == 0 -> false
      true -> Process.sleep(50) && render_async_until(view, selector, tries - 1)
    end
  end
end
