defmodule Svmm.VmDevicesTest do
  use ExUnit.Case, async: true

  alias Svmm.VmDevices

  @xml """
  <domain type='kvm'>
    <name>web</name>
    <devices>
      <disk type='file' device='disk'>
        <driver name='qemu' type='qcow2'/>
        <source file='/var/lib/libvirt/images/web.qcow2'/>
        <target dev='vda' bus='virtio'/>
      </disk>
      <disk type='file' device='cdrom'>
        <driver name='qemu' type='raw'/>
        <source file='/isos/fedora.iso'/>
        <target dev='sda' bus='sata'/>
        <readonly/>
      </disk>
      <disk type='volume' device='disk'>
        <source pool='default' volume='data.img'/>
        <target dev='vdb' bus='virtio'/>
      </disk>
      <disk type='network' device='disk'>
        <source protocol='rbd' name='pool/img'/>
        <target dev='vdc' bus='virtio'/>
      </disk>
      <disk type='block' device='disk'><source dev='/dev/sdb'/><target dev='vdd'/></disk>
      <interface type='network'>
        <mac address='52:54:00:aa:bb:cc'/>
        <source network='default'/>
        <model type='virtio'/>
        <target dev='vnet3'/>
      </interface>
      <interface type='bridge'><mac address='52:54:00:00:00:01'/><source bridge='br0'/><link state='down'/></interface>
      <interface type='user'><mac address='52:54:00:00:00:02'/></interface>
    </devices>
  </domain>
  """

  test "reads the shared directories and the disk driver options" do
    xml =
      "<domain><devices><disk type='file' device='disk'><driver type='raw' cache='none' discard='unmap' io='native'/>" <>
        "<source file='/a'/><target dev='vda'/></disk>" <>
        "<filesystem type='mount'><driver type='virtiofs'/><source dir='/srv/d'/><target dir='d'/><readonly/></filesystem></devices></domain>"

    assert {:ok, %{disks: [%{cache: "none", discard: "unmap", io: "native"}], filesystems: [fs]}} =
             VmDevices.parse(xml)

    assert fs == %{driver: "virtiofs", source: "/srv/d", target: "d", readonly?: true}
  end

  test "reads the disks" do
    assert {:ok, %{disks: [vda, cdrom, volume, rbd, block]}} = VmDevices.parse(@xml)

    assert vda == %{
             cache: "",
             discard: "",
             io: "",
             device: "disk",
             target: "vda",
             bus: "virtio",
             format: "qcow2",
             source: "/var/lib/libvirt/images/web.qcow2",
             type: "file",
             readonly?: false,
             shareable?: false
           }

    assert %{device: "cdrom", bus: "sata", source: "/isos/fedora.iso", readonly?: true} = cdrom
    assert %{source: "default/data.img", format: ""} = volume
    assert %{source: "rbd://pool/img"} = rbd
    assert %{source: "/dev/sdb", bus: ""} = block
  end

  test "reads the interfaces" do
    assert {:ok, %{interfaces: [net, bridge, user]}} = VmDevices.parse(@xml)

    assert net == %{
             type: "network",
             mac: "52:54:00:aa:bb:cc",
             model: "virtio",
             source: "default",
             target: "vnet3",
             link: "up"
           }

    assert %{type: "bridge", source: "br0", model: "", link: "down"} = bridge
    assert %{type: "user", source: ""} = user
  end

  test "a domain without devices has none" do
    assert {:ok, %{disks: [], interfaces: []}} = VmDevices.parse("<domain/>")
  end

  test "bad input is an error, not a crash" do
    for bad <- ["", "<domain><devices>", "not xml", nil, 5] do
      assert {:error, :invalid_xml} = VmDevices.parse(bad)
    end
  end

  test "documents with a DTD or entities are refused" do
    bomb = ~s(<?xml version="1.0"?><!DOCTYPE d [<!ENTITY a "aaaa">]><domain>&a;</domain>)
    assert {:error, :invalid_xml} = VmDevices.parse(bomb)
  end

  describe "vnc_check/1" do
    test "an XML that cannot be read is not a safe one" do
      assert VmDevices.vnc_check("<domain><devices><graphics type='vnc' listen='0.0.0.0'/>") ==
               :unreadable

      assert VmDevices.vnc_check("not xml") == :unreadable
      assert VmDevices.vnc_check(nil) == :unreadable
      assert VmDevices.vnc_check(~s(<!DOCTYPE x><domain/>)) == :unreadable
    end

    test "says safe, or the address" do
      assert VmDevices.vnc_check("<domain/>") == :ok

      assert VmDevices.vnc_check(
               "<domain><devices><graphics type='vnc' listen='127.0.0.1'/></devices></domain>"
             ) == :ok

      assert VmDevices.vnc_check(
               "<domain><devices><graphics type='vnc' listen='0.0.0.0'/></devices></domain>"
             ) ==
               {:exposed, "0.0.0.0"}
    end

    test "the definitions an operator sends are checked with it" do
      assert {:error, "The VNC display could not be checked" <> _} =
               Svmm.VmActions.vnc_check("<domain>")

      assert {:error, "The VNC display listens on 0.0.0.0" <> _} =
               Svmm.VmActions.vnc_check(
                 "<domain><devices><graphics type='vnc' listen='0.0.0.0'/></devices></domain>"
               )

      assert :ok = Svmm.VmActions.vnc_check("<domain/>")
    end
  end

  describe "vnc_exposed/1" do
    defp vnc(attrs, inner \\ ""),
      do: "<domain><devices><graphics type='vnc' #{attrs}>#{inner}</graphics></devices></domain>"

    test "names an address the agent would refuse" do
      assert VmDevices.vnc_exposed(vnc("listen='0.0.0.0'")) == "0.0.0.0"

      assert VmDevices.vnc_exposed(vnc("", "<listen type='address' address='192.168.1.5'/>")) ==
               "192.168.1.5"
    end

    test "loopback, sockets and an unstated address are fine" do
      assert VmDevices.vnc_exposed(vnc("listen='127.0.0.1'")) == nil
      assert VmDevices.vnc_exposed(vnc("", "<listen type='address' address='::1'/>")) == nil
      assert VmDevices.vnc_exposed(vnc("", "<listen type='socket'/>")) == nil
      assert VmDevices.vnc_exposed(vnc("")) == nil
      assert VmDevices.vnc_exposed("<domain/>") == nil
      assert VmDevices.vnc_exposed("not xml") == nil
      assert VmDevices.vnc_exposed(nil) == nil
    end
  end
end
