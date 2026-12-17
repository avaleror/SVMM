defmodule SvmmWeb.TuningTextTest do
  use ExUnit.Case, async: true

  alias SvmmWeb.TuningText

  test "pins go to text and back" do
    pins = [%{vcpu: 0, host_cpus: "4"}, %{vcpu: 1, host_cpus: "5-6,8"}]
    text = TuningText.format_pins(pins, :vcpu)
    assert text == "0=4; 1=5-6,8"

    assert TuningText.parse_pins(text, "vcpu") == [
             %{"vcpu" => "0", "host_cpus" => "4"},
             %{"vcpu" => "1", "host_cpus" => "5-6,8"}
           ]

    assert TuningText.parse_pins(nil, "vcpu") == []
    assert TuningText.parse_pins(" ; ", "vcpu") == []
    # An entry with no "=" is kept, with no number, for the checks to refuse.
    assert TuningText.parse_pins("4-5", "vcpu") == [%{"vcpu" => "", "host_cpus" => "4-5"}]
  end

  test "NUMA cells go to text and back" do
    cells = [
      %{id: 0, vcpus: "0-3", memory_bytes: 16 * 1_073_741_824, host_node: 0},
      %{id: 1, vcpus: "4-7", memory_bytes: 1_073_741_824, host_node: nil}
    ]

    text = TuningText.format_cells(cells)
    assert text == "0=0-3/16384/0; 1=4-7/1024"

    assert TuningText.parse_cells(text) == [
             %{"id" => "0", "vcpus" => "0-3", "memory_mib" => "16384", "host_node" => "0"},
             %{"id" => "1", "vcpus" => "4-7", "memory_mib" => "1024", "host_node" => ""}
           ]

    assert TuningText.parse_cells("nonsense") == [
             %{"id" => "", "vcpus" => "nonsense", "memory_mib" => "", "host_node" => ""}
           ]

    assert TuningText.parse_cells("0=1/2/3/4") |> hd() |> Map.get("id") == ""
    assert TuningText.parse_cells(nil) == []
  end
end
