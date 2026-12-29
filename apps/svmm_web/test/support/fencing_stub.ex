defmodule SvmmWeb.FencingStub do
  @moduledoc """
  A Req adapter that answers like a Redfish BMC, for the tests of the fencing screens.

  `install/1` points `Svmm.Fencing` at it: `power_state` is what `PowerState` says, and each
  reset received is sent to the test process as `{:redfish_reset, "ForceOff"}` and
  `{:redfish_system, "1"}`. `systems` are the
  ids of the computer systems it lists.
  """

  def install(power_state \\ "On", systems \\ ["1"]) do
    pid = self()
    Application.put_env(:svmm, :fencing_req_options, adapter: __MODULE__)
    Application.put_env(:svmm, :fencing_stub, {pid, power_state, systems})

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:svmm, :fencing_req_options)
      Application.delete_env(:svmm, :fencing_stub)
    end)
  end

  def run(request) do
    {pid, power_state, systems} = Application.fetch_env!(:svmm, :fencing_stub)

    response =
      case {request.method, request.url.path} do
        {:get, "/redfish/v1/Systems"} ->
          %{"Members" => Enum.map(systems, &%{"@odata.id" => "/redfish/v1/Systems/" <> &1})}

        {:get, "/redfish/v1/Systems/" <> _id} ->
          %{"PowerState" => power_state}

        {:post, "/redfish/v1/Systems/" <> rest} ->
          [id, "Actions", "ComputerSystem.Reset"] = String.split(rest, "/")
          %{"ResetType" => type} = request.body |> IO.iodata_to_binary() |> Jason.decode!()
          send(pid, {:redfish_reset, type})
          send(pid, {:redfish_system, id})
          %{}
      end

    {request, %Req.Response{status: 200, body: response}}
  end
end
