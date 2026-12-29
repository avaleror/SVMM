defmodule SvmmWeb.SecurityAboutLiveTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Audit

  setup do
    clean_inventory_on_exit()

    on_exit(fn ->
      for {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, "audit/")),
          do: EKV.delete(:svmm_cluster, key)
    end)

    :ok
  end

  defp register(agent, host, type \\ :system) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: type,
        user: if(type == :session, do: "alice", else: ""),
        agent_version: "0.8.0",
        host: %{
          uuid: host,
          hostname: "kvm-" <> host,
          os: %{name: "linux", version: "x", kernel: "6"},
          cpu_model: "EPYC",
          cpu_generation: "EPYC-Rome",
          cpu_vendor: "AMD",
          cpu_count: 4,
          memory_bytes: 1_073_741_824,
          nics: [],
          capabilities: %{}
        }
      }
    })
  end

  describe "security log" do
    setup [:register_and_log_in]

    test "lists an agent that changed its host and lets an administrator allow it", %{conn: conn} do
      register("sec-a1", "sec-h1")
      register("sec-a1", "sec-h2")

      {:ok, view, _} = live(conn, ~p"/admin/security")
      assert has_element?(view, "#refused-sec-a1", "sec-h2")
      refute has_element?(view, "#refused-empty")

      view |> element("#allow-sec-a1") |> render_click()

      assert has_element?(view, "#refused-empty")

      assert [%{action: "agent.host_allowed", target: "sec-h2"} | _] =
               Audit.list(action: "agent.")
    end

    test "shows another machine with the id of a connected agent, without a way to allow it",
         %{conn: conn} do
      register("sec-c1", "sec-h5")
      {:ok, view, _} = live(conn, ~p"/admin/security")
      refute has_element?(view, "#copied-agents")

      Ingress.copy_refused("sec-c1", %{host: %{uuid: "sec-h6"}}, agent: :connected)
      view |> element("#refresh-log") |> render_click()
      assert has_element?(view, "#copy-sec-c1", "sec-h6")
      assert has_element?(view, "#refused-empty")
      refute has_element?(view, "#allow-sec-c1")

      register("sec-c1", "sec-h5")
      view |> element("#refresh-log") |> render_click()
      refute has_element?(view, "#copied-agents")
    end

    test "says when an agent connects to its host as another one does, and can allow it",
         %{conn: conn} do
      register("sec-b1", "sec-h3")
      register("sec-b2", "sec-h3", :session)
      register("sec-b2", "sec-h3")

      {:ok, view, _} = live(conn, ~p"/admin/security")

      assert has_element?(
               view,
               "#refused-sec-b2",
               "connects to its host sec-h3 as the system agent, and so does another agent"
             )

      view |> element("#allow-sec-b2") |> render_click()
      register("sec-b2", "sec-h3")
      refute Svmm.Topology.refused?("sec-b2")
    end

    test "shows the audit entries and filters them", %{conn: conn} do
      Audit.record(%{
        actor: "bob",
        via: :none,
        action: "vm.delete",
        target: "x",
        outcome: :denied
      })

      Audit.record(%{
        actor: "eve",
        via: :none,
        action: "agent.host_claim_refused",
        target: "h",
        outcome: :denied
      })

      {:ok, view, _} = live(conn, ~p"/admin/security")
      assert render(view) =~ "agent.host_claim_refused"
      refute render(view) =~ "vm.delete"

      view |> element("#filter-denied") |> render_click()
      assert render(view) =~ "vm.delete"
    end

    test "is in the account menu", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/admin/security")
      assert has_element?(view, "#account-menu #nav-security[aria-current=page]")
      assert has_element?(view, "#account-menu #nav-users")
      assert has_element?(view, "#account-menu #nav-password")
      assert has_element?(view, "#account-menu #logout")
    end
  end

  test "a viewer cannot open the security log but sees About", %{conn: conn} do
    %{conn: conn} = log_in_as(conn, ["viewer"], [])
    assert {:error, {:redirect, _}} = live(conn, ~p"/admin/security")

    {:ok, view, _} = live(conn, ~p"/about")
    assert has_element?(view, "#about-license", "Apache License 2.0")
    assert has_element?(view, "#about-version", Svmm.Version.server())
    assert has_element?(view, "#about-links a[href='https://github.com/virtmm/SVMM']")
    assert has_element?(view, "#about-components", "Phoenix LiveView")
    refute has_element?(view, "#nav-security")
    refute has_element?(view, "#nav-users")
  end
end
