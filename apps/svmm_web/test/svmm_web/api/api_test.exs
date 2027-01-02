defmodule SvmmWeb.APITest do
  use SvmmWeb.ConnCase, async: false

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Auth.{EKVBackend, Tokens}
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
    :ets.delete_all_objects(Svmm.Audit)
    clean_inventory_on_exit()
    previous = Application.fetch_env(:svmm, :agent_transport)
    Application.put_env(:svmm, :agent_transport, StubTransport)
    Application.put_env(:svmm, :stub_pid, self())
    n = System.unique_integer([:positive])

    {:ok, a} = Inventory.create_cluster("alpha-#{n}")
    {:ok, b} = Inventory.create_cluster("beta-#{n}")

    vm_a = register(a, "a#{n}")
    vm_b = register(b, "b#{n}")

    users =
      for {name, roles, clusters} <- [
            {"adm#{n}", ["admin"], []},
            {"op#{n}", ["power_user"], [a.id]},
            {"view#{n}", ["viewer"], [a.id, b.id]}
          ],
          into: %{} do
        :ok = EKVBackend.put_user(name, "password123", roles, clusters: clusters)
        {hd(roles), name}
      end

    on_exit(fn ->
      Application.delete_env(:svmm, :stub_pid)

      case previous do
        {:ok, value} -> Application.put_env(:svmm, :agent_transport, value)
        :error -> Application.delete_env(:svmm, :agent_transport)
      end

      for {_role, name} <- users do
        Tokens.revoke_all(name)
        EKV.delete(:svmm_cluster, "auth/users/" <> name)
      end

      for prefix <- ["audit/", "auth/tokens/"],
          {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, prefix)),
          do: EKV.delete(:svmm_cluster, key)
    end)

    {:ok, a: a, b: b, vm_a: vm_a, vm_b: vm_b, users: users}
  end

  defp register(cluster, tag) do
    agent = "agent-#{tag}"
    host = "host-#{tag}"
    uuid = "vm-#{tag}"

    send_event(agent, :registration, %{
      connection_type: :system,
      user: "",
      agent_version: "0.2.0",
      proto_version: "0.14.0",
      host: %{uuid: host, hostname: "kvm-#{tag}", os: %{}, cpu_model: "x", cpu_count: 1}
    })

    :ok = Inventory.assign_host(host, cluster.id)

    xml =
      "<domain><name>vm-#{tag}</name><uuid>#{uuid}</uuid><devices>" <>
        "<disk type='file' device='disk'><source file='/images/#{tag}.qcow2'/><target dev='vda'/></disk>" <>
        "<disk type='file' device='cdrom'><source file='/isos/x.iso'/><target dev='sda'/></disk>" <>
        "<interface type='network'><mac address='52:54:00:00:00:01'/><source network='default'/><model type='virtio'/></interface>" <>
        "</devices></domain>"

    send_event(agent, :vm, %{
      change: :added,
      uuid: uuid,
      name: "vm-#{tag}",
      state: :running,
      vcpus: 1,
      memory_bytes: 1024,
      xml: xml
    })

    send_event(agent, :host_resources, %{
      networks: [%{name: "lab", uuid: "n-lab", active: false, persistent: true, bridge: "virbr9"}],
      pools: [
        %{
          name: "images",
          uuid: "p-#{tag}",
          active: true,
          persistent: true,
          type: "dir",
          path: "/srv/images"
        }
      ]
    })

    %{agent: agent, uuid: uuid, host: host, name: "vm-#{tag}"}
  end

  defp send_event(agent, kind, payload) do
    Ingress.handle(%Event{
      kind: kind,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: payload
    })
  end

  defp token(users, role, token_role \\ nil) do
    {:ok, secret, _} = Tokens.create(users[role], %{name: "t", role: token_role || role})
    secret
  end

  defp call(conn, method, path, token, body \\ nil) do
    conn = if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn
    conn = put_req_header(conn, "accept", "application/json")
    Phoenix.ConnTest.dispatch(conn, @endpoint, method, path, body)
  end

  describe "authentication" do
    test "no token, a wrong token and a revoked token are 401", %{conn: conn, users: users} do
      assert call(conn, :get, "/api/v1/vms", nil).status == 401
      assert call(conn, :get, "/api/v1/vms", "svmm_0000000000000000_nope").status == 401
      assert call(conn, :get, "/api/v1/vms", "garbage").status == 401

      secret = token(users, "admin")
      assert call(conn, :get, "/api/v1/me", secret).status == 200
      ["svmm", id | _] = String.split(secret, "_", parts: 3)
      Tokens.revoke(id)
      resp = call(conn, :get, "/api/v1/me", secret)
      assert resp.status == 401
      assert get_resp_header(resp, "www-authenticate") != []
    end

    test "an expired token is refused", %{conn: conn, users: users} do
      {:ok, secret, record} = Tokens.create(users["admin"], %{name: "old", role: "admin"})

      EKV.put(:svmm_cluster, "auth/tokens/" <> record.id, %{
        record
        | expires_at: ~U[2020-01-01 00:00:00Z]
      })

      assert call(conn, :get, "/api/v1/me", secret).status == 401
    end

    test "a token of a deleted user stops working", %{conn: conn, users: users} do
      secret = token(users, "viewer")
      assert call(conn, :get, "/api/v1/me", secret).status == 200
      EKV.delete(:svmm_cluster, "auth/users/" <> users["viewer"])
      assert call(conn, :get, "/api/v1/me", secret).status == 401
    end

    test "a token never has more than its user's role", %{conn: conn, users: users} do
      secret = token(users, "viewer", "admin")
      body = json_response(call(conn, :get, "/api/v1/me", secret), 200)
      assert body["user"]["role"] == "viewer"

      secret = token(users, "admin", "viewer")

      assert json_response(call(conn, :get, "/api/v1/me", secret), 200)["user"]["role"] ==
               "viewer"
    end
  end

  describe "reading, scoped to clusters" do
    test "checks of a cluster are returned, and 404 for another operator's cluster",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      body = json_response(call(conn, :get, "/api/v1/clusters/#{ctx.a.id}/checks", secret), 200)
      assert is_list(body["checks"])
      assert call(conn, :get, "/api/v1/clusters/#{ctx.b.id}/checks", secret).status == 404

      res = json_response(call(conn, :get, "/api/v1/clusters/#{ctx.a.id}/resources", secret), 200)

      assert [%{"uuid" => _, "reported" => _} | _] =
               Enum.map(res["hosts"], &Map.take(&1, ["uuid", "reported"]))

      assert is_list(res["networks"]) and is_list(res["pools"])
      assert call(conn, :get, "/api/v1/clusters/#{ctx.b.id}/resources", secret).status == 404
    end

    test "an operator sees only the VMs of their clusters", %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      body = json_response(call(conn, :get, "/api/v1/vms", secret), 200)
      assert Enum.map(body["vms"], & &1["uuid"]) == [ctx.vm_a.uuid]

      assert call(conn, :get, "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}", secret).status ==
               200

      # Not forbidden but not found: the caller learns nothing about other clusters.
      assert call(conn, :get, "/api/v1/vms/#{ctx.vm_b.agent}/#{ctx.vm_b.uuid}", secret).status ==
               404

      assert call(conn, :get, "/api/v1/hosts/#{ctx.vm_b.host}", secret).status == 404
      assert call(conn, :get, "/api/v1/clusters/#{ctx.b.id}", secret).status == 404

      clusters = json_response(call(conn, :get, "/api/v1/clusters", secret), 200)["clusters"]
      assert Enum.map(clusters, & &1["id"]) == [ctx.a.id]
      hosts = json_response(call(conn, :get, "/api/v1/hosts", secret), 200)["hosts"]
      assert Enum.map(hosts, & &1["uuid"]) == [ctx.vm_a.host]
    end

    test "the admin sees everything, with the XML and devices of one VM",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")
      assert length(json_response(call(conn, :get, "/api/v1/vms", secret), 200)["vms"]) == 2

      body =
        json_response(
          call(conn, :get, "/api/v1/vms/#{ctx.vm_b.agent}/#{ctx.vm_b.uuid}", secret),
          200
        )

      assert body["vm"]["xml"] =~ "<domain>"
      assert body["vm"]["cluster_id"] == ctx.b.id
      assert [%{"path" => _}] = Enum.filter(body["deletable_disks"], & &1["checked?"])
    end

    test "a viewer with both clusters sees both but cannot act", %{conn: conn, users: u} = ctx do
      secret = token(u, "viewer")
      assert length(json_response(call(conn, :get, "/api/v1/vms", secret), 200)["vms"]) == 2

      resp =
        call(
          conn,
          :post,
          "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}/actions/force_stop",
          secret
        )

      assert json_response(resp, 403)["error"]["code"] == "forbidden"
      refute_received {:sent, _, _}

      # A viewer sees VMs, not the infrastructure.
      for path <- ["/hosts", "/clusters", "/commands"] do
        assert call(conn, :get, "/api/v1" <> path, secret).status == 403
      end

      assert call(conn, :get, "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}", secret).status ==
               200
    end
  end

  describe "acting" do
    test "an operator runs a power action in their cluster and reads the command",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      path = "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}/actions/force_stop"
      body = json_response(call(conn, :post, path, secret), 202)

      agent = ctx.vm_a.agent
      assert_receive {:sent, ^agent, %{action: :stop_vm, params: %{force: true}}}
      id = body["command"]["id"]
      cmd = json_response(call(conn, :get, "/api/v1/commands/#{id}", secret), 200)["command"]
      assert cmd["status"] == "pending"

      assert id in Enum.map(
               json_response(call(conn, :get, "/api/v1/commands", secret), 200)["commands"],
               & &1["id"]
             )
    end

    test "a command shows its progress while running and its error code at the end",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      agent = ctx.vm_a.agent
      path = "/api/v1/vms/#{agent}/#{ctx.vm_a.uuid}/actions/force_stop"
      id = json_response(call(conn, :post, path, secret), 202)["command"]["id"]
      url = "/api/v1/commands/#{id}"

      assert json_response(call(conn, :get, url, secret), 200)["command"]["progress"] == nil

      Svmm.Agents.Ingress.handle(%Svmm.Agents.Event{
        kind: :command_progress,
        agent_id: agent,
        received_at: DateTime.utc_now(),
        payload: %{
          command_id: id,
          step: "copying",
          message: "Copying a",
          percent: 40,
          bytes_done: 4,
          bytes_total: 10,
          step_index: 1,
          step_count: 3
        }
      })

      assert %{"status" => "pending", "progress" => progress} =
               json_response(call(conn, :get, url, secret), 200)["command"]

      assert %{"step" => "copying", "percent" => 40, "bytes_total" => 10, "step_count" => 3} =
               progress

      :ok =
        Svmm.Agents.Commands.complete(id, agent, %{
          status: :error,
          error_code: :already_exists,
          message: "exists",
          data: %{}
        })

      assert %{"status" => "error", "result" => %{"error_code" => "already_exists"}} =
               json_response(call(conn, :get, url, secret), 200)["command"]
    end

    test "the server's state is for admins, and a host carries its capabilities",
         %{conn: conn, users: u} do
      assert call(conn, :get, "/api/v1/server", token(u, "power_user")).status == 403

      body = json_response(call(conn, :get, "/api/v1/server", token(u, "admin")), 200)
      assert %{"nodes" => [%{"self?" => true} | _], "version" => _} = body["server"]
      assert %{"vms" => _, "hosts" => _} = body["counts"]
      assert is_map(body["topology"])
    end

    test "a VM carries what the agent says, its parsed settings, pending changes and snapshots",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "viewer")
      %{agent: agent, uuid: uuid} = ctx.vm_a

      live =
        "<domain><name>x</name><memory unit='MiB'>2048</memory><vcpu current='1'>2</vcpu>" <>
          "<os><type arch='x86_64' machine='q35'>hvm</type></os></domain>"

      send_event(agent, :vm, %{
        change: :modified,
        uuid: uuid,
        name: "vm-a",
        state: :running,
        vcpus: 1,
        memory_bytes: 2_147_483_648,
        xml: live,
        autostart: true,
        persistent: true,
        inactive_xml: String.replace(live, "<vcpu current='1'>2</vcpu>", "<vcpu>4</vcpu>"),
        max_memory_bytes: 4_294_967_296,
        current_memory_bytes: 0,
        online_vcpus: 1,
        max_vcpus: 4,
        snapshot_count: 1
      })

      send_event(agent, :vm_snapshots, %{
        vm_uuid: uuid,
        snapshots: [
          %{
            name: "base",
            parent: "",
            description: "",
            state: "shutoff",
            created_at: DateTime.utc_now(),
            current: true,
            kind: "internal",
            memory: false
          }
        ]
      })

      assert %{"vm" => vm} =
               json_response(call(conn, :get, "/api/v1/vms/#{agent}/#{uuid}", secret), 200)

      assert %{
               "autostart" => true,
               "persistent" => true,
               "max_memory_bytes" => 4_294_967_296,
               "current_memory_bytes" => nil,
               "online_vcpus" => 1,
               "max_vcpus" => 4,
               "snapshot_count" => 1,
               "settings" => %{
                 "arch" => "x86_64",
                 "machine" => "q35",
                 "vcpus" => %{"count" => 1, "max" => 2}
               },
               "pending_changes" => [%{"key" => "vcpus", "live" => "1 of 2", "saved" => "4"}],
               "snapshots" => [%{"name" => "base", "current" => true}]
             } = vm

      assert vm["inactive_xml"] =~ "<vcpu>4"

      assert %{"mode" => "cluster", "reasons" => [], "held" => %{"devices" => []}} =
               vm["placement"]

      # The list stays light: no settings or snapshots, but the flags are there.
      listed = json_response(call(conn, :get, "/api/v1/vms", secret), 200)["vms"]
      mine = Enum.find(listed, &(&1["uuid"] == uuid))
      assert mine["autostart"] == true
      refute Map.has_key?(mine, "settings")
    end

    test "a host carries its topology, assignable devices, network detail and goodbye",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      %{agent: agent, host: host} = ctx.vm_a

      send_event(agent, :host_resources, %{
        networks: [
          %{
            name: "lab",
            uuid: "n",
            active: true,
            persistent: true,
            bridge: "virbr9",
            dhcp_start: "10.9.0.2",
            leases: [],
            static_hosts: []
          }
        ],
        pools: [],
        devices: [
          %{address: "0000:01:00.0", assignable: false, assignable_reason: "iommu disabled"}
        ],
        topology: %{
          sockets: 1,
          cores_per_socket: 4,
          threads_per_core: 2,
          cpu_mhz: 3000,
          memory_bytes: 1,
          numa_cells: [
            %{id: 0, cpus: [0, 1], memory_bytes: 1, free_bytes: 1, hugepages: [], distances: [10]}
          ],
          hugepages: []
        }
      })

      send_event(agent, :goodbye, %{
        reason: :maintenance,
        message: "patching",
        expected_seconds: 600
      })

      _ = :sys.get_state(Svmm.Agents.Registry)

      assert %{"host" => h} =
               json_response(call(conn, :get, "/api/v1/hosts/#{host}", secret), 200)

      assert %{"goodbye" => %{"reason" => "maintenance", "expected_seconds" => 600}} = h
      [conn_json] = h["connections"]
      assert %{"goodbye" => %{"message" => "patching"}} = conn_json

      assert %{
               "networks" => [%{"dhcp_start" => "10.9.0.2"}],
               "devices" => [%{"assignable" => false, "assignable_reason" => "iommu disabled"}],
               "topology" => %{
                 "cores_per_socket" => 4,
                 "numa_cells" => [%{"id" => 0, "cpus" => [0, 1]}]
               }
             } = conn_json["resources"]
    end

    test "settings change only what is sent", %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")
      vm = ctx.vm_a
      url = "/api/v1/vms/#{vm.agent}/#{vm.uuid}/settings"

      # Nothing to change, or values that are not valid.
      assert call(conn, :patch, url, secret, %{}).status == 422
      assert call(conn, :patch, url, secret, %{"vcpus" => 0}).status == 422
      assert call(conn, :patch, url, secret, %{"memory_mib" => "lots"}).status == 422
      assert call(conn, :patch, url, secret, %{"firmware" => "coreboot"}).status == 422
      assert call(conn, :patch, url, secret, %{"secure_boot" => "yes"}).status == 422
      assert call(conn, :patch, url, secret, %{"boot_order" => "hd"}).status == 422
      refute_received {:sent, _, _}

      # The VM runs: memory and vCPUs are saved for its next start, a rename is not possible.
      assert call(conn, :patch, url, secret, %{"name" => "renamed"}).status == 409
      assert call(conn, :patch, url, secret, %{"firmware" => "uefi"}).status == 409

      resp =
        call(conn, :patch, url, secret, %{
          "memory_mib" => 2048,
          "vcpus" => 4,
          "boot_order" => ["cdrom", "hd"]
        })

      assert resp.status == 202
      agent = vm.agent
      uuid = vm.uuid

      assert_receive {:sent, ^agent,
                      %{
                        action: :change_vm_settings,
                        params: %{
                          vm_uuid: ^uuid,
                          memory_bytes: 2_147_483_648,
                          vcpus: 4,
                          boot_order: ["cdrom", "hd"]
                        }
                      }}

      # The boot order of single devices, not together with the order by kind of device.
      assert call(conn, :patch, url, secret, %{"device_boot_order" => "disk:vda"}).status == 422
      assert call(conn, :patch, url, secret, %{"device_boot_order" => ["vda"]}).status == 422

      assert call(conn, :patch, url, secret, %{
               "boot_order" => ["hd"],
               "device_boot_order" => ["disk:vda"]
             }).status == 422

      assert call(conn, :patch, url, secret, %{
               "device_boot_order" => ["cdrom:sda", "disk:vda"]
             }).status == 202

      assert_receive {:sent, ^agent,
                      %{
                        action: :change_vm_settings,
                        params: %{vm_uuid: ^uuid, device_boot_order: ["cdrom:sda", "disk:vda"]}
                      }}

      # A viewer cannot change settings.
      assert call(conn, :patch, url, token(u, "viewer"), %{"vcpus" => 2}).status == 403
    end

    test "tuning replaces the tuning, checked against the vCPUs the VM will have",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")
      vm = ctx.vm_a
      url = "/api/v1/vms/#{vm.agent}/#{vm.uuid}/settings"

      # Not valid: pins a vCPU the VM does not have; huge pages that memory does not fill.
      bad =
        call(conn, :patch, url, secret, %{
          "tuning" => %{"vcpu_pins" => [%{"vcpu" => 9, "host_cpus" => "1"}]}
        })

      assert bad.status == 422
      assert bad.resp_body =~ "tuning_vcpu_pins"
      assert call(conn, :patch, url, secret, %{"tuning" => "yes"}).status == 422
      refute_received {:sent, _, _}

      resp =
        call(conn, :patch, url, secret, %{
          "vcpus" => 8,
          "tuning" => %{
            "vcpu_pins" => [%{"vcpu" => 7, "host_cpus" => "4-5"}],
            "hugepage_kib" => 2048,
            "vhostmd" => true
          }
        })

      assert resp.status == 202
      agent = vm.agent

      assert_receive {:sent, ^agent,
                      %{action: :change_vm_settings, params: %{vcpus: 8, tuning: t}}}

      assert t.vcpu_pins == [%{vcpu: 7, host_cpus: "4-5"}]
      assert t.hugepage_kib == 2048 and t.vhostmd and t.sockets == 0

      # {} removes the tuning.
      assert call(conn, :patch, url, secret, %{"tuning" => %{}}).status == 202
      assert_receive {:sent, ^agent, %{params: %{tuning: empty}}}
      assert empty == Svmm.Agents.VmTuning.empty()
    end

    test "cloning needs a shut-off VM and a free name, and answers with the new uuid",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")
      vm = ctx.vm_a
      url = "/api/v1/vms/#{vm.agent}/#{vm.uuid}/clone"

      # The VM runs.
      assert call(conn, :post, url, secret, %{"name" => "copy"}).status == 409

      send_event(vm.agent, :vm, %{
        change: :changed,
        uuid: vm.uuid,
        name: vm.name,
        state: :shutoff,
        vcpus: 1,
        memory_bytes: 1024,
        xml: "<domain><name>#{vm.name}</name><uuid>#{vm.uuid}</uuid></domain>"
      })

      assert call(conn, :post, url, secret, %{"name" => "bad name"}).status == 422
      assert call(conn, :post, url, secret, %{"name" => vm.name}).status == 409
      refute_received {:sent, _, _}

      resp = call(conn, :post, url, secret, %{"name" => "copy", "pool" => "images"})
      assert resp.status == 202
      body = Jason.decode!(resp.resp_body)
      assert %{"command" => %{"id" => id}, "uuid" => new_uuid} = body
      agent = vm.agent
      source = vm.uuid

      assert_receive {:sent, ^agent,
                      %{
                        id: ^id,
                        action: :clone_vm,
                        params: %{vm_uuid: ^source, name: "copy", uuid: ^new_uuid, pool: "images"}
                      }}

      assert new_uuid =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/

      # A viewer cannot clone.
      viewer = token(u, "viewer")
      assert call(conn, :post, url, viewer, %{"name" => "copy2"}).status == 403
    end

    test "a power user cannot reach another cluster, nor what only admins do",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      other = "/api/v1/vms/#{ctx.vm_b.agent}/#{ctx.vm_b.uuid}"

      assert call(conn, :post, other <> "/actions/force_stop", secret).status == 404
      assert call(conn, :delete, other, secret).status in [403, 404]

      assert call(conn, :delete, "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}", secret).status ==
               202

      assert_receive {:sent, _, %{action: :delete_vm}}

      assert call(conn, :post, "/api/v1/clusters", secret, %{"name" => "x"}).status == 403
      assert call(conn, :get, "/api/v1/users", secret).status == 403
      assert call(conn, :get, "/api/v1/audit", secret).status == 403
      refute_received {:sent, _, _}
    end

    test "a command of another cluster is not visible", %{conn: conn, users: u} = ctx do
      admin = token(u, "admin")
      path = "/api/v1/vms/#{ctx.vm_b.agent}/#{ctx.vm_b.uuid}/actions/force_stop"
      id = json_response(call(conn, :post, path, admin), 202)["command"]["id"]
      assert call(conn, :get, "/api/v1/commands/#{id}", token(u, "power_user")).status == 404
    end

    test "a power action the state does not allow is a conflict", %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      path = "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}/actions/start"

      assert json_response(call(conn, :post, path, secret), 409)["error"]["code"] ==
               "invalid_state"

      path = "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}/actions/explode"
      assert call(conn, :post, path, secret).status == 422
    end

    test "CD-ROM insert and eject", %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      path = "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}/cdroms/sda"

      assert call(conn, :put, path, secret, %{"path" => "/isos/new.iso"}).status == 202

      assert_receive {:sent, _,
                      %{action: :change_media, params: %{target: "sda", path: "/isos/new.iso"}}}

      assert call(conn, :put, path, secret, %{"path" => nil}).status == 202
      assert_receive {:sent, _, %{action: :change_media, params: %{path: ""}}}

      assert call(conn, :put, String.replace(path, "sda", "nope"), secret, %{"path" => ""}).status ==
               404
    end

    test "NICs: add, edit, plug, remove, scoped and checked", %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      base = "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}/interfaces"
      mac = "52:54:00:00:00:01"

      body = json_response(call(conn, :get, base, secret), 200)
      assert [%{"mac" => ^mac, "type" => "network", "model" => "virtio"}] = body["interfaces"]

      # The host reported its networks: a bridge it does not have is refused.
      assert call(conn, :post, base, secret, %{"type" => "bridge", "source" => "br0"}).status ==
               422

      assert call(conn, :post, base, secret, %{"type" => "bridge", "source" => "virbr9"}).status ==
               202

      assert_receive {:sent, _,
                      %{
                        action: :change_interface,
                        params: %{op: :add, type: "bridge", source: "virbr9"}
                      }}

      assert call(conn, :patch, base <> "/" <> mac, secret, %{
               "type" => "network",
               "source" => "lab"
             }).status ==
               202

      assert_receive {:sent, _, %{params: %{op: :edit, mac: ^mac, source: "lab"}}}

      assert call(conn, :put, base <> "/" <> mac <> "/link", secret, %{"up" => false}).status ==
               202

      assert_receive {:sent, _, %{params: %{op: :set_link, link_up: false}}}

      assert call(conn, :put, base <> "/" <> mac <> "/link", secret, %{"up" => "no"}).status ==
               422

      assert call(conn, :delete, base <> "/" <> mac, secret).status == 202
      assert_receive {:sent, _, %{params: %{op: :remove, mac: ^mac}}}

      # A NIC the VM does not have, bad values, another cluster, and a viewer.
      assert call(conn, :delete, base <> "/52:54:00:99:99:99", secret).status == 404
      assert call(conn, :post, base, secret, %{"type" => "tap"}).status == 422

      other = "/api/v1/vms/#{ctx.vm_b.agent}/#{ctx.vm_b.uuid}/interfaces"
      assert call(conn, :get, other, secret).status == 404
      assert call(conn, :post, other, secret, %{"type" => "user"}).status == 404

      assert call(conn, :get, base, token(u, "viewer")).status == 200
      assert call(conn, :post, base, token(u, "viewer"), %{"type" => "user"}).status == 403
      refute_receive {:sent, _, _}
    end

    test "disks and shared directories: change, scoped and checked",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      vm = "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}"

      body = json_response(call(conn, :get, vm <> "/disks", secret), 200)

      assert [
               %{"target" => "vda", "readonly" => false},
               %{"target" => "sda", "shareable" => false}
             ] = body["disks"]

      assert [] =
               json_response(call(conn, :get, vm <> "/filesystems", secret), 200)["filesystems"]

      assert call(conn, :post, vm <> "/disks", secret, %{
               "pool" => "images",
               "volume" => "new.qcow2",
               "size_bytes" => 1_073_741_824,
               "format" => "qcow2"
             }).status == 202

      assert_receive {:sent, _,
                      %{
                        action: :change_disk,
                        params: %{
                          op: :add,
                          pool: "images",
                          volume: "new.qcow2",
                          size_bytes: 1_073_741_824
                        }
                      }}

      assert call(conn, :patch, vm <> "/disks/vda", secret, %{
               "cache" => "none",
               "readonly" => true
             }).status == 202

      assert_receive {:sent, _,
                      %{params: %{op: :edit, target: "vda", cache: "none", readonly: true}}}

      assert call(conn, :delete, vm <> "/disks/vda", secret, %{"delete_image" => true}).status ==
               202

      assert_receive {:sent, _, %{params: %{op: :remove, target: "vda", delete_image: true}}}

      assert call(conn, :delete, vm <> "/disks/vdz", secret).status == 404
      assert call(conn, :post, vm <> "/disks", secret, %{}).status == 422

      # A host directory, like a disk by path, can be any path of the host: administrators only.
      assert call(conn, :post, vm <> "/filesystems", secret, %{
               "source_dir" => "/srv/x",
               "target" => "x"
             }).status == 403

      assert call(conn, :post, vm <> "/disks", secret, %{"path" => "/var/lib/x.img"}).status ==
               403

      refute_receive {:sent, _, _}

      admin = token(u, "admin")

      assert call(conn, :post, vm <> "/disks", admin, %{"path" => "/var/lib/x.img"}).status ==
               202

      assert_receive {:sent, _,
                      %{action: :change_disk, params: %{op: :add, path: "/var/lib/x.img"}}}

      assert call(conn, :post, vm <> "/filesystems", admin, %{
               "source_dir" => "/srv/x",
               "target" => "x"
             }).status == 202

      assert_receive {:sent, _,
                      %{
                        action: :change_filesystem,
                        params: %{op: :add, target: "x", source_dir: "/srv/x"}
                      }}

      assert call(conn, :delete, vm <> "/filesystems/nope", secret).status == 404

      assert call(conn, :post, vm <> "/filesystems", admin, %{
               "source_dir" => "rel",
               "target" => "x"
             }).status == 422

      other = "/api/v1/vms/#{ctx.vm_b.agent}/#{ctx.vm_b.uuid}/disks"
      assert call(conn, :get, other, secret).status == 404

      assert call(conn, :post, vm <> "/disks", token(u, "viewer"), %{"path" => "/a"}).status ==
               403

      refute_receive {:sent, _, _}
    end

    test "volumes and disks: a format the host does not support is refused",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")
      pools = "/api/v1/connections/#{ctx.vm_a.agent}/pools/images/volumes"

      send_event(ctx.vm_a.agent, :registration, %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{
          uuid: ctx.vm_a.host,
          hostname: "kvm",
          os: %{},
          cpu_model: "x",
          cpu_count: 1,
          capabilities: %{image_formats: ["raw"]}
        }
      })

      body =
        json_response(
          call(conn, :post, pools, secret, %{
            "name" => "q",
            "format" => "qcow2",
            "capacity_bytes" => 1
          }),
          422
        )

      assert body["error"]["fields"]["format"] =~ "supports raw"

      disks = "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}/disks"

      assert call(conn, :post, disks, secret, %{
               "pool" => "images",
               "size_bytes" => 1,
               "format" => "qcow2"
             }).status ==
               422

      assert call(conn, :post, pools, secret, %{
               "name" => "r",
               "format" => "raw",
               "capacity_bytes" => 1
             }).status == 202

      assert call(conn, :post, pools, secret, %{"name" => "s", "capacity_bytes" => 1}).status ==
               202
    end

    test "volumes: create, resize and clone", %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")
      pools = "/api/v1/connections/#{ctx.vm_a.agent}/pools/images/volumes"

      assert call(conn, :post, pools, secret, %{
               "name" => "d.qcow2",
               "format" => "qcow2",
               "capacity_bytes" => 1024
             }).status == 202

      assert_receive {:sent, _,
                      %{
                        action: :change_volume,
                        params: %{op: :create, name: "d.qcow2", capacity_bytes: 1024}
                      }}

      assert call(conn, :post, pools <> "/d.qcow2/resize", secret, %{"capacity_bytes" => 2048}).status ==
               202

      assert_receive {:sent, _, %{params: %{op: :resize, capacity_bytes: 2048}}}

      assert call(conn, :post, pools <> "/d.qcow2/clone", secret, %{
               "clone_to" => "e.raw",
               "format" => "raw"
             }).status == 202

      assert_receive {:sent, _, %{params: %{op: :clone, new_name: "e.raw", format: "raw"}}}

      assert call(conn, :post, pools <> "/d.qcow2/resize", secret, %{}).status == 422

      dl = %{
        "url" => "https://example.com/d.iso",
        "sha256" => String.duplicate("a", 64),
        "format" => "iso"
      }

      assert call(conn, :post, pools <> "/d.iso/download", secret, dl).status == 202

      assert_receive {:sent, _,
                      %{params: %{op: :download, name: "d.iso", url: "https://example.com/d.iso"}}}

      assert call(conn, :post, pools <> "/d.iso/download", secret, %{dl | "url" => "http://x/d"}).status ==
               422

      # Only an administrator makes an agent fetch from the network.
      assert call(conn, :post, pools <> "/d.iso/download", token(u, "power_user"), dl).status ==
               403

      assert call(conn, :post, pools, token(u, "viewer"), %{
               "name" => "x",
               "capacity_bytes" => 1
             }).status == 403
    end

    test "a session connection cannot have virtual networks", %{conn: conn, users: u} do
      send_event("session-agent", :registration, %{
        connection_type: :session,
        user: "ana",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{uuid: "session-host", hostname: "kvm-s", os: %{}, cpu_model: "x", cpu_count: 1}
      })

      body = %{"name" => "isol", "mode" => "isolated", "address" => "10.9.0.1/24"}

      assert call(
               conn,
               :post,
               "/api/v1/connections/session-agent/networks",
               token(u, "admin"),
               body
             ).status == 422

      refute_receive {:sent, _, _}
    end

    test "virtual networks: create and act, scoped and checked", %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      agent = ctx.vm_a.agent
      base = "/api/v1/connections/#{agent}/networks"

      body = %{"name" => "isol", "mode" => "isolated", "address" => "10.9.0.1/24", "dhcp" => true}
      assert call(conn, :post, base, secret, body).status == 202

      assert_receive {:sent, ^agent,
                      %{
                        action: :create_network,
                        params: %{mode: :isolated, dhcp: true, start: false}
                      }}

      assert call(conn, :post, base, secret, %{body | "mode" => "tunnel"}).status == 422
      assert call(conn, :post, base, secret, %{body | "name" => "a b"}).status == 422

      assert call(conn, :post, base <> "/lab/actions/start", secret).status == 202

      assert_receive {:sent, ^agent,
                      %{action: :network_action, params: %{name: "lab", op: :start}}}

      assert call(conn, :post, base <> "/lab/actions/explode", secret).status == 422
      assert call(conn, :post, base <> "/nope/actions/start", secret).status == 404

      other = "/api/v1/connections/#{ctx.vm_b.agent}/networks"
      assert call(conn, :post, other, secret, body).status == 404
      assert call(conn, :post, base, token(u, "viewer"), body).status == 403
      refute_receive {:sent, _, _}
    end

    test "storage pools: create and act, scoped and checked", %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")
      power = token(u, "power_user")
      agent = ctx.vm_a.agent
      base = "/api/v1/connections/#{agent}/pools"

      body = %{
        "name" => "share",
        "type" => "netfs",
        "target_path" => "/mnt/share",
        "source_host" => "nas",
        "source_dir" => "/e",
        "start" => true
      }

      assert call(
               conn,
               :post,
               base,
               secret,
               Map.merge(body, %{"nfs_version" => 3, "owner" => "107", "mode" => "0770"})
             ).status == 202

      assert_receive {:sent, ^agent,
                      %{
                        action: :create_pool,
                        params: %{nfs_version: 3, owner: "107", mode: "0770"}
                      }}

      for bad <- [%{"nfs_version" => 5}, %{"owner" => "qemu"}, %{"mode" => "rwx"}] do
        assert call(conn, :post, base, secret, Map.merge(body, bad)).status == 422
      end

      assert call(conn, :post, base, secret, body).status == 202

      assert_receive {:sent, ^agent,
                      %{
                        action: :create_pool,
                        params: %{type: :netfs, source_host: "nas", start: true, autostart: false}
                      }}

      assert call(conn, :post, base, secret, %{body | "type" => "lvm"}).status == 422
      assert call(conn, :post, base, secret, %{body | "target_path" => "rel"}).status == 422

      assert call(conn, :post, base <> "/images/actions/delete", secret, %{
               "delete_volumes" => true
             }).status ==
               202

      assert_receive {:sent, ^agent,
                      %{
                        action: :pool_action,
                        params: %{name: "images", op: :delete, delete_volumes: true}
                      }}

      # A pool is made and deleted by an admin; a power user may start, stop and refresh it.
      assert call(conn, :post, base, power, body).status == 403
      assert call(conn, :post, base <> "/images/actions/delete", power).status == 403
      assert call(conn, :post, base <> "/images/actions/stop", power).status == 202
      assert_receive {:sent, ^agent, %{params: %{name: "images", op: :stop}}}

      # The path is the agent's to choose when it is left out.
      assert call(conn, :post, base, secret, Map.delete(body, "target_path")).status == 202
      assert_receive {:sent, ^agent, %{action: :create_pool, params: %{target_path: ""}}}

      assert call(conn, :post, base <> "/images/actions/refresh", secret).status == 202
      assert_receive {:sent, ^agent, %{params: %{op: :refresh, delete_volumes: false}}}
      assert call(conn, :post, base <> "/images/actions/explode", secret).status == 422
      assert call(conn, :post, base <> "/nope/actions/start", secret).status == 404

      other = "/api/v1/connections/#{ctx.vm_b.agent}/pools"
      # A host the power user cannot see is not found; what is not theirs to do is forbidden.
      assert call(conn, :post, other <> "/images/actions/refresh", power).status == 404
      assert call(conn, :post, base, token(u, "viewer"), body).status == 403
      refute_receive {:sent, _, _}
    end

    test "an agent that claims the host of another is refused until an admin allows it",
         %{conn: conn, users: u} = ctx do
      %{host: host} = ctx.vm_a

      # The same host UUID, from an agent of its own.
      send_event("agent-rogue", :registration, %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{uuid: host, hostname: "evil", os: %{}, cpu_model: "x", cpu_count: 99}
      })

      assert Inventory.get_host(host).cpu_count == 1
      assert Svmm.Topology.refused?("agent-rogue")

      url = "/api/v1/connections/agent-rogue/bind"
      assert call(conn, :post, url, token(u, "power_user"), %{"host_uuid" => host}).status == 403
      assert call(conn, :post, url, token(u, "admin"), %{"host_uuid" => "nope"}).status == 404
      assert call(conn, :post, url, token(u, "admin"), %{"host_uuid" => host}).status == 200
      refute Svmm.Topology.refused?("agent-rogue")
      EKV.delete(:svmm_cluster, "topology/connections/agent-rogue")
    end

    test "an admin edits the XML, with the same checks as the UI",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")
      path = "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}/xml"
      xml = "<domain><name>#{ctx.vm_a.name}</name><uuid>#{ctx.vm_a.uuid}</uuid></domain>"

      assert call(conn, :put, path, secret, %{"xml" => xml}).status == 202
      assert_receive {:sent, _, %{action: :define_vm}}

      renamed = String.replace(xml, ctx.vm_a.name, "other")
      assert call(conn, :put, path, secret, %{"xml" => renamed}).status == 422
      assert call(conn, :put, path, secret, %{"xml" => "nope"}).status == 422
      assert call(conn, :put, path, token(u, "viewer"), %{"xml" => xml}).status == 403
      # Hand-written XML is an administrator's tool: it can attach host disks and directories.
      assert call(conn, :put, path, token(u, "power_user"), %{"xml" => xml}).status == 403

      # And not even an administrator may run QEMU arguments on the host through it.
      qemu =
        "<domain xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>" <>
          "<name>#{ctx.vm_a.name}</name><uuid>#{ctx.vm_a.uuid}</uuid>" <>
          "<qemu:commandline><qemu:arg value='-fw_cfg'/></qemu:commandline></domain>"

      resp = call(conn, :put, path, secret, %{"xml" => qemu})
      assert resp.status == 422
      assert resp.resp_body =~ "qemu:commandline"
      refute_received {:sent, _, %{action: :define_vm}}
    end

    test "a VM from raw XML needs an administrator and no qemu:commandline",
         %{conn: conn, users: u} = ctx do
      xml = "<domain type='kvm'><name>raw-1</name><memory>1</memory><devices/></domain>"

      assert call(conn, :post, "/api/v1/vms", token(u, "power_user"), %{"xml" => xml}).status ==
               403

      qemu =
        "<domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>" <>
          "<name>raw-2</name><qemu:commandline><qemu:arg value='-D'/></qemu:commandline></domain>"

      resp = call(conn, :post, "/api/v1/vms", token(u, "admin"), %{"xml" => qemu})
      assert resp.status == 422
      assert resp.resp_body =~ "namespace"
      refute_received {:sent, _, _}
      _ = ctx
    end

    test "an admin deletes a VM and picks the disks", %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")
      path = "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}"
      own = "/images/a#{String.replace_prefix(ctx.vm_a.uuid, "vm-a", "")}.qcow2"

      assert call(conn, :delete, path, secret, %{"remove_paths" => [own, "/etc/passwd"]}).status ==
               202

      assert_receive {:sent, _, %{action: :delete_vm, params: %{remove_paths: paths}}}
      assert paths == [own]

      assert call(conn, :delete, path, secret, %{"remove_storage" => true}).status == 202
      assert_receive {:sent, _, %{action: :delete_vm, params: %{remove_paths: [^own]}}}
    end

    test "a VM asking for PCI devices the host lacks is refused with the reason", %{
      conn: conn,
      users: u,
      vm_a: vm_a
    } do
      body = %{
        "vm" => %{
          "name" => "gpu-1",
          "memory_mib" => 1024,
          "vcpus" => 1,
          "disk_kind" => "new_qcow2",
          "host_devices" => ["0000:41:00.0"]
        },
        "host_uuid" => vm_a.host
      }

      error =
        json_response(call(conn, :post, "/api/v1/vms", token(u, "admin"), body), 409)["error"]

      assert error["code"] == "invalid_state"
      assert error["message"] =~ "The PCI devices this VM asks for are not free on the host."

      bad = put_in(body, ["vm", "host_devices"], ["41:00.0"])

      fields =
        json_response(call(conn, :post, "/api/v1/vms", token(u, "admin"), bad), 422)["error"][
          "fields"
        ]

      assert Map.has_key?(fields, "host_devices")
      refute_receive {:sent, _, %{action: :create_vm}}
    end

    test "creating a VM validates the options", %{conn: conn, users: u, vm_a: vm_a, vm_b: vm_b} do
      secret = token(u, "admin")

      resp =
        call(conn, :post, "/api/v1/vms", secret, %{
          "vm" => %{"name" => "bad name!", "memory_mib" => 1}
        })

      fields = json_response(resp, 422)["error"]["fields"]
      assert Map.has_key?(fields, "name")
      assert Map.has_key?(fields, "memory_mib")

      ok = %{
        "vm" => %{
          "name" => "web-1",
          "memory_mib" => 1024,
          "vcpus" => 1,
          "disk_kind" => "new_qcow2"
        },
        "host_uuid" => vm_a.host
      }

      resp = call(conn, :post, "/api/v1/vms", secret, ok)
      assert json_response(resp, 202)["command"]["id"]
      assert_receive {:sent, _, %{action: :create_vm}}

      assert call(conn, :post, "/api/v1/vms", token(u, "viewer"), ok).status == 403

      # A power user creates in their own clusters only.
      power = token(u, "power_user")
      assert call(conn, :post, "/api/v1/vms", power, ok).status == 202
      assert_receive {:sent, _, %{action: :create_vm}}
      foreign = Map.put(ok, "host_uuid", vm_b.host)
      assert call(conn, :post, "/api/v1/vms", power, foreign).status == 422
      byname = Map.delete(ok, "host_uuid")
      assert call(conn, :post, "/api/v1/vms", power, byname).status in [202, 422]
    end

    test "host_uuid and cluster_id must agree", %{conn: conn, users: u, vm_a: vm_a} = ctx do
      secret = token(u, "admin")
      vm = %{"name" => "pick-1", "memory_mib" => 1024, "vcpus" => 1, "disk_kind" => "new_qcow2"}

      wrong = %{"vm" => vm, "host_uuid" => vm_a.host, "cluster_id" => ctx.b.id}
      resp = call(conn, :post, "/api/v1/vms", secret, wrong)
      assert %{"cluster_id" => _} = json_response(resp, 422)["error"]["fields"]
      refute_received {:sent, _, %{action: :create_vm}}

      right = %{wrong | "cluster_id" => ctx.a.id}
      assert call(conn, :post, "/api/v1/vms", secret, right).status == 202
      assert_receive {:sent, _, %{action: :create_vm}}

      # Either alone still works, and an empty cluster_id is the same as none.
      assert call(conn, :post, "/api/v1/vms", secret, %{wrong | "cluster_id" => ""}).status == 202
    end

    test "a VM with the vhostmd channel is refused on a host without a working vhostmd",
         %{conn: conn, users: u, vm_a: vm_a} do
      secret = token(u, "admin")

      send_event(vm_a.agent, :registration, %{
        connection_type: :system,
        user: "",
        agent_version: "0.4.0",
        proto_version: "0.14.0",
        host: %{
          uuid: vm_a.host,
          hostname: "kvm-a",
          os: %{},
          cpu_model: "x",
          cpu_count: 1,
          capabilities: %{
            vhostmd: %{
              installed: true,
              active: false,
              virtio_transport: true,
              channel_path: "/run/x",
              libvirt_channel_dir: "/run/x"
            }
          }
        }
      })

      vm = %{
        "name" => "sap-v",
        "memory_mib" => 1024,
        "vcpus" => 1,
        "disk_kind" => "new_qcow2",
        "tuning" => %{"vhostmd" => true}
      }

      body = %{"vm" => vm, "host_uuid" => vm_a.host}
      resp = call(conn, :post, "/api/v1/vms", secret, body)
      assert json_response(resp, 409)["error"]["message"] =~ "vhostmd service is not running"
      refute_received {:sent, _, %{action: :create_vm}}

      # Without the channel the same host is fine.
      body = put_in(body, ["vm", "tuning"], %{})
      assert call(conn, :post, "/api/v1/vms", secret, body).status == 202

      host = json_response(call(conn, :get, "/api/v1/hosts/#{vm_a.host}", secret), 200)["host"]
      assert %{"status" => "not_ready", "problem" => "The vhostmd service" <> _} = host["vhostmd"]
    end

    test "creating a VM with a UUID", %{conn: conn, users: u, vm_a: vm_a} do
      secret = token(u, "admin")
      vm = %{"name" => "id-1", "memory_mib" => 1024, "vcpus" => 1, "disk_kind" => "new_qcow2"}

      uuid = "123E4567-e89b-12d3-a456-426614174000"
      body = %{"vm" => Map.put(vm, "uuid", uuid), "host_uuid" => vm_a.host}
      assert call(conn, :post, "/api/v1/vms", secret, body).status == 202
      assert_receive {:sent, _, %{action: :create_vm, params: %{spec: %{uuid: sent}}}}
      assert sent == "123e4567-e89b-12d3-a456-426614174000"

      body = %{body | "vm" => Map.put(vm, "uuid", "nope")}
      resp = call(conn, :post, "/api/v1/vms", secret, body)
      assert %{"uuid" => _} = json_response(resp, 422)["error"]["fields"]
    end

    test "creating a VM with tuning", %{conn: conn, users: u, vm_a: vm_a} do
      secret = token(u, "admin")

      vm = %{
        "name" => "sap-1",
        "memory_mib" => 2048,
        "vcpus" => 4,
        "disk_kind" => "new_qcow2",
        "tuning" => %{
          "vcpu_pins" => [%{"vcpu" => 0, "host_cpus" => "4"}],
          "numa_cells" => [%{"id" => 0, "vcpus" => "0-3", "memory_mib" => 2048, "host_node" => 0}],
          "hugepage_kib" => 2048,
          "vhostmd" => true
        }
      }

      resp = call(conn, :post, "/api/v1/vms", secret, %{"vm" => vm, "host_uuid" => vm_a.host})
      assert json_response(resp, 202)["command"]["id"]
      assert_receive {:sent, _, %{action: :create_vm, params: %{spec: %{tuning: t}}}}
      assert t.hugepage_kib == 2048 and t.vhostmd
      assert [%{id: 0, memory_bytes: 2_147_483_648, host_node: 0}] = t.numa_cells

      bad =
        put_in(vm, ["tuning", "numa_cells"], [%{"id" => 0, "vcpus" => "0-1", "memory_mib" => 1}])

      resp = call(conn, :post, "/api/v1/vms", secret, %{"vm" => bad, "host_uuid" => vm_a.host})
      assert %{"tuning_numa_cells" => _} = json_response(resp, 422)["error"]["fields"]
      refute_received {:sent, _, %{action: :create_vm}}
    end
  end

  describe "volumes" do
    setup %{vm_a: vm} do
      send_event(vm.agent, :host_resources, %{
        networks: [],
        pools: [
          %{
            name: "default",
            path: "/images",
            state: :running,
            capacity_bytes: 1,
            allocation_bytes: 0,
            available_bytes: 1,
            autostart: true
          }
        ]
      })

      :ok
    end

    test "listing, refreshing and deleting", %{conn: conn, users: u, vm_a: vm} do
      base = "/api/v1/connections/#{vm.agent}/pools/default/volumes"
      op = token(u, "power_user")

      body = json_response(call(conn, :get, base, op), 200)
      assert body["reported_at"] == nil

      assert call(conn, :post, base <> "/refresh", op).status == 202
      assert_receive {:sent, _, %{action: :list_volumes, params: %{pool: "default"}}}

      Svmm.Agents.PoolVolumes.put(vm.agent, %{
        pool: "default",
        volumes: [
          %{
            name: "a.qcow2",
            path: "/images/a.qcow2",
            format: "qcow2",
            capacity_bytes: 1,
            allocation_bytes: 1
          }
        ]
      })

      body = json_response(call(conn, :get, base, op), 200)
      assert [%{"name" => "a.qcow2"}] = body["volumes"]
      assert body["reported_at"]

      assert call(conn, :delete, base <> "/a.qcow2", token(u, "viewer")).status == 403
      assert call(conn, :delete, base <> "/a.qcow2", op).status == 202

      assert_receive {:sent, _,
                      %{action: :delete_volume, params: %{pool: "default", name: "a.qcow2"}}}

      assert call(conn, :get, "/api/v1/connections/#{vm.agent}/pools/nope/volumes", op).status ==
               404
    end

    test "another cluster's connection is not found", %{conn: conn, users: u, vm_b: vm} do
      path = "/api/v1/connections/#{vm.agent}/pools/default/volumes"
      assert call(conn, :get, path, token(u, "power_user")).status == 404
    end
  end

  describe "administration" do
    test "an admin manages clusters and assigns a host", %{conn: conn, users: u, vm_b: vm} do
      secret = token(u, "admin")

      resp =
        call(conn, :post, "/api/v1/clusters", secret, %{
          "name" => "gamma-#{System.unique_integer([:positive])}"
        })

      id = json_response(resp, 201)["cluster"]["id"]

      assert call(conn, :put, "/api/v1/hosts/#{vm.host}/cluster", secret, %{"cluster_id" => id}).status ==
               200

      assert call(conn, :delete, "/api/v1/clusters/#{id}", secret).status == 409

      assert call(conn, :put, "/api/v1/hosts/#{vm.host}/cluster", secret, %{
               "cluster_id" => "nope"
             }).status == 422

      assert call(conn, :put, "/api/v1/hosts/#{vm.host}/cluster", secret, %{"cluster_id" => nil}).status ==
               200

      assert call(conn, :delete, "/api/v1/clusters/#{id}", secret).status == 204
    end

    test "moving a host into a cluster adopts its safe VMs, and an adopted VM can be released",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")
      %{agent: agent, host: host, uuid: uuid} = ctx.vm_a

      send_event(agent, :host_resources, %{networks: [], pools: []})

      id =
        json_response(
          call(conn, :post, "/api/v1/clusters", secret, %{
            "name" => "adopt-#{System.unique_integer([:positive])}"
          }),
          201
        )["cluster"]["id"]

      body =
        json_response(
          call(conn, :put, "/api/v1/hosts/#{host}/cluster", secret, %{"cluster_id" => id}),
          200
        )

      assert %{"adopted" => n, "held" => held} = body["adoption"]
      assert n + length(held) >= 1

      vm_path = "/api/v1/vms/#{agent}/#{uuid}"

      if n > 0 do
        assert json_response(call(conn, :get, vm_path, secret), 200)["vm"]["origin"] == "managed"
        assert call(conn, :delete, vm_path <> "/adopt", secret).status == 200
        assert call(conn, :delete, vm_path <> "/adopt", secret).status == 409
      else
        assert [%{"reasons" => [_ | _], "reason_texts" => [_ | _]} | _] = held
      end

      assert call(conn, :put, "/api/v1/hosts/#{host}/cluster", secret, %{"cluster_id" => nil}).status ==
               200

      assert %{"adoption" => %{"adopted" => 0}} =
               json_response(
                 call(conn, :put, "/api/v1/hosts/#{host}/cluster", secret, %{
                   "cluster_id" => id,
                   "adopt" => false
                 }),
                 200
               )
    end

    test "a host that differs from the cluster is refused with what differs",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "admin")

      for {vm, formats} <- [{ctx.vm_a, ["qcow2", "raw"]}, {ctx.vm_b, ["raw"]}] do
        send_event(vm.agent, :registration, %{
          connection_type: :system,
          user: "",
          agent_version: "0.2.0",
          proto_version: "0.14.0",
          host: %{
            uuid: vm.host,
            hostname: "kvm",
            os: %{},
            cpu_model: "x",
            cpu_count: 1,
            capabilities: %{hypervisor_type: "QEMU", image_formats: formats}
          }
        })
      end

      id =
        json_response(
          call(conn, :post, "/api/v1/clusters", secret, %{
            "name" => "alike-#{System.unique_integer([:positive])}"
          }),
          201
        )["cluster"]["id"]

      put = fn vm, cluster ->
        call(conn, :put, "/api/v1/hosts/#{vm.host}/cluster", secret, %{"cluster_id" => cluster})
      end

      assert put.(ctx.vm_a, id).status == 200
      resp = put.(ctx.vm_b, id)

      assert %{"error" => %{"code" => "incompatible_host", "differences" => [diff]}} =
               json_response(resp, 409)

      assert %{"subject" => "disk image formats", "message" => msg} = diff
      assert msg =~ "raw"

      assert put.(ctx.vm_a, nil).status == 200
      assert call(conn, :delete, "/api/v1/clusters/#{id}", secret).status == 204
    end

    test "the admin gives an operator access to a cluster, and it applies at once",
         %{conn: conn, users: u, b: b} = ctx do
      admin = token(u, "admin")
      op = token(u, "power_user")
      path = "/api/v1/vms/#{ctx.vm_b.agent}/#{ctx.vm_b.uuid}"
      assert call(conn, :get, path, op).status == 404

      resp =
        call(conn, :patch, "/api/v1/users/#{u["power_user"]}", admin, %{
          "clusters" => [ctx.a.id, b.id]
        })

      assert json_response(resp, 200)["user"]["clusters"] == [ctx.a.id, b.id]
      assert call(conn, :get, path, op).status == 200

      resp =
        call(conn, :patch, "/api/v1/users/#{u["power_user"]}", admin, %{"clusters" => ["unknown"]})

      assert resp.status == 422
    end

    test "users: create, conflict, delete (not yourself)", %{conn: conn, users: u} do
      admin = token(u, "admin")
      name = "new#{System.unique_integer([:positive])}"
      body = %{"username" => name, "password" => "secret-password", "roles" => ["viewer"]}

      assert json_response(call(conn, :post, "/api/v1/users", admin, body), 201)["user"][
               "username"
             ] == name

      assert call(conn, :post, "/api/v1/users", admin, body).status == 409

      assert call(conn, :post, "/api/v1/users", admin, %{
               body
               | "roles" => ["root"],
                 "username" => "x"
             }).status == 422

      assert call(conn, :delete, "/api/v1/users/#{u["admin"]}", admin).status == 422
      # Open pages of the user must not go on with what they had.
      SvmmWeb.Endpoint.subscribe(SvmmWeb.UserAuth.topic(name))

      assert call(conn, :patch, "/api/v1/users/#{name}", admin, %{"roles" => ["viewer"]}).status ==
               200

      assert_received %Phoenix.Socket.Broadcast{event: "disconnect"}
      assert call(conn, :delete, "/api/v1/users/#{name}", admin).status == 204
      assert_received %Phoenix.Socket.Broadcast{event: "disconnect"}
      assert call(conn, :get, "/api/v1/users/#{name}", admin).status == 404
    end

    test "users: a password needs at least 8 characters, as in the pages", %{conn: conn, users: u} do
      admin = token(u, "admin")
      name = "short#{System.unique_integer([:positive])}"
      on_exit(fn -> Svmm.Auth.delete_user(name) end)
      body = %{"username" => name, "password" => "1234567"}

      resp = call(conn, :post, "/api/v1/users", admin, body)
      assert inspect(json_response(resp, 422)["error"]) =~ "needs at least 8 characters"
      refute Svmm.Auth.get_user(name)

      body = %{body | "password" => "12345678"}
      assert call(conn, :post, "/api/v1/users", admin, body).status == 201

      path = "/api/v1/users/#{name}"
      assert call(conn, :patch, path, admin, %{"password" => "7654321"}).status == 422
      assert {:ok, _} = Svmm.Auth.authenticate(%{"username" => name, "password" => "12345678"})
      assert call(conn, :patch, path, admin, %{"roles" => ["viewer"]}).status == 200
    end

    test "tokens: created once, listed without the secret, capped by your role", %{
      conn: conn,
      users: u
    } do
      op = token(u, "power_user")
      resp = call(conn, :post, "/api/v1/tokens", op, %{"name" => "ci", "role" => "viewer"})
      %{"token" => t, "secret" => secret} = json_response(resp, 201)
      assert String.starts_with?(secret, "svmm_")
      assert call(conn, :get, "/api/v1/me", secret).status == 200

      listed = json_response(call(conn, :get, "/api/v1/tokens", op), 200)["tokens"]
      assert Enum.any?(listed, &(&1["id"] == t["id"]))
      refute inspect(listed) =~ secret

      assert call(conn, :post, "/api/v1/tokens", op, %{"name" => "x", "role" => "admin"}).status ==
               403

      assert call(conn, :post, "/api/v1/tokens", op, %{"name" => ""}).status == 422

      assert call(conn, :delete, "/api/v1/tokens/#{t["id"]}", op).status == 204
      assert call(conn, :get, "/api/v1/me", secret).status == 401
    end

    test "someone else's token is not yours to revoke", %{conn: conn, users: u} do
      {:ok, _secret, theirs} = Tokens.create(u["viewer"], %{name: "v", role: "viewer"})

      assert call(conn, :delete, "/api/v1/tokens/#{theirs.id}", token(u, "power_user")).status ==
               404

      assert call(conn, :delete, "/api/v1/tokens/#{theirs.id}", token(u, "admin")).status == 204
    end
  end

  describe "audit" do
    test "writes and refusals are recorded; reads are not", %{conn: conn, users: u} = ctx do
      admin = token(u, "admin")
      op = token(u, "power_user")

      call(conn, :get, "/api/v1/vms", admin)
      call(conn, :post, "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}/actions/force_stop", op)
      call(conn, :delete, "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}", token(u, "viewer"))
      call(conn, :get, "/api/v1/vms", nil)

      entries = json_response(call(conn, :get, "/api/v1/audit", admin), 200)["entries"]
      actions = Enum.map(entries, & &1["action"])

      assert "vm.force_stop" in actions
      assert "vm.delete" in actions
      refute Enum.any?(entries, &(&1["action"] == "http.get" and &1["outcome"] == "ok"))

      denied = Enum.find(entries, &(&1["action"] == "vm.delete"))
      assert denied["outcome"] == "denied"
      assert denied["actor"] == u["viewer"]
      assert denied["via"] == "token"
      assert denied["status"] == 403

      anonymous = Enum.find(entries, &(&1["actor"] == nil))
      assert anonymous["outcome"] == "denied"
      assert anonymous["status"] == 401

      only =
        json_response(call(conn, :get, "/api/v1/audit?outcome=denied&action=vm.", admin), 200)[
          "entries"
        ]

      assert Enum.all?(only, &(&1["outcome"] == "denied"))
    end

    test "requests without a token are counted together, whatever they ask for", %{conn: conn} do
      before = length(Svmm.Audit.list(limit: 10_000))

      for n <- 1..30 do
        # All the addresses of one IPv6 network.
        conn = %{conn | remote_ip: {0x2001, 0xDB8, 1, 2, 0, 0, 0, n}}

        assert call(conn, :get, "/api/v1/vms/#{String.duplicate("x", 5000)}/#{n}", nil).status ==
                 401

        assert call(conn, :post, "/api/v1/users", "svmm_wrong#{n}", %{}).status == 401
      end

      # 60 requests: the first and the tenth.
      assert [entry | _] = entries = Svmm.Audit.list(limit: 10_000)
      assert length(entries) == before + 2
      assert %{actor: nil, outcome: :denied, status: 401, detail: %{times: 10}} = entry
      assert String.length(entry.target) <= 200
    end

    test "secrets never reach the trail", %{conn: conn, users: u} do
      admin = token(u, "admin")

      call(conn, :post, "/api/v1/users", admin, %{
        "username" => "z#{System.unique_integer([:positive])}",
        "password" => "hunter2-long",
        "roles" => ["viewer"]
      })

      entries = json_response(call(conn, :get, "/api/v1/audit", admin), 200)["entries"]
      refute inspect(entries) =~ "hunter2-long"
      refute inspect(entries) =~ admin
    end
  end

  describe "fencing" do
    setup %{vm_a: vm} do
      on_exit(fn -> Svmm.Fencing.delete(vm.host) end)
      SvmmWeb.FencingStub.install()
      :ok
    end

    test "an admin configures it, reads the state and powers the host", %{
      conn: conn,
      users: u,
      vm_a: vm
    } do
      secret = token(u, "admin")
      base = "/api/v1/hosts/#{vm.host}/fencing"

      assert json_response(call(conn, :get, base, secret), 200) == %{"fencing" => nil}
      assert call(conn, :get, base <> "/power", secret).status == 409
      assert call(conn, :post, base <> "/power", secret, %{"action" => "off"}).status == 409

      body =
        json_response(
          call(conn, :put, base, secret, %{
            "kind" => "redfish",
            "address" => "bmc.example",
            "system" => "1",
            "username" => "root",
            "password" => "s3cret"
          }),
          200
        )

      assert %{"kind" => "redfish", "system" => "1", "password_set" => true} = body["fencing"]
      refute inspect(body) =~ "s3cret"
      refute inspect(json_response(call(conn, :get, base, secret), 200)) =~ "s3cret"

      # The stored password does not go to another controller.
      other = %{"kind" => "redfish", "address" => "other.example", "username" => "root"}
      assert call(conn, :put, base, secret, other).status == 422

      assert json_response(call(conn, :get, base <> "/power", secret), 200) == %{"power" => "on"}

      # This controller goes on saying that the host is on.
      power = fn action ->
        json_response(call(conn, :post, base <> "/power", secret, %{"action" => action}), 200)
      end

      assert %{"accepted" => true, "confirmed" => false, "message" => message} =
               power.("off")["power"]

      assert message =~ "last state: on"
      assert_receive {:redfish_reset, "ForceOff"}

      SvmmWeb.FencingStub.install("Off")

      assert power.("off")["power"] ==
               %{"action" => "off", "accepted" => true, "confirmed" => true}

      assert power.("on")["power"] == %{"action" => "on", "accepted" => true}

      assert call(conn, :post, base <> "/power", secret, %{"action" => "explode"}).status == 422

      assert call(conn, :put, base, secret, %{"kind" => "x", "address" => "-x y"}).status == 422

      # The audit trail names what was done, never the password.
      entries = json_response(call(conn, :get, "/api/v1/audit", secret), 200)["entries"]
      seen = for %{"action" => "fencing.off", "detail" => d} <- entries, do: d["confirmed"]
      assert true in seen and false in seen
      refute inspect(entries) =~ "s3cret"

      assert call(conn, :delete, base, secret).status == 204
      assert json_response(call(conn, :get, base, secret), 200) == %{"fencing" => nil}
    end

    test "an address that is not valid is not kept in the audit trail", ctx do
      %{conn: conn, users: u, vm_a: vm} = ctx
      base = "/api/v1/hosts/#{vm.host}/fencing"

      # Refused for the address, and refused for the role.
      for {role, status} <- [{"admin", 422}, {"viewer", 403}] do
        settings = %{"kind" => "redfish", "address" => "https://root:s3cret@bmc.example"}
        assert call(conn, :put, base, token(u, role), settings).status == status
      end

      entries = Enum.filter(Svmm.Audit.list(action: "fencing.configure"), &(&1.target == vm.host))
      assert [%{detail: %{"address" => "(not valid)"}} | _] = entries
      refute inspect(entries) =~ "s3cret"
    end

    test "only an admin may use it", %{conn: conn, users: u, vm_a: vm} do
      base = "/api/v1/hosts/#{vm.host}/fencing"

      for role <- ["viewer", "power_user"] do
        secret = token(u, role)
        assert call(conn, :get, base, secret).status == 403
        assert call(conn, :put, base, secret, %{"kind" => "redfish"}).status == 403
        assert call(conn, :post, base <> "/power", secret, %{"action" => "off"}).status == 403
      end

      refute_received {:redfish_reset, _}
    end

    test "an unreachable controller is a 502", %{conn: conn, users: u, vm_a: vm} do
      secret = token(u, "admin")
      base = "/api/v1/hosts/#{vm.host}/fencing"

      call(conn, :put, base, secret, %{
        "kind" => "ipmi",
        "address" => "10.0.0.1",
        "username" => "root",
        "password" => "pw"
      })

      Application.put_env(:svmm, :fencing_ipmitool, nil)
      on_exit(fn -> Application.delete_env(:svmm, :fencing_ipmitool) end)

      resp = call(conn, :get, base <> "/power", secret)
      assert resp.status == 502
      assert json_response(resp, 502)["error"]["message"] =~ "ipmitool"
    end
  end

  describe "origin and adoption" do
    setup do
      on_exit(fn ->
        for {key, _v, _vsn} <- Enum.to_list(EKV.scan(:svmm_cluster, "workloads/")),
            do: EKV.delete(:svmm_cluster, key)
      end)
    end

    test "VMs show their origin, can be filtered by it, and adopted", %{
      conn: conn,
      users: u,
      vm_a: vm
    } do
      secret = token(u, "power_user")

      all = json_response(call(conn, :get, "/api/v1/vms", secret), 200)["vms"]
      assert [%{"origin" => "external", "origin_source" => nil}] = all

      external = json_response(call(conn, :get, "/api/v1/vms?origin=external", secret), 200)
      assert length(external["vms"]) == 1

      assert json_response(call(conn, :get, "/api/v1/vms?origin=managed", secret), 200)["vms"] ==
               []

      path = "/api/v1/vms/#{vm.agent}/#{vm.uuid}/adopt"
      assert call(conn, :post, path, token(u, "viewer")).status == 403

      adopted = json_response(call(conn, :post, path, secret), 200)
      assert %{"origin" => "managed", "origin_source" => "adopted"} = adopted["vm"]

      assert call(conn, :post, path, secret).status == 409
      assert call(conn, :post, "/api/v1/vms/#{vm.agent}/nope/adopt", secret).status == 404

      entries =
        json_response(call(conn, :get, "/api/v1/audit", token(u, "admin")), 200)["entries"]

      assert Enum.any?(entries, &(&1["action"] == "vm.adopt"))
    end

    test "a VM of another cluster cannot be adopted, and a cluster adopts its own", %{
      conn: conn,
      users: u,
      a: a,
      vm_b: other
    } do
      secret = token(u, "power_user")

      assert call(conn, :post, "/api/v1/vms/#{other.agent}/#{other.uuid}/adopt", secret).status ==
               404

      assert call(conn, :post, "/api/v1/clusters/#{a.id}/adopt", token(u, "viewer")).status == 403

      assert json_response(call(conn, :post, "/api/v1/clusters/#{a.id}/adopt", secret), 200) ==
               %{"adopted" => 1}

      assert json_response(call(conn, :post, "/api/v1/clusters/#{a.id}/adopt", secret), 200) ==
               %{"adopted" => 0}

      assert call(conn, :post, "/api/v1/clusters/nope/adopt", secret).status == 404
    end
  end

  describe "snapshots, autostart and undefine" do
    @qcow2 "<domain><name>vm-a</name><uuid>%UUID%</uuid><devices>" <>
             "<disk type='file' device='disk'><driver name='qemu' type='qcow2'/><source file='/images/a.qcow2'/><target dev='vda'/></disk>" <>
             "</devices></domain>"

    defp modify(ctx, extra) do
      v = ctx.vm_a

      send_event(
        v.agent,
        :vm,
        Map.merge(
          %{
            change: :modified,
            uuid: v.uuid,
            name: v.name,
            state: :running,
            vcpus: 1,
            memory_bytes: 1024,
            persistent: true,
            xml: String.replace(@qcow2, "%UUID%", v.uuid)
          },
          extra
        )
      )
    end

    defp snapshot(name, parent \\ "", kind \\ "internal"),
      do: %{
        name: name,
        parent: parent,
        description: "",
        state: "shutoff",
        created_at: DateTime.utc_now(),
        current: false,
        kind: kind,
        memory: false
      }

    defp vm_path(ctx), do: "/api/v1/vms/#{ctx.vm_a.agent}/#{ctx.vm_a.uuid}"

    test "take a snapshot: 202, sent to the VM's agent, and refused early when it cannot be",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      path = vm_path(ctx) <> "/snapshots"

      # The VM of the setup has a disk without a qcow2 driver: raw, so no internal snapshot.
      # A running VM: an internal snapshot needs its memory, and says so before the disks.
      body = json_response(call(conn, :post, path, secret, %{"name" => "s1"}), 409)
      assert body["error"]["code"] == "invalid_state"
      assert body["error"]["message"] =~ "includes its memory"

      body =
        json_response(call(conn, :post, path, secret, %{"name" => "s1", "memory" => true}), 409)

      assert body["error"]["code"] == "invalid_state"
      assert body["error"]["message"] =~ "qcow2"
      refute_received {:sent, _, %{action: :create_snapshot}}

      modify(ctx, %{})

      resp =
        call(conn, :post, path, secret, %{
          "name" => "s1",
          "description" => "before upgrade",
          "memory" => true,
          "quiesce" => true
        })

      assert %{"command" => %{"id" => id}} = json_response(resp, 202)

      assert_receive {:sent, agent,
                      %{
                        id: ^id,
                        action: :create_snapshot,
                        params: %{
                          name: "s1",
                          description: "before upgrade",
                          kind: :internal,
                          memory: true,
                          quiesce: true
                        }
                      }}

      assert agent == ctx.vm_a.agent

      # External needs no qcow2 disks.
      assert call(conn, :post, path, secret, %{"kind" => "external"}).status == 202
      assert_receive {:sent, _, %{action: :create_snapshot, params: %{kind: :external}}}

      # A memory snapshot needs a running VM.
      modify(ctx, %{state: :shutoff})
      body = json_response(call(conn, :post, path, secret, %{"memory" => true}), 409)
      assert body["error"]["message"] =~ "running"

      # The request itself is checked.
      assert call(conn, :post, path, secret, %{"kind" => "weird"}).status == 422
      assert call(conn, :post, path, secret, %{"memory" => "yes"}).status == 422
      assert call(conn, :post, path, secret, %{"name" => "-bad"}).status == 422
    end

    test "a host that cannot snapshot is refused with the reason",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      modify(ctx, %{})

      send_event(ctx.vm_a.agent, :registration, %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        proto_version: "0.14.0",
        host: %{
          uuid: ctx.vm_a.host,
          hostname: "kvm",
          os: %{},
          cpu_model: "x",
          cpu_count: 1,
          capabilities: %{domain: %{disk_snapshot: false, external_snapshot: false}}
        }
      })

      body =
        json_response(call(conn, :post, vm_path(ctx) <> "/snapshots", secret, %{}), 409)

      assert body["error"]["message"] == Svmm.Capabilities.reason(:snapshots)

      assert call(conn, :post, vm_path(ctx) <> "/snapshots/x/revert", secret, %{}).status == 409
    end

    test "revert and delete need an existing, internal snapshot", %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      modify(ctx, %{snapshot_count: 3})

      send_event(ctx.vm_a.agent, :vm_snapshots, %{
        vm_uuid: ctx.vm_a.uuid,
        snapshots: [snapshot("base"), snapshot("child", "base"), snapshot("ext", "", "external")]
      })

      base = vm_path(ctx) <> "/snapshots/base"

      assert call(conn, :post, base <> "/revert", secret, %{"start" => true}).status == 202

      assert_receive {:sent, _,
                      %{
                        action: :revert_snapshot,
                        params: %{name: "base", start: true, force: false}
                      }}

      assert call(conn, :delete, base, secret, %{"with_children" => true}).status == 202

      assert_receive {:sent, _,
                      %{
                        action: :delete_snapshot,
                        params: %{name: "base", with_children: true, children_only: false}
                      }}

      assert call(conn, :delete, vm_path(ctx) <> "/snapshots/nope", secret).status == 422
      assert call(conn, :post, vm_path(ctx) <> "/snapshots/ext/revert", secret, %{}).status == 409
      assert call(conn, :post, base <> "/revert", secret, %{"start" => "yes"}).status == 422

      listed = json_response(call(conn, :get, vm_path(ctx) <> "/snapshots", secret), 200)
      assert ["base", "child", "ext"] = Enum.map(listed["snapshots"], & &1["name"]) |> Enum.sort()
    end

    test "autostart is set for a persistent VM only", %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      path = vm_path(ctx) <> "/autostart"
      modify(ctx, %{})

      assert call(conn, :put, path, secret, %{"autostart" => true}).status == 202
      assert_receive {:sent, _, %{action: :set_autostart, params: %{autostart: true}}}

      assert call(conn, :put, path, secret, %{}).status == 422
      assert call(conn, :put, path, secret, %{"autostart" => "on"}).status == 422

      modify(ctx, %{persistent: false})
      assert call(conn, :put, path, secret, %{"autostart" => true}).status == 409
    end

    test "undefine needs a shut-off VM by default and only removes the definition",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      path = vm_path(ctx) <> "/undefine"
      modify(ctx, %{})

      assert call(conn, :post, path, secret, %{}).status == 409
      refute_received {:sent, _, %{action: :undefine_vm}}

      modify(ctx, %{state: :shutoff})
      assert call(conn, :post, path, secret, %{"remove_nvram" => true}).status == 202

      assert_receive {:sent, _,
                      %{
                        action: :undefine_vm,
                        params: %{
                          require_shutoff: true,
                          remove_nvram: true,
                          remove_snapshot_metadata: false
                        }
                      }}

      modify(ctx, %{state: :running})
      assert call(conn, :post, path, secret, %{"require_shutoff" => false}).status == 202
      assert_receive {:sent, _, %{action: :undefine_vm, params: %{require_shutoff: false}}}
    end

    test "a viewer and another cluster's user cannot, and every request is audited",
         %{conn: conn, users: u} = ctx do
      modify(ctx, %{})
      viewer = token(u, "viewer")
      op = token(u, "power_user")
      admin = token(u, "admin")

      for {method, suffix} <- [
            {:post, "/snapshots"},
            {:post, "/snapshots/x/revert"},
            {:delete, "/snapshots/x"},
            {:put, "/autostart"},
            {:post, "/undefine"}
          ] do
        assert call(conn, method, vm_path(ctx) <> suffix, viewer, %{"autostart" => true}).status ==
                 403

        other = "/api/v1/vms/#{ctx.vm_b.agent}/#{ctx.vm_b.uuid}" <> suffix
        assert call(conn, method, other, op, %{"autostart" => true}).status == 404
      end

      assert call(conn, :post, vm_path(ctx) <> "/snapshots", op, %{
               "name" => "audited",
               "memory" => true
             }).status ==
               202

      entries = json_response(call(conn, :get, "/api/v1/audit?action=vm.snapshot", admin), 200)
      assert Enum.any?(entries["entries"], &(&1["action"] == "vm.snapshot_create"))
    end

    test "deleting a VM that has snapshots deletes them and, by default, their files",
         %{conn: conn, users: u} = ctx do
      secret = token(u, "power_user")
      modify(ctx, %{snapshot_count: 2})

      assert call(conn, :delete, vm_path(ctx), secret).status == 202
      assert_receive {:sent, _, %{action: :delete_vm, params: %{remove_snapshot_files: true}}}

      assert call(conn, :delete, vm_path(ctx), secret, %{"remove_snapshot_files" => false}).status ==
               202

      assert_receive {:sent, _, %{action: :delete_vm, params: %{remove_snapshot_files: false}}}

      modify(ctx, %{snapshot_count: 0})
      assert call(conn, :delete, vm_path(ctx), secret).status == 202
      assert_receive {:sent, _, %{action: :delete_vm, params: %{remove_snapshot_files: false}}}
    end
  end
end
