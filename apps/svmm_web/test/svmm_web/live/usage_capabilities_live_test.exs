defmodule SvmmWeb.UsageCapabilitiesLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}

  setup [:register_and_log_in]

  setup do
    clean_inventory_on_exit()
    n = System.unique_integer([:positive])
    {:ok, agent: "usage-agent-#{n}", host: "usage-host-#{n}", uuid: "usage-vm-#{n}"}
  end

  defp register(ctx, caps, type \\ :system) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: ctx.agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: type,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{
          uuid: ctx.host,
          hostname: "kvm-#{ctx.host}",
          os: %{},
          cpu_model: "x",
          cpu_count: 8,
          memory_bytes: 16 * 1_073_741_824,
          capabilities: caps
        }
      }
    })
  end

  defp add_vm(ctx, state \\ :running) do
    Ingress.handle(%Event{
      kind: :vm,
      agent_id: ctx.agent,
      received_at: DateTime.utc_now(),
      payload: %{
        change: :added,
        uuid: ctx.uuid,
        name: "vm-one",
        state: state,
        vcpus: 2,
        memory_bytes: 2_147_483_648,
        xml: "<domain/>"
      }
    })
  end

  defp report(ctx, secs, cpu_s, used) do
    t = DateTime.utc_now()

    Ingress.handle(%Event{
      kind: :vm_usage,
      agent_id: ctx.agent,
      received_at: t,
      payload: %{
        samples: [
          %{
            vm_uuid: ctx.uuid,
            observed_at: DateTime.add(t, secs),
            vcpus: 2,
            cpu_time_ns: cpu_s * 1_000_000_000,
            memory_total_bytes: 2_147_483_648,
            memory_used_bytes: used
          }
        ]
      }
    })
  end

  defp report_host(ctx, total_s, idle_s, received_at \\ DateTime.utc_now()) do
    Ingress.handle(%Event{
      kind: :host_usage,
      agent_id: ctx.agent,
      received_at: received_at,
      payload: %{
        observed_at: received_at,
        cpu_total_ns: total_s * 1_000_000_000,
        cpu_idle_ns: idle_s * 1_000_000_000,
        memory_total_bytes: 16 * 1_073_741_824,
        memory_available_bytes: 4 * 1_073_741_824
      }
    })
  end

  describe "host usage" do
    test "the host page shows it and follows it", %{conn: conn} = ctx do
      register(ctx, %{})
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      refute has_element?(view, "#host-usage")

      report_host(ctx, 1000, 900)
      send(view.pid, :reload)
      assert has_element?(view, "#host-usage-memory [data-role=detail]", "12.0 GiB of 16.0 GiB")
      assert has_element?(view, "#host-usage-cpu [data-role=detail]", "waiting")

      report_host(ctx, 1080, 960)
      send(view.pid, :reload)
      assert has_element?(view, "#host-usage-cpu [data-role=detail]", "25.0% of 8 CPUs")
    end

    test "a report of two minutes ago is not shown", %{conn: conn} = ctx do
      register(ctx, %{})
      report_host(ctx, 1000, 900, DateTime.add(DateTime.utc_now(), -120))
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      refute has_element?(view, "#host-usage")
    end
  end

  describe "VM usage" do
    test "the VM page shows memory and CPU bars", %{conn: conn} = ctx do
      register(ctx, %{})
      add_vm(ctx)
      report(ctx, 0, 0, 1_073_741_824)
      report(ctx, 10, 5, 1_073_741_824)

      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
      assert has_element?(view, "#usage-memory [data-role=detail]", "1.0 GiB of 2.0 GiB (50.0%)")
      assert has_element?(view, "#usage-cpu [data-role=detail]", "25.0% of 2 vCPUs")
      assert has_element?(view, "#usage-cpu [role=progressbar][aria-valuenow='25']")
    end

    test "before the second sample, and without a balloon driver, the bars say waiting",
         %{conn: conn} = ctx do
      register(ctx, %{})
      add_vm(ctx)
      report(ctx, 0, 0, nil)

      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
      assert has_element?(view, "#usage-memory [data-role=detail]", "waiting")
      assert has_element?(view, "#usage-cpu [data-role=detail]", "waiting")
    end

    test "a VM that is not running has no usage bars", %{conn: conn} = ctx do
      register(ctx, %{})
      add_vm(ctx, :shutoff)
      {:ok, view, _} = live(conn, ~p"/vms/#{ctx.agent}/#{ctx.uuid}")
      refute has_element?(view, "#vm-usage")
    end

    test "the VM list shows the CPU use", %{conn: conn} = ctx do
      register(ctx, %{})
      add_vm(ctx)
      report(ctx, 0, 0, 1)
      report(ctx, 10, 2, 1)

      {:ok, view, _} = live(conn, ~p"/vms")
      assert has_element?(view, "td[data-role=cpu]", "10.0%")
    end
  end

  describe "capabilities as feature gates" do
    @domain %{
      arch: "x86_64",
      machine: "pc-q35-9.0",
      max_vcpus: 4096,
      uefi: false,
      firmware_values: ["bios"],
      cpu_models: ["a", "b"],
      cpu_host_model: "Skylake",
      disk_bus_types: ["virtio", "sata"],
      spice: false,
      vnc: true,
      tpm: true,
      interface_backends: [],
      disk_snapshot: true,
      external_snapshot: false
    }

    test "the host page lists what guests can use and each gate", %{conn: conn} = ctx do
      register(ctx, %{libvirt_version: "10.10.2", domain: @domain})
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")

      assert has_element?(view, "#guest-arch", "x86_64 / pc-q35-9.0")
      assert has_element?(view, "#guest-buses", "virtio, sata")
      assert has_element?(view, "#gate-tpm[data-answer=yes]")
      assert has_element?(view, "#gate-uefi[data-answer=no]", "not available")
      assert has_element?(view, "#gate-external_snapshots[data-answer=no]")
      assert has_element?(view, "#gate-shared_directories[data-answer=yes]")
      assert has_element?(view, "#gate-pxe[data-answer=yes]")
    end

    test "a host that did not say leaves the gates unknown", %{conn: conn} = ctx do
      register(ctx, %{libvirt_version: "10.10.2"})
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      assert has_element?(view, "#guest-empty", "older agent")
      assert has_element?(view, "#gate-uefi[data-answer=unknown]")
    end

    test "the page says why when the agent gave a reason", %{conn: conn} = ctx do
      register(ctx, %{
        libvirt_version: "10.10.2",
        domain_error: "libvirt could not describe x86_64 guests: no emulator binary"
      })

      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      assert has_element?(view, "#guest-empty", "no emulator binary")
      refute has_element?(view, "#guest-empty", "older agent")
      assert has_element?(view, "#gate-uefi[data-answer=unknown]")
    end

    test "network boot is closed on a session-only host", %{conn: conn} = ctx do
      register(ctx, %{libvirt_version: "10.10.2"}, :session)
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      assert has_element?(view, "#session-only")
      assert has_element?(view, "#gate-pxe[data-answer=no]")
    end

    test "the create form refuses UEFI on a host without firmware", %{conn: conn} = ctx do
      register(ctx, %{domain: @domain})
      {:ok, view, _} = live(conn, ~p"/vms/new")

      # Pick the host: the UEFI option is disabled for it.
      html = view |> form("#create-vm-form", vm: %{"host" => ctx.host}) |> render_change()
      assert html =~ "UEFI (not available on this host)"

      # A client that sends it anyway is refused before anything goes to the agent.
      html =
        render_hook(view, "create", %{
          "vm" => %{
            "name" => "uefi-vm",
            "memory_mib" => "1024",
            "vcpus" => "1",
            "source_path" => "/a.iso",
            "firmware" => "uefi",
            "host" => ctx.host
          }
        })

      assert html =~ "no UEFI firmware"
    end
  end

  describe "create VM from the host page" do
    test "the host page links to the form with the host chosen", %{conn: conn} = ctx do
      register(ctx, %{})
      {:ok, view, _} = live(conn, ~p"/hosts/#{ctx.host}")
      assert has_element?(view, ~s(a#create-vm-link[href="/vms/new?host=#{ctx.host}"]))

      {:ok, form, _} = live(conn, ~p"/vms/new?host=#{ctx.host}")
      assert has_element?(form, ~s(select[name="vm[host]"] option[value="#{ctx.host}"][selected]))
    end

    test "a session-only host gets a warning on the form", %{conn: conn} = ctx do
      register(ctx, %{}, :session)
      {:ok, form, _} = live(conn, ~p"/vms/new?host=#{ctx.host}")
      assert has_element?(form, "#session-only")

      {:ok, plain, _} = live(conn, ~p"/vms/new")
      refute has_element?(plain, "#session-only")
    end

    test "an unknown host in the link leaves the choice on automatic", %{conn: conn} = ctx do
      register(ctx, %{})
      {:ok, form, _} = live(conn, ~p"/vms/new?host=nope")
      assert has_element?(form, ~s(select[name="vm[host]"] option[value=""][selected]))
    end
  end
end
