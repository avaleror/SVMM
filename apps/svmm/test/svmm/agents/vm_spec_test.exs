defmodule Svmm.Agents.VmSpecTest do
  use ExUnit.Case, async: true

  alias Svmm.Agents.VmSpec

  @gib 1_073_741_824

  defp params(overrides \\ %{}),
    do: Map.merge(%{name: "web-1", memory_bytes: @gib, vcpus: 2}, overrides)

  test "applies defaults: new qcow2 disk of 10 GiB, BIOS, no source, consoles on" do
    assert {:ok, spec} = VmSpec.normalize(params())

    assert spec == %{
             name: "web-1",
             memory_bytes: @gib,
             vcpus: 2,
             os_variant: "",
             firmware: :bios,
             disk: %{kind: :new_qcow2, size_bytes: VmSpec.default_disk_size(), pool: "", path: ""},
             source: %{kind: :none, path: ""},
             network: "",
             vnc: true,
             serial: true,
             tuning: nil,
             uuid: "",
             host_devices: [],
             device_requests: []
           }
  end

  test "reads form strings" do
    assert {:ok, spec} =
             VmSpec.normalize(%{
               "name" => " db ",
               "memory_bytes" => "2147483648",
               "vcpus" => "4",
               "firmware" => "uefi",
               "disk_kind" => "existing",
               "disk_path" => "/images/db.img",
               "source_kind" => "iso",
               "source_path" => "/isos/a.iso",
               "vnc" => "false",
               "serial" => "on",
               "ignored" => "x"
             })

    assert %{name: "db", vcpus: 4, firmware: :uefi, vnc: false, serial: true} = spec
    assert spec.disk == %{kind: :existing, size_bytes: 0, pool: "", path: "/images/db.img"}
    assert spec.source == %{kind: :iso, path: "/isos/a.iso"}
    assert VmSpec.valid?(spec)
  end

  test "reports a message per bad field" do
    assert {:error, errors} =
             VmSpec.normalize(%{
               name: "bad name",
               memory_bytes: 1,
               vcpus: 0,
               os_variant: "no good!",
               network: "a b",
               pool: "x/y",
               source_kind: "iso",
               source_path: "relative.iso"
             })

    for field <- [:name, :memory_bytes, :vcpus, :os_variant, :network, :pool, :source_path] do
      assert is_binary(errors[field]), "#{field} should have an error: #{inspect(errors)}"
    end
  end

  test "an existing disk needs an absolute path without .." do
    for path <- ["", "rel.img", "/a/../b.img"] do
      assert {:error, %{disk_path: _}} =
               VmSpec.normalize(params(%{disk_kind: :existing, disk_path: path}))
    end
  end

  test "host devices and device requests" do
    base = %{name: "gpu", memory_bytes: 1_073_741_824, vcpus: 2}

    assert {:ok, %{host_devices: [], device_requests: []}} = VmSpec.normalize(base)

    assert {:ok, spec} =
             VmSpec.normalize(
               Map.merge(base, %{
                 "host_devices" => "0000:41:00.0, 0000:AF:00.1",
                 "device_requests" => [
                   %{"vendor_id" => "0x10DE", "product_id" => "", "count" => "2"}
                 ]
               })
             )

    assert spec.host_devices == ["0000:41:00.0", "0000:af:00.1"]
    assert spec.device_requests == [%{vendor_id: "10de", product_id: "", count: 2}]

    assert {:ok, %{host_devices: ["0000:41:00.0"]}} =
             VmSpec.normalize(Map.put(base, :host_devices, [%{address: "0000:41:00.0"}]))

    for bad <- [["41:00.0"], ["0000:41:00.0", "0000:41:00.0"], [7], List.duplicate("x", 9)] do
      assert {:error, %{host_devices: _}} = VmSpec.normalize(Map.put(base, :host_devices, bad))
    end

    for bad <- [[%{vendor_id: "nvidia"}], [%{vendor_id: "10de", count: 9}], ["10de"]] do
      assert {:error, %{device_requests: _}} =
               VmSpec.normalize(Map.put(base, :device_requests, bad))
    end
  end

  test "something must boot" do
    assert {:error, %{base: _}} = VmSpec.normalize(params(%{disk_kind: :none}))
    assert {:ok, _} = VmSpec.normalize(params(%{disk_kind: :none, source_kind: :pxe}))

    assert {:ok, _} =
             VmSpec.normalize(
               params(%{disk_kind: :none, source_kind: :iso, source_path: "/a.iso"})
             )
  end

  test "valid?/1 refuses anything that is not a good spec" do
    refute VmSpec.valid?(nil)
    refute VmSpec.valid?(%{})
    {:ok, spec} = VmSpec.normalize(params())
    assert VmSpec.valid?(spec)
    refute VmSpec.valid?(%{spec | name: ""})
  end

  test "the UUID is optional, lowercased, and a real one" do
    assert {:ok, %{uuid: ""}} = VmSpec.normalize(params())

    assert {:ok, %{uuid: "123e4567-e89b-12d3-a456-426614174000"} = spec} =
             VmSpec.normalize(params(%{uuid: " 123E4567-E89B-12D3-A456-426614174000 "}))

    assert VmSpec.valid?(spec)

    for bad <- [
          "nope",
          "123e4567e89b12d3a456426614174000",
          "00000000-0000-0000-0000-000000000000"
        ] do
      assert {:error, %{uuid: _}} = VmSpec.normalize(params(%{uuid: bad}))
    end
  end
end
