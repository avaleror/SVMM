defmodule Svmm.FloatingIpTest do
  use ExUnit.Case, async: true

  alias Svmm.{Config, FloatingIp}

  @ifaces [
    {~c"lo", [addr: {127, 0, 0, 1}]},
    {~c"eth0", [addr: {10, 0, 0, 2}, addr: {10, 0, 0, 5}, addr: {0xFE80, 0, 0, 0, 0, 0, 0, 1}]}
  ]

  defp config(extra \\ %{}), do: Map.merge(%{"NODE_ROLE" => "primary"}, extra)

  describe "Config.floating_ip/1" do
    test "reads and normalises an address" do
      assert Config.floating_ip(%{"FLOATING_IP" => " 10.0.0.5 "}) == "10.0.0.5"
      assert Config.floating_ip(%{"FLOATING_IP" => "fe80:0:0:0:0:0:0:1"}) == "fe80::1"
    end

    test "nothing, or not an address, is nil" do
      for value <- [nil, "", "lab.local", "10.0.0", "300.1.1.1"] do
        assert Config.floating_ip(%{"FLOATING_IP" => value}) == nil
      end
    end
  end

  describe "Config.problems/1" do
    @base %{
      "NODE_ROLE" => "primary",
      "NODE_NAME" => "primary@10.0.0.5",
      "SERVER_IP" => "10.0.0.5",
      "ERLANG_COOKIE" => String.duplicate("c", 32),
      "EKV_DATA_DIR" => "/var/lib/svmm/ekv"
    }

    test "a floating IP that is the primary's address is fine" do
      assert Config.problems(Map.put(@base, "FLOATING_IP", "10.0.0.5")) == []
      assert Config.problems(@base) == []
    end

    test "the primary must be known by the floating IP" do
      problems = Config.problems(Map.put(@base, "FLOATING_IP", "10.0.0.9"))
      assert Enum.any?(problems, &(&1 =~ "must be the same address"))
    end

    test "a floating IP that is not an address is a problem" do
      problems = Config.problems(Map.put(@base, "FLOATING_IP", "lab.local"))
      assert Enum.any?(problems, &(&1 =~ "must be an IPv4 or IPv6 address"))
    end

    test "a replica may carry the setting, to be promoted with the same file" do
      replica = Map.merge(@base, %{"NODE_ROLE" => "replica", "NODE_NAME" => "replica@10.0.0.2"})
      assert Config.problems(Map.put(replica, "FLOATING_IP", "10.0.0.5")) == []
    end
  end

  describe "verify/2" do
    test "without a floating IP nothing is checked" do
      assert FloatingIp.verify(config(), interfaces: []) == :skipped
    end

    test "the address is on an interface and nobody else answers" do
      parent = self()

      arping = fn iface, ip ->
        send(parent, {:arping, iface, ip})
        :free
      end

      assert FloatingIp.verify(config(%{"FLOATING_IP" => "10.0.0.5"}),
               interfaces: @ifaces,
               arping: arping
             ) == :ok

      assert_received {:arping, "eth0", "10.0.0.5"}
    end

    test "an address this machine does not hold refuses to start" do
      assert_raise RuntimeError, ~r/not on any interface.*svmm-promote take/s, fn ->
        FloatingIp.verify(config(%{"FLOATING_IP" => "10.0.0.9"}), interfaces: @ifaces)
      end
    end

    test "another machine answering for it refuses to start" do
      assert_raise RuntimeError, ~r/Another machine answers.*svmm-promote release/s, fn ->
        FloatingIp.verify(config(%{"FLOATING_IP" => "10.0.0.5"}),
          interfaces: @ifaces,
          arping: fn _, _ -> :duplicate end
        )
      end
    end

    test "a check that cannot be made only warns" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert FloatingIp.verify(config(%{"FLOATING_IP" => "10.0.0.5"}),
                   interfaces: @ifaces,
                   arping: fn _, _ -> {:unavailable, "arping is not installed"} end
                 ) == :ok
        end)

      assert log =~ "duplicate address check was not done"
    end

    test "IPv6 addresses are found too" do
      assert FloatingIp.interface_of("fe80::1", interfaces: @ifaces) == "eth0"
      assert FloatingIp.interface_of("10.9.9.9", interfaces: @ifaces) == nil
    end
  end
end
