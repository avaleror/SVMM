defmodule Svmm.VmActionsCloneTest do
  use ExUnit.Case, async: false

  alias Svmm.VmActions

  defp vm(attrs \\ %{}) do
    Map.merge(
      %{agent_id: "clone-agent-none", name: "web", alive?: true, effective_state: :shutoff},
      attrs
    )
  end

  test "a shut-off VM on an online host can be cloned under a free name" do
    assert VmActions.check_clone(vm(), "web-copy") == :ok
  end

  test "a running, paused or unreachable VM is refused" do
    for state <- [:running, :paused, :crashed, :unknown_host_offline] do
      assert {:error, {:conflict, _}} = VmActions.check_clone(vm(%{effective_state: state}), "c")
    end

    assert {:error, {:conflict, "The host is offline."}} =
             VmActions.check_clone(vm(%{alive?: false}), "c")
  end

  test "a VM with snapshots is refused" do
    assert {:error, {:conflict, message}} =
             VmActions.check_clone(vm(%{snapshot_count: 2}), "c")

    assert message =~ "2 snapshot(s)"
    assert VmActions.check_clone(vm(%{snapshot_count: 0}), "c") == :ok
  end

  test "a bad name is invalid" do
    for name <- ["", "has space", "-lead", String.duplicate("a", 65), "a/b"] do
      assert {:error, {:invalid, _}} = VmActions.check_clone(vm(), name)
    end
  end

  test "new_uuid makes version 4 UUIDs that differ" do
    a = VmActions.new_uuid()
    assert a =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
    refute a == VmActions.new_uuid()
  end
end
