defmodule Svmm.Vhostmd do
  @moduledoc """
  Whether a host can serve host metrics to a VM that has the vhostmd channel, which SAP requires.
  The agent reports what it finds in `capabilities.vhostmd` (see the wiki page *SAP workloads*):
  the daemon is installed and running, its configuration has the virtio transport on, and it looks
  in the directory where libvirt makes the channel sockets.

  A host whose agent does not report it (an older agent, or a session connection) is `:unknown`;
  the scheduler gives it the benefit of the doubt, like other capabilities an agent did not say.
  """

  @type status :: :ready | {:not_ready, atom(), String.t()} | :unknown

  @doc "The status of `host` (a `Svmm.Inventory` host map)."
  @spec status(map()) :: status()
  def status(%{capabilities: %{vhostmd: %{} = v}}), do: check(v)
  def status(_host), do: :unknown

  @doc "True unless the host is known not to be ready."
  @spec usable?(map()) :: boolean()
  def usable?(host), do: match?(s when s in [:ready, :unknown], status(host))

  @doc "The reason a host is not ready, as a sentence; `nil` when it is ready or unknown."
  @spec problem(map()) :: String.t() | nil
  def problem(host) do
    case status(host) do
      {:not_ready, _reason, text} -> text
      _ -> nil
    end
  end

  defp check(%{installed: false}),
    do: {:not_ready, :not_installed, "vhostmd is not installed on this host."}

  defp check(%{active: false}),
    do: {:not_ready, :not_running, "The vhostmd service is not running."}

  defp check(%{virtio_transport: false}),
    do:
      {:not_ready, :no_virtio_transport,
       "vhostmd does not have the virtio transport on (see /etc/vhostmd/vhostmd.conf)."}

  defp check(%{channel_path: configured, libvirt_channel_dir: dir}) when dir not in [nil, ""] do
    if same_dir?(configured, dir),
      do: :ready,
      else:
        {:not_ready, :channel_path,
         "vhostmd looks for the channels in #{configured}, but libvirt makes them in #{dir}."}
  end

  # No VM with a channel has run yet, so the directory is unknown: what can be checked is fine.
  defp check(_v), do: :ready

  # /var/run is /run on every current system.
  defp same_dir?(a, b), do: normalize(a) == normalize(b)

  defp normalize(path) do
    path
    |> to_string()
    |> String.trim_trailing("/")
    |> String.replace_prefix("/var/run/", "/run/")
  end
end
