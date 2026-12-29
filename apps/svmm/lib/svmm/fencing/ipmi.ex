defmodule Svmm.Fencing.IPMI do
  @moduledoc """
  Power control through IPMI over LAN, by running `ipmitool` (it has to be installed on the
  server: SVMM does not bundle an IPMI client).

  The password is given to `ipmitool` in the environment (`-E`), not on its command line, where
  every user of the machine could read it with `ps`. The address is checked before it becomes an
  argument, so it cannot be taken for an option.
  """

  alias Svmm.Fencing.Address

  @timeout 15_000

  @subcommands %{on: "on", off: "off", reset: "reset", cycle: "cycle"}

  @type config :: %{address: Address.t(), username: String.t(), password: String.t()}

  @doc "Nothing to choose: an IPMI controller has one system."
  @spec resolve(config()) :: {:ok, config()}
  def resolve(cfg), do: {:ok, cfg}

  @doc "The power state, `:on`, `:off` or the text `ipmitool` printed."
  @spec status(config()) :: {:ok, :on | :off | String.t()} | {:error, term()}
  def status(cfg) do
    with {:ok, out} <- run(cfg, "status") do
      case Regex.run(~r/power is (\w+)/i, out) do
        [_, state] -> {:ok, state_of(state, out)}
        _ -> {:ok, String.trim(out)}
      end
    end
  end

  defp state_of(state, out) do
    case String.downcase(state) do
      "on" -> :on
      "off" -> :off
      _ -> String.trim(out)
    end
  end

  @doc "Sends `:on`, `:off` (hard), `:reset` (hard) or `:cycle`."
  @spec power(config(), :on | :off | :reset | :cycle) :: :ok | {:error, term()}
  def power(cfg, action) when is_map_key(@subcommands, action) do
    with {:ok, _out} <- run(cfg, Map.fetch!(@subcommands, action)), do: :ok
  end

  defp run(cfg, subcommand) do
    case executable() do
      nil ->
        {:error, :ipmitool_missing}

      path ->
        args =
          ["-I", "lanplus", "-H", cfg.address.host] ++
            port(cfg.address) ++
            ["-U", cfg.username, "-E", "chassis", "power", subcommand]

        task =
          Task.async(fn ->
            runner().(path, args, env: [{"IPMI_PASSWORD", cfg.password}], stderr_to_stdout: true)
          end)

        case Task.yield(task, @timeout) || Task.shutdown(task, :brutal_kill) do
          {:ok, {out, 0}} -> {:ok, out}
          {:ok, {out, _code}} -> {:error, {:ipmitool, String.trim(out)}}
          _ -> {:error, {:unreachable, "ipmitool did not answer in #{div(@timeout, 1000)} s"}}
        end
    end
  end

  # `ipmitool` does not read a port in the host.
  defp port(%{port: nil}), do: []
  defp port(%{port: port}), do: ["-p", Integer.to_string(port)]

  # Replaceable by the tests.
  defp executable do
    case Application.fetch_env(:svmm, :fencing_ipmitool) do
      {:ok, value} -> value
      :error -> System.find_executable("ipmitool")
    end
  end

  defp runner, do: Application.get_env(:svmm, :fencing_ipmi_runner, &System.cmd/3)
end
