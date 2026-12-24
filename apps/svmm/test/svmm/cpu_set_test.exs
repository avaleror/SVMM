defmodule Svmm.CpuSetTest do
  use ExUnit.Case, async: true

  alias Svmm.CpuSet

  test "reads CPUs and ranges, sorted and without repeats" do
    assert CpuSet.parse("4") == {:ok, [4]}
    assert CpuSet.parse("4-7") == {:ok, [4, 5, 6, 7]}
    assert CpuSet.parse(" 8 , 0-2, 1 ") == {:ok, [0, 1, 2, 8]}
  end

  test "exclusions only when allowed" do
    assert CpuSet.parse("0-7,^3", exclusions: true) == {:ok, [0, 1, 2, 4, 5, 6, 7]}
    assert CpuSet.parse("^3,0-4", exclusions: true) == {:ok, [0, 1, 2, 4]}
    assert CpuSet.parse("0-7,^3") == :error
  end

  test "what is not a cpuset is an error, not an empty set" do
    for bad <- ["", ",", "a", "1-", "-1", "3-1", "1-2-3", "1,,2", "0-8192", nil, 4, "^"] do
      assert CpuSet.parse(bad, exclusions: true) == :error, inspect(bad)
    end
  end

  test "limits: length, parts and CPU numbers" do
    assert {:ok, list} = CpuSet.parse("0-8191")
    assert length(list) == 8192
    assert CpuSet.parse(Enum.map_join(1..513, ",", &to_string/1)) == :error
    assert CpuSet.parse(String.duplicate("1,", 3_000)) == :error
  end

  test "wide, repeated ranges take no time" do
    text = Enum.map_join(1..500, ",", fn _ -> "0-8191" end)
    {micros, result} = :timer.tc(fn -> CpuSet.parse(text, exclusions: true) end)
    assert {:ok, list} = result
    assert length(list) == 8192
    assert micros < 200_000
  end
end
