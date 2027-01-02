defmodule SvmmWeb.ClusterVhostmdTest do
  use SvmmWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Auth.{EKVBackend, Tokens}
  alias Svmm.Inventory

  setup do
    clean_inventory_on_exit()
    n = System.unique_integer([:positive])
    admin = "vh-admin-#{n}"
    viewer = "vh-viewer-#{n}"
    :ok = EKVBackend.put_user(admin, "password123", ["admin"], clusters: [])
    :ok = EKVBackend.put_user(viewer, "password123", ["viewer"], clusters: [])
    {:ok, admin_token, _} = Tokens.create(admin, %{name: "t", role: "admin"})
    {:ok, viewer_token, _} = Tokens.create(viewer, %{name: "t", role: "viewer"})

    on_exit(fn ->
      for name <- [admin, viewer] do
        Tokens.revoke_all(name)
        EKV.delete(:svmm_cluster, "auth/users/" <> name)
      end

      for prefix <- ["audit/", "auth/tokens/"],
          {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, prefix)),
          do: EKV.delete(:svmm_cluster, key)
    end)

    {:ok, n: n, admin_token: admin_token, viewer_token: viewer_token}
  end

  defp call(conn, method, path, token, body \\ nil) do
    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("accept", "application/json")
    |> Phoenix.ConnTest.dispatch(@endpoint, method, path, body)
  end

  # A host that reports whether vhostmd works.
  defp host(n, ready?) do
    agent = "vh-agent-#{n}-#{ready?}"
    uuid = "vh-host-#{n}-#{ready?}"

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
          uuid: uuid,
          hostname: uuid,
          os: %{},
          cpu_model: "x",
          cpu_count: 1,
          capabilities: %{
            hypervisor_type: "QEMU",
            vhostmd: %{installed: ready?, active: ready?, virtio_transport: ready?}
          }
        }
      }
    })

    uuid
  end

  describe "REST" do
    test "a cluster is made with or without the requirement, and says which",
         %{conn: conn, admin_token: t} do
      by_default = call(conn, :post, "/api/v1/clusters", t, %{"name" => "vh-default"})
      assert %{"cluster" => %{"require_vhostmd" => true}} = json_response(by_default, 201)

      without =
        call(conn, :post, "/api/v1/clusters", t, %{"name" => "vh-off", "require_vhostmd" => false})

      assert %{"cluster" => %{"id" => id, "require_vhostmd" => false}} =
               json_response(without, 201)

      assert %{"cluster" => %{"require_vhostmd" => false}} =
               json_response(call(conn, :get, "/api/v1/clusters/#{id}", t), 200)

      bad =
        call(conn, :post, "/api/v1/clusters", t, %{"name" => "vh-bad", "require_vhostmd" => "no"})

      assert %{"error" => %{"fields" => %{"require_vhostmd" => _}}} = json_response(bad, 422)
    end

    test "turning it on needs vhostmd on every host, naming the ones without it",
         %{conn: conn, admin_token: t, n: n} do
      {:ok, c} = Inventory.create_cluster("vh-upgrade-#{n}", require_vhostmd: false)
      missing = host(n, false)
      :ok = Inventory.assign_host(missing, c.id)

      refused = call(conn, :patch, "/api/v1/clusters/#{c.id}", t, %{"require_vhostmd" => true})

      assert %{
               "error" => %{
                 "code" => "requirement_not_met",
                 "differences" => [%{"hosts" => [^missing]}]
               }
             } =
               json_response(refused, 409)

      refute Inventory.require_vhostmd?(Inventory.get_cluster(c.id))

      # With every host ready it goes through; off is always allowed; a name still works alone.
      :ok = Inventory.assign_host(missing, nil)
      :ok = Inventory.assign_host(host(n, true), c.id)

      assert %{"cluster" => %{"require_vhostmd" => true}} =
               json_response(
                 call(conn, :patch, "/api/v1/clusters/#{c.id}", t, %{"require_vhostmd" => true}),
                 200
               )

      assert %{"cluster" => %{"require_vhostmd" => false}} =
               json_response(
                 call(conn, :patch, "/api/v1/clusters/#{c.id}", t, %{"require_vhostmd" => false}),
                 200
               )

      renamed = "vh-renamed-#{n}"

      assert %{"cluster" => %{"name" => ^renamed, "require_vhostmd" => false}} =
               json_response(
                 call(conn, :patch, "/api/v1/clusters/#{c.id}", t, %{"name" => "vh-renamed-#{n}"}),
                 200
               )

      assert call(conn, :patch, "/api/v1/clusters/#{c.id}", t, %{}).status == 422
    end

    test "a refused change renames nothing", %{conn: conn, admin_token: t, n: n} do
      {:ok, c} = Inventory.create_cluster("vh-keep-#{n}", require_vhostmd: false)
      :ok = Inventory.assign_host(host(n, false), c.id)

      body = %{"name" => "vh-new-#{n}", "require_vhostmd" => true}
      assert call(conn, :patch, "/api/v1/clusters/#{c.id}", t, body).status == 409
      assert Inventory.get_cluster(c.id).name == "vh-keep-#{n}"

      # A name that is taken changes nothing either, the setting included.
      {:ok, _other} = Inventory.create_cluster("vh-taken-#{n}")
      body = %{"name" => "vh-taken-#{n}", "require_vhostmd" => true}
      assert call(conn, :patch, "/api/v1/clusters/#{c.id}", t, body).status in [409, 422]
      refute Inventory.require_vhostmd?(Inventory.get_cluster(c.id))
    end

    test "only an administrator changes it", %{conn: conn, viewer_token: v, n: n} do
      {:ok, c} = Inventory.create_cluster("vh-admin-only-#{n}")

      assert call(conn, :patch, "/api/v1/clusters/#{c.id}", v, %{"require_vhostmd" => false}).status ==
               403

      assert Inventory.require_vhostmd?(Inventory.get_cluster(c.id))
    end
  end

  describe "the pages" do
    setup [:register_and_log_in]

    test "a cluster is created without the requirement from the form", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/clusters")
      assert has_element?(view, "#cluster_require_vhostmd[checked]")

      view
      |> form("#cluster-form", cluster: %{name: "ui-off", require_vhostmd: "false"})
      |> render_submit()

      assert %{require_vhostmd: false} =
               Enum.find(Inventory.list_clusters(), &(&1.name == "ui-off"))

      view
      |> form("#cluster-form", cluster: %{name: "ui-on", require_vhostmd: "true"})
      |> render_submit()

      assert %{require_vhostmd: true} =
               Enum.find(Inventory.list_clusters(), &(&1.name == "ui-on"))
    end

    test "the cluster page says what is required and changes it", %{conn: conn, n: n} do
      {:ok, c} = Inventory.create_cluster("ui-page-#{n}", require_vhostmd: false)
      :ok = Inventory.assign_host(host(n, false), c.id)

      {:ok, view, _} = live(conn, ~p"/clusters/#{c.id}")
      assert has_element?(view, "#cluster-vhostmd-state", "not required")
      # Turning it on asks nothing: it only works when every host has it.
      refute has_element?(view, "#cluster-vhostmd-toggle[data-confirm]")

      # Not under "value": a browser sends the button's own empty value there instead.
      assert has_element?(view, ~s(#cluster-vhostmd-toggle[phx-value-require="true"]))
      refute has_element?(view, "#cluster-vhostmd-toggle[phx-value-value]")

      # A host without vhostmd stops it, and says which.
      view |> element("#cluster-vhostmd-toggle") |> render_click()
      assert render(view) =~ "Cannot require vhostmd yet"
      assert has_element?(view, "#cluster-vhostmd-state", "not required")

      :ok = Inventory.assign_host("vh-host-#{n}-false", nil)
      :ok = Inventory.assign_host(host(n, true), c.id)
      view |> element("#cluster-vhostmd-toggle") |> render_click()
      assert has_element?(view, "#cluster-vhostmd-state", "required on every host")

      # Turning it off asks first, and says what it means.
      assert has_element?(view, "#cluster-vhostmd-toggle[data-confirm]")

      confirm = view |> element("#cluster-vhostmd-toggle") |> render()

      assert confirm =~ "Hosts that have vhostmd keep working"
      assert confirm =~ "Hosts without vhostmd will be able to join"
      assert confirm =~ "conflict with workloads that need vhostmd"

      view |> element("#cluster-vhostmd-toggle") |> render_click()
      assert has_element?(view, "#cluster-vhostmd-state", "not required")
    end

    test "the SAP profile only lets one choose a host where vhostmd works", %{conn: conn, n: n} do
      ready = host(n, true)
      missing = host(n, false)

      {:ok, view, _} = live(conn, ~p"/vms/new")
      # Without the channel every host can be chosen.
      refute has_element?(view, "option[value='#{missing}'][disabled]")

      view |> form("#create-vm-form", vm: %{t_vhostmd: "true"}) |> render_change()
      assert has_element?(view, "option[value='#{missing}'][disabled]")
      assert has_element?(view, "option[value='#{ready}']")
      refute has_element?(view, "option[value='#{ready}'][disabled]")
    end

    test "deleting the cluster under an open page sends one away", %{conn: conn, n: n} do
      {:ok, c} = Inventory.create_cluster("ui-gone-#{n}")
      {:ok, view, _} = live(conn, ~p"/clusters/#{c.id}")

      :ok = Inventory.delete_cluster(c.id)
      send(view.pid, :reload)

      assert_redirect(view, ~p"/clusters")
    end

    test "the Default cluster has no such setting", %{conn: conn} do
      Application.put_env(:svmm_topology, :default_cluster, true)
      on_exit(fn -> Application.put_env(:svmm_topology, :default_cluster, false) end)
      Svmm.Topology.ensure_default_cluster()
      {:ok, view, _} = live(conn, ~p"/clusters/#{Svmm.Topology.default_cluster_id()}")
      refute has_element?(view, "#cluster-vhostmd")
    end
  end
end
