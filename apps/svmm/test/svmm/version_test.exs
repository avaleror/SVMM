defmodule Svmm.VersionTest do
  use ExUnit.Case, async: true

  alias Svmm.Version

  test "the server supports agents of its own minor version and the one before" do
    assert Version.support("0.8.0", "0.8.0") == :supported
    assert Version.support("0.8.3", "0.8.0") == :supported
    assert Version.support("v0.7.4", "0.8.1") == :supported
    assert Version.support("0.6.2", "0.8.0") == :older
    assert Version.support("0.9.0", "0.8.0") == :newer
    assert Version.support("1.0.0", "0.8.0") == :newer
    assert Version.support("0.9.0", "1.0.0") == :older
  end

  test "a build that is not a release, or no version, is unknown" do
    for agent <- ["7b770dd-dirty", "", nil, "dev"],
        do: assert(Version.support(agent, "0.8.0") == :unknown)

    assert Version.support("0.8.0", "unknown") == :unknown
    assert Version.support("0.8.0-rc1", "0.8.0") == :supported
  end

  test "only a version that is not supported has something to say" do
    assert Version.note(:supported) == nil
    assert Version.note(:unknown) == nil
    assert Version.note(:older) =~ "upgrade the agent"
    assert Version.note(:newer) =~ "upgrade the server"
  end

  test "the server knows its own version" do
    assert Version.server() =~ ~r/^\d+\.\d+/
  end
end
