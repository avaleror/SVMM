defmodule SvmmWeb.ConsoleSocketTest do
  use ExUnit.Case, async: false

  alias Svmm.Console
  alias SvmmWeb.ConsoleSocket

  setup do
    owner = "console-user-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    :ok = Svmm.Auth.EKVBackend.put_user(owner, "password123", ["viewer"])
    on_exit(fn -> EKV.delete(:svmm_cluster, "auth/users/" <> owner) end)

    {:ok, s} = Console.create(%{agent_id: "a", vm_uuid: "vm-1", owner: owner})
    on_exit(fn -> Console.close(s.id) end)
    {:ok, session: s, owner: owner}
  end

  defp logged_in_as(name), do: %{session: SvmmWeb.UserAuth.new_session(name)}

  test "refuses a connection without a login, or with an unknown user", %{owner: owner} do
    assert {:error, _} = ConsoleSocket.connect(%{params: %{"session" => "x"}, connect_info: %{}})

    assert {:error, _} =
             ConsoleSocket.connect(%{
               params: %{"session" => "x"},
               connect_info: logged_in_as("ghost-#{System.unique_integer([:positive])}")
             })

    assert {:error, _} =
             ConsoleSocket.connect(%{params: %{}, connect_info: logged_in_as(owner)})
  end

  test "attaches as the owner and relays bytes both ways", %{session: s, owner: owner} do
    assert {:ok, state} =
             ConsoleSocket.connect(%{
               params: %{"session" => s.id},
               connect_info: logged_in_as(owner)
             })

    assert {:ok, state} = ConsoleSocket.init(state)

    # The agent's side attaches (this test process plays it).
    assert {:ok, _} = Console.attach_agent(s.agent_key, self())

    # browser -> agent
    assert {:ok, ^state} = ConsoleSocket.handle_in({"RFB 003.008\n", opcode: :binary}, state)
    assert_receive {:console_data, _, "RFB 003.008\n"}

    # agent -> browser
    assert {:push, {:binary, "frame"}, ^state} =
             ConsoleSocket.handle_info({:console_data, s.id, "frame"}, state)

    # either side closing ends the socket
    assert {:stop, :normal, ^state} = ConsoleSocket.handle_info({:console_closed, s.id}, state)

    # text frames are not RFB
    assert {:stop, :normal, _} = ConsoleSocket.handle_in({"hi", opcode: :text}, state)

    # closing the browser ends the session for the agent
    ConsoleSocket.terminate(:closed, state)
    assert_receive {:console_closed, _}
  end

  test "another user cannot attach, and does not end the owner's session",
       %{session: s, owner: owner} do
    mallory = "mallory-" <> owner
    :ok = Svmm.Auth.EKVBackend.put_user(mallory, "password123", ["admin"])
    on_exit(fn -> EKV.delete(:svmm_cluster, "auth/users/" <> mallory) end)

    assert {:ok, state} =
             ConsoleSocket.connect(%{
               params: %{"session" => s.id},
               connect_info: logged_in_as(mallory)
             })

    assert {:ok, refused} = ConsoleSocket.init(state)
    assert_receive :refused
    assert {:stop, :normal, _} = ConsoleSocket.handle_info(:refused, refused)

    ConsoleSocket.terminate(:closed, refused)
    # The owner can still use it.
    assert {:ok, _} = Console.attach_browser(s.id, owner, self())
  end

  test "a change of the user before the socket hears of it ends the console", ctx do
    for change <- [%{password: "another-pass-1"}, %{roles: ["power_user"]}, %{clusters: ["c1"]}] do
      assert {:ok, state} =
               ConsoleSocket.connect(%{
                 params: %{"session" => ctx.session.id},
                 connect_info: logged_in_as(ctx.owner)
               })

      {:ok, _} = Svmm.Auth.update_user(ctx.owner, change)
      assert {:ok, %{attached?: false}} = ConsoleSocket.init(state)
      assert_receive :refused
    end
  end
end
