defmodule Svmm.FencingTest.Adapter do
  @moduledoc false
  # A Req adapter that answers with what the test put in the app env.
  def run(request) do
    handler = Application.fetch_env!(:svmm, :fencing_test_handler)
    {request, handler.(request)}
  end
end

defmodule Svmm.FencingTest do
  use ExUnit.Case, async: false

  alias Svmm.Fencing
  alias Svmm.Fencing.Secret

  @ekv :svmm_cluster

  setup do
    host = "fence-host-#{System.unique_integer([:positive])}"
    on_exit(fn -> Fencing.delete(host) end)
    {:ok, host: host}
  end

  defp attrs(extra \\ %{}) do
    Map.merge(
      %{
        "kind" => "redfish",
        "address" => "bmc.example:8443",
        "username" => "root",
        "password" => "hunter2"
      },
      extra
    )
  end

  describe "secret" do
    test "round-trips, and is different every time" do
      # Long enough that the random IV, tag and cipher text never contain it by chance
      # ("pw" did, about once in a hundred runs).
      plain = "correct-horse-battery-staple"
      a = Secret.encrypt(plain)
      assert {:ok, ^plain} = Secret.decrypt(a)
      assert a != Secret.encrypt(plain)
      refute a =~ plain
    end

    test "garbage and tampering are refused" do
      assert Secret.decrypt("nope") == :error
      assert Secret.decrypt(nil) == :error
      assert Secret.decrypt("v1.a.b.c") == :error

      "v1." <> rest = Secret.encrypt("pw")
      [iv, tag, cipher] = String.split(rest, ".")

      assert Secret.decrypt(
               Enum.join(["v1", iv, tag, Base.url_encode64("x", padding: false)], ".")
             ) == :error

      assert {:ok, "pw"} = Secret.decrypt(Enum.join(["v1", iv, tag, cipher], "."))
    end
  end

  describe "settings" do
    test "are stored without the password in clear, and read without it", %{host: host} do
      assert Fencing.get(host) == nil
      assert {:ok, %{kind: "redfish", password_set: true} = s} = Fencing.put(host, attrs())
      refute Map.has_key?(s, :password)
      assert Fencing.get(host) == s

      stored = EKV.get(@ekv, "fencing/" <> host)
      refute inspect(stored) =~ "hunter2"
    end

    test "an empty password keeps the stored one", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())
      before = EKV.get(@ekv, "fencing/" <> host).password

      assert {:ok, %{username: "other"}} =
               Fencing.put(host, attrs(%{"username" => "other", "password" => ""}))

      assert EKV.get(@ekv, "fencing/" <> host).password == before
    end

    test "a new address or kind, or no certificate check, needs the password again", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())
      before = EKV.get(@ekv, "fencing/" <> host)

      for change <- [
            %{"address" => "other.example"},
            %{"kind" => "ipmi"},
            %{"verify_tls" => "false"}
          ] do
        assert {:error, %{password: "must be entered again" <> _}} =
                 Fencing.put(host, attrs(Map.put(change, "password", "")))

        assert EKV.get(@ekv, "fencing/" <> host) == before
        assert {:ok, _} = Fencing.put(host, attrs(change))
        assert {:ok, _} = Fencing.put(host, attrs())
        EKV.put(@ekv, "fencing/" <> host, before)
      end
    end

    test "are validated", %{host: host} do
      assert {:error, errors} =
               Fencing.put(host, %{
                 "kind" => "telnet",
                 "address" => "-oProxy=x y",
                 "username" => ""
               })

      assert Map.keys(errors) |> Enum.sort() == [:address, :kind, :password, :username]

      assert {:error, %{address: _}} =
               Fencing.put(host, attrs(%{"kind" => "ipmi", "address" => "https://x"}))

      assert {:error, %{password: _}} = Fencing.put(host, attrs(%{"password" => ""}))
      assert Fencing.get(host) == nil
    end

    test "an address of an older release that is not valid is reported", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())
      entry = EKV.get(@ekv, "fencing/" <> host)
      :ok = EKV.put(@ekv, "fencing/" <> host, %{entry | address: "bmc:1:2"})
      assert {:error, :address_invalid = reason} = Fencing.power(host, :off)
      assert Fencing.describe(reason) =~ "enter it again"
    end

    test "delete forgets them", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())
      assert :ok = Fencing.delete(host)
      assert Fencing.get(host) == nil
      assert Fencing.status(host) == {:error, :not_configured}
    end

    test "a password sealed with another key is reported", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())
      entry = EKV.get(@ekv, "fencing/" <> host)
      :ok = EKV.put(@ekv, "fencing/" <> host, %{entry | password: "v1.x.y.z"})
      assert Fencing.status(host) == {:error, :password_unreadable}
    end
  end

  describe "redfish" do
    defp stub(fun) do
      test_pid = self()

      Application.put_env(:svmm, :fencing_req_options, adapter: Svmm.FencingTest.Adapter)

      Application.put_env(:svmm, :fencing_test_handler, fn request ->
        send(test_pid, {:req, request.method, request.url.path, request.body})
        fun.(request)
      end)

      on_exit(fn ->
        Application.delete_env(:svmm, :fencing_req_options)
        Application.delete_env(:svmm, :fencing_test_handler)
      end)
    end

    defp json(status, body), do: %Req.Response{status: status, body: body}

    test "reads the power state of the first system", %{host: host} do
      stub(fn
        %{url: %{path: "/redfish/v1/Systems"}} ->
          json(200, %{"Members" => [%{"@odata.id" => "/redfish/v1/Systems/1"}]})

        %{url: %{path: "/redfish/v1/Systems/1"}} ->
          json(200, %{"PowerState" => "On"})
      end)

      {:ok, _} = Fencing.put(host, attrs())
      assert Fencing.status(host) == {:ok, :on}
    end

    defp systems(ids),
      do: %{"Members" => Enum.map(ids, &%{"@odata.id" => "/redfish/v1/Systems/" <> &1})}

    defp stub_systems(body) do
      stub(fn
        %{url: %{path: "/redfish/v1/Systems"}} -> json(200, body)
        %{method: :get} -> json(200, %{"PowerState" => "On"})
        %{method: :post} -> json(204, "")
      end)
    end

    test "with several systems and none chosen, nothing is powered", %{host: host} do
      stub_systems(systems(["Blade1", "Blade2"]))
      {:ok, _} = Fencing.put(host, attrs())

      assert Fencing.power(host, :off) == {:error, {:several_systems, ["Blade1", "Blade2"]}}
      assert {:error, {:several_systems, _} = reason} = Fencing.status(host)
      assert Fencing.describe(reason) =~ "Blade1, Blade2"
      refute_received {:req, :post, _, _}
    end

    test "one system in the first page of a longer list is not enough", %{host: host} do
      stub_systems(
        Map.put(systems(["Blade1"]), "Members@odata.nextLink", "/redfish/v1/Systems?$skip=1")
      )

      {:ok, _} = Fencing.put(host, attrs())
      assert {:error, {:several_systems, ["Blade1"]}} = Fencing.power(host, :off)
      refute_received {:req, :post, _, _}
    end

    test "a system the controller lists without a path still counts", %{host: host} do
      stub_systems(%{"Members" => [%{"@odata.id" => "/redfish/v1/Systems/Blade1"}, %{}]})
      {:ok, _} = Fencing.put(host, attrs())
      assert {:error, {:several_systems, ["Blade1"]}} = Fencing.power(host, :off)
      refute_received {:req, :post, _, _}
    end

    test "the chosen system is the one powered", %{host: host} do
      stub_systems(systems(["Blade1", "Blade2"]))
      {:ok, settings} = Fencing.put(host, attrs(%{"system" => " Blade2 "}))
      assert settings.system == "Blade2"

      assert Fencing.status(host) == {:ok, :on}
      assert {:ok, _} = Fencing.power(host, :off)
      path = "/redfish/v1/Systems/Blade2/Actions/ComputerSystem.Reset"
      assert_received {:req, :post, ^path, _}
    end

    test "a chosen system the controller does not have is refused", %{host: host} do
      # Also when there is only one: the address may now be another machine.
      stub_systems(systems(["Blade1"]))
      {:ok, _} = Fencing.put(host, attrs(%{"system" => "Blade2"}))

      assert {:error, {:unknown_system, "Blade2", ["Blade1"]} = reason} =
               Fencing.power(host, :off)

      assert Fencing.describe(reason) =~ "no system Blade2"
      refute_received {:req, :post, _, _}
    end

    test "settings saved before there was a system still work", %{host: host} do
      stub_systems(systems(["1"]))
      {:ok, _} = Fencing.put(host, attrs())
      old = @ekv |> EKV.get("fencing/" <> host) |> Map.delete(:system)
      :ok = EKV.put(@ekv, "fencing/" <> host, old)

      assert Fencing.get(host).system == ""
      assert Fencing.power(host, :on) == :ok
    end

    test "a client that does not send the system does not clear it", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs(%{"system" => "Blade2"}))
      assert {:ok, %{system: "Blade2"}} = Fencing.put(host, attrs())
      assert {:ok, %{system: ""}} = Fencing.put(host, attrs(%{"system" => ""}))

      # Another controller: the old id says nothing there.
      {:ok, _} = Fencing.put(host, attrs(%{"system" => "Blade2"}))
      assert {:ok, %{system: ""}} = Fencing.put(host, attrs(%{"address" => "other.example"}))
    end

    test "a path that ends in a slash works", %{host: host} do
      stub_systems(systems(["1/"]))
      {:ok, _} = Fencing.put(host, attrs(%{"system" => "1"}))
      assert Fencing.power(host, :on) == :ok
      assert_received {:req, :post, "/redfish/v1/Systems/1/Actions/ComputerSystem.Reset", _}
    end

    test "a system is not kept for ipmi, and has a limit", %{host: host} do
      ipmi = attrs(%{"kind" => "ipmi", "address" => "10.0.0.9", "system" => "1"})
      assert {:ok, %{system: ""}} = Fencing.put(host, ipmi)

      long = attrs(%{"system" => String.duplicate("a", 256)})
      assert {:error, %{system: _}} = Fencing.put(host, long)
      assert {:error, %{system: _}} = Fencing.put(host, attrs(%{"system" => 1}))
    end

    test "a name that starts with http is not a URL", %{host: host} do
      test_pid = self()

      stub(fn request ->
        send(test_pid, {:url, URI.to_string(%{request.url | path: nil})})
        json(401, %{})
      end)

      {:ok, _} = Fencing.put(host, attrs(%{"address" => "httpbox:8443"}))
      assert Fencing.status(host) == {:error, :unauthorized}
      assert_received {:url, "https://httpbox:8443"}
    end

    test "sends the reset type for each action", %{host: host} do
      stub(fn
        %{method: :get} -> json(200, %{"Members" => [%{"@odata.id" => "/redfish/v1/Systems/1"}]})
        %{method: :post} -> json(204, "")
      end)

      {:ok, _} = Fencing.put(host, attrs())

      for {action, type} <- [
            on: "On",
            off: "ForceOff",
            reset: "ForceRestart",
            cycle: "PowerCycle"
          ] do
        refute match?({:error, _}, Fencing.power(host, action))

        assert_received {:req, :post, "/redfish/v1/Systems/1/Actions/ComputerSystem.Reset", body}
        assert IO.iodata_to_binary(body) =~ type
      end

      assert Fencing.power(host, :explode) == {:error, :invalid_action}
    end

    # A controller of one system: `answers` are what it says after the power off, the last one
    # again and again.
    defp stub_off(answers) do
      {:ok, agent} = Agent.start_link(fn -> answers end)

      stub(fn
        %{url: %{path: "/redfish/v1/Systems"}} ->
          json(200, systems(["1"]))

        %{method: :post} ->
          json(204, "")

        %{method: :get} ->
          Agent.get_and_update(agent, fn
            [last] -> {last, [last]}
            [next | rest] -> {next, rest}
          end)
      end)
    end

    defp state(state), do: json(200, %{"PowerState" => state})

    test "off waits until the host is off", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())
      stub_off([state("On"), json(503, %{}), state("PoweringOff"), state("Off")])

      assert Fencing.power(host, :off) == {:ok, :confirmed}
      # The power off is sent once.
      assert_received {:req, :post, _, _}
      refute_received {:req, :post, _, _}
    end

    test "off says so when the host is not seen off", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())

      stub_off([state("On")])
      assert {:ok, {:unconfirmed, {:ok, :on}} = result} = Fencing.power(host, :off)
      assert Fencing.describe(result) =~ "last state: on"

      stub_off([state(%{"odd" => true})])
      assert {:ok, {:unconfirmed, {:error, {:unexpected, _}}}} = Fencing.power(host, :off)

      stub_off([json(503, %{})])
      assert {:ok, {:unconfirmed, {:error, {:http, 503}}} = result} = Fencing.power(host, :off)
      assert Fencing.describe(result) =~ "HTTP 503"
    end

    test "a controller that hangs after the power off does not hold the caller", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())

      stub(fn
        %{method: :post} ->
          Application.put_env(:svmm, :fencing_test_handler, fn _ -> Process.sleep(:infinity) end)
          json(204, "")

        _ ->
          json(200, systems(["1"]))
      end)

      {micros, result} = :timer.tc(fn -> Fencing.power(host, :off) end)
      assert {:ok, {:unconfirmed, {:error, {:unreachable, _}}}} = result
      assert micros < 5_000_000
    end

    test "another system that is off does not confirm the power off", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())

      # After the power off the controller lists another system, and the first one still runs.
      {:ok, listed} = Agent.start_link(fn -> "1" end)

      stub(fn
        %{method: :post} ->
          Agent.update(listed, fn _ -> "2" end)
          json(204, "")

        %{url: %{path: "/redfish/v1/Systems"}} ->
          json(200, systems([Agent.get(listed, & &1)]))

        %{url: %{path: "/redfish/v1/Systems/1"}} ->
          state("On")

        %{url: %{path: "/redfish/v1/Systems/2"}} ->
          state("Off")
      end)

      assert Fencing.power(host, :off) == {:ok, {:unconfirmed, {:ok, :on}}}
      assert_received {:req, :post, "/redfish/v1/Systems/1/Actions/ComputerSystem.Reset", _}
      refute_received {:req, :get, "/redfish/v1/Systems/2", _}
    end

    test "a refused power off is an error, and nothing is awaited", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())

      stub(fn
        %{method: :post} -> json(400, %{})
        _ -> json(200, systems(["1"]))
      end)

      assert Fencing.power(host, :off) == {:error, {:http, 400}}
      refute_received {:req, :get, "/redfish/v1/Systems/1", _}
    end

    test "errors are told apart", %{host: host} do
      {:ok, _} = Fencing.put(host, attrs())

      stub(fn _ -> json(401, %{}) end)
      assert Fencing.status(host) == {:error, :unauthorized}

      stub(fn _ -> json(500, %{}) end)
      assert Fencing.status(host) == {:error, {:http, 500}}

      stub(fn _ -> json(200, %{"Members" => []}) end)
      assert {:error, {:unexpected, _}} = Fencing.status(host)

      stub(fn _ -> %Req.TransportError{reason: :econnrefused} end)
      assert {:error, {:unreachable, _}} = Fencing.status(host)

      for e <- [
            :unauthorized,
            {:http, 500},
            {:unreachable, "x"},
            :not_configured,
            :ipmitool_missing
          ] do
        assert is_binary(Fencing.describe(e))
      end
    end
  end

  describe "ipmi" do
    defp runner(fun) do
      test_pid = self()

      Application.put_env(:svmm, :fencing_ipmitool, "/usr/bin/ipmitool")

      Application.put_env(:svmm, :fencing_ipmi_runner, fn path, args, opts ->
        send(test_pid, {:ipmi, path, args, opts})
        fun.(args)
      end)

      on_exit(fn ->
        Application.delete_env(:svmm, :fencing_ipmitool)
        Application.delete_env(:svmm, :fencing_ipmi_runner)
      end)
    end

    test "status parses the answer and the password is not on the command line", %{host: host} do
      runner(fn _ -> {"Chassis Power is off\n", 0} end)
      {:ok, _} = Fencing.put(host, attrs(%{"kind" => "ipmi", "address" => "10.0.0.9"}))

      assert Fencing.status(host) == {:ok, :off}

      assert_received {:ipmi, "/usr/bin/ipmitool", args, opts}
      assert args == ~w(-I lanplus -H 10.0.0.9 -U root -E chassis power status)
      assert opts[:env] == [{"IPMI_PASSWORD", "hunter2"}]
      refute Enum.any?(args, &(&1 =~ "hunter2"))
    end

    test "the port is an option of ipmitool, not part of the host", %{host: host} do
      runner(fn _ -> {"Chassis Power is on\n", 0} end)

      for {address, target} <- [
            {"10.0.0.9:6230", ~w(-H 10.0.0.9 -p 6230)},
            {"httpbox:623", ~w(-H httpbox -p 623)},
            {"[2001:db8::1]:623", ~w(-H 2001:db8::1 -p 623)},
            {"2001:db8::1", ~w(-H 2001:db8::1)}
          ] do
        {:ok, _} = Fencing.put(host, attrs(%{"kind" => "ipmi", "address" => address}))
        assert Fencing.status(host) == {:ok, :on}
        assert_received {:ipmi, _, args, _}
        assert args == ~w(-I lanplus) ++ target ++ ~w(-U root -E chassis power status)
      end
    end

    test "power sends the subcommand, and a failure is an error", %{host: host} do
      runner(fn args ->
        if List.last(args) == "cycle", do: {"Error: no\n", 1}, else: {"ok", 0}
      end)

      {:ok, _} = Fencing.put(host, attrs(%{"kind" => "ipmi", "address" => "10.0.0.9"}))

      assert Fencing.power(host, :on) == :ok
      assert_received {:ipmi, _, args, _}
      assert List.last(args) == "on"

      assert Fencing.power(host, :cycle) == {:error, {:ipmitool, "Error: no"}}
    end

    test "off waits until the host is off", %{host: host} do
      {:ok, agent} = Agent.start_link(fn -> ["on", "off"] end)

      runner(fn args ->
        case List.last(args) do
          "status" ->
            state = Agent.get_and_update(agent, fn [s | rest] -> {s, rest ++ [s]} end)
            {"Chassis Power is #{state}\n", 0}

          "off" ->
            {"Chassis Power Control: Down/Off\n", 0}
        end
      end)

      {:ok, _} = Fencing.put(host, attrs(%{"kind" => "ipmi", "address" => "10.0.0.9"}))
      assert Fencing.power(host, :off) == {:ok, :confirmed}
    end

    test "without ipmitool it says so", %{host: host} do
      Application.put_env(:svmm, :fencing_ipmitool, nil)
      on_exit(fn -> Application.delete_env(:svmm, :fencing_ipmitool) end)
      {:ok, _} = Fencing.put(host, attrs(%{"kind" => "ipmi", "address" => "10.0.0.9"}))
      assert Fencing.status(host) == {:error, :ipmitool_missing}
    end
  end
end
