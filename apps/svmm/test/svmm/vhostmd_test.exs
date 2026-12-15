defmodule Svmm.VhostmdTest do
  use ExUnit.Case, async: true

  alias Svmm.Vhostmd

  @ok %{
    installed: true,
    active: true,
    virtio_transport: true,
    channel_path: "/var/run/libvirt/qemu/channel",
    libvirt_channel_dir: "/run/libvirt/qemu/channel"
  }

  defp host(v), do: %{capabilities: if(v, do: %{vhostmd: v}, else: %{})}

  test "ready, with /var/run and /run the same place" do
    assert Vhostmd.status(host(@ok)) == :ready
    assert Vhostmd.usable?(host(@ok))
    assert Vhostmd.problem(host(@ok)) == nil
    assert Vhostmd.status(host(%{@ok | channel_path: "/run/libvirt/qemu/channel/"})) == :ready
  end

  test "not ready, and why, most basic reason first" do
    assert {:not_ready, :not_installed, _} =
             Vhostmd.status(host(%{@ok | installed: false, active: false}))

    assert {:not_ready, :not_running, _} = Vhostmd.status(host(%{@ok | active: false}))

    assert {:not_ready, :no_virtio_transport, text} =
             Vhostmd.status(host(%{@ok | virtio_transport: false}))

    assert text =~ "vhostmd.conf"

    wrong = %{@ok | channel_path: "/var/lib/libvirt/qemu/channel/target"}
    assert {:not_ready, :channel_path, text} = Vhostmd.status(host(wrong))
    assert text =~ "/var/lib/libvirt/qemu/channel/target" and text =~ "/run/libvirt/qemu/channel"
    refute Vhostmd.usable?(host(wrong))
    assert Vhostmd.problem(host(wrong)) == text
  end

  test "no VM with a channel has run yet: what can be checked is enough" do
    assert Vhostmd.status(host(%{@ok | libvirt_channel_dir: ""})) == :ready
  end

  test "an agent that does not report it is unknown, and usable" do
    assert Vhostmd.status(host(nil)) == :unknown
    assert Vhostmd.status(%{}) == :unknown
    assert Vhostmd.usable?(host(nil))
    assert Vhostmd.problem(host(nil)) == nil
  end
end
