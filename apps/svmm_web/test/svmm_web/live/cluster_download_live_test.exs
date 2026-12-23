defmodule SvmmWeb.ClusterDownloadLiveTest do
  @moduledoc """
  Downloading an ISO or an image from the cluster page: a shared pool is one entry and the server
  picks a connected host that has it; a local pool is listed under its host.
  """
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

    {:ok, cluster} = Inventory.create_cluster("Lab")
    {:ok, cluster: cluster}
  end

  defp host(agent, uuid, cluster, pools) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: :system,
        user: "",
        agent_version: "0.2.0",
        host: %{uuid: uuid, hostname: "kvm-" <> uuid, os: %{}, cpu_model: "x", cpu_count: 4}
      }
    })

    Ingress.handle(%Event{
      kind: :host_resources,
      agent_id: agent,
      received_at: DateTime.utc_now(),
      payload: %{networks: [], pools: pools, devices: [], interfaces: []}
    })

    :ok = Inventory.assign_host(uuid, cluster.id)
  end

  defp pool(name, extra \\ %{}) do
    Map.merge(
      %{
        name: name,
        uuid: "u-" <> name,
        active: true,
        persistent: true,
        autostart: true,
        type: "netfs",
        path: "/mnt/" <> name,
        source: "10.144.72.40:/HANAonKVM/SVMM",
        capacity_bytes: 16_000_000_000_000,
        allocation_bytes: 11_000_000_000_000,
        available_bytes: 5_000_000_000_000,
        volume_count: 0
      },
      extra
    )
  end

  defp local(name), do: pool(name, %{type: "dir", source: "", path: "/var/lib/libvirt/" <> name})

  defp download(view, target) do
    view
    |> form("#cluster-image-download-form", %{
      "image" => %{
        "target" => target,
        "format" => "iso",
        "name" => "leap.iso",
        "url" => "https://download.opensuse.org/leap.iso",
        "sha256" => String.duplicate("a", 64)
      }
    })
    |> render_submit()
  end

  test "a shared pool is one entry, a local pool one per host", %{conn: conn, cluster: cluster} do
    host("agent-a", "a", cluster, [pool("svmm-nfs"), local("images")])
    host("agent-b", "b", cluster, [pool("nfs-b"), local("images")])

    {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")

    options = view |> element("#cluster-image-download-target") |> render()
    # the NFS pool is the same storage under two names: once
    assert length(Regex.scan(~r/shared by/, options)) == 1
    assert options =~ "shared by kvm-a, kvm-b; the download runs on kvm-a"
    assert options =~ "local to kvm-a"
    assert options =~ "local to kvm-b"
  end

  test "a download into a shared pool goes to one connected host that has it",
       %{conn: conn, cluster: cluster} do
    host("agent-a", "a", cluster, [pool("svmm-nfs")])
    host("agent-b", "b", cluster, [pool("svmm-nfs")])

    {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")
    download(view, "shared:netfs:10.144.72.40:/hanaonkvm/svmm")

    assert_receive {:sent, "agent-a", %{action: :change_volume, params: params}}
    assert %{op: :download, pool: "svmm-nfs", name: "leap.iso", format: "iso"} = params
    refute_received {:sent, "agent-b", _}
    assert render(view) =~ "Download sent to kvm-a"
  end

  test "a host that has the pool inactive is passed over", %{conn: conn, cluster: cluster} do
    host("agent-a", "a", cluster, [pool("svmm-nfs", %{active: false})])
    host("agent-b", "b", cluster, [pool("svmm-nfs")])

    {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")
    assert has_element?(view, "#cluster-image-download-target", "the download runs on kvm-b")

    download(view, "shared:netfs:10.144.72.40:/hanaonkvm/svmm")

    assert_receive {:sent, "agent-b", %{action: :change_volume}}
    refute_received {:sent, "agent-a", _}
  end

  test "a local pool is downloaded on its own host", %{conn: conn, cluster: cluster} do
    host("agent-a", "a", cluster, [local("images")])
    host("agent-b", "b", cluster, [local("images")])

    {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")
    download(view, "local:agent-b:images")

    assert_receive {:sent, "agent-b", %{action: :change_volume, params: %{pool: "images"}}}
    refute_received {:sent, "agent-a", _}
  end

  test "a target the server does not offer is refused", %{conn: conn, cluster: cluster} do
    host("agent-a", "a", cluster, [pool("svmm-nfs")])
    {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")

    render_hook(view, "image_download", %{
      "image" => %{"target" => "local:agent-z:images", "name" => "x.iso", "format" => "iso"}
    })

    refute_received {:sent, _, _}
    assert render(view) =~ "That storage pool cannot take a download."
  end

  test "only an administrator gets the form, and the event is refused for others",
       %{conn: conn, cluster: cluster} do
    host("agent-a", "a", cluster, [pool("svmm-nfs")])
    %{conn: conn} = log_in_as(conn, ["power_user"], [cluster.id])

    {:ok, view, _} = live(conn, ~p"/clusters/#{cluster.id}")
    refute has_element?(view, "#cluster-image-download")

    render_hook(view, "image_download", %{
      "image" => %{"target" => "shared:netfs:10.144.72.40:/hanaonkvm/svmm", "name" => "x.iso"}
    })

    refute_received {:sent, _, _}
  end
end
