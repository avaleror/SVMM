defmodule SvmmWeb.Format do
  @moduledoc "Display helpers shared by the inventory pages."

  @doc "Bytes as GiB or MiB, for example `64.0 GiB`."
  @spec bytes(non_neg_integer() | nil) :: String.t()
  def bytes(nil), do: "-"
  def bytes(0), do: "-"

  def bytes(n) when n >= 1_073_741_824,
    do: :erlang.float_to_binary(n / 1_073_741_824, decimals: 1) <> " GiB"

  def bytes(n), do: :erlang.float_to_binary(n / 1_048_576, decimals: 0) <> " MiB"

  @doc "A percentage with one decimal, for example `12.3%`; `-` when unknown."
  @spec percent(number() | nil) :: String.t()
  def percent(nil), do: "-"
  def percent(p), do: :erlang.float_to_binary(p * 1.0, decimals: 1) <> "%"

  @doc "Relative time such as `12s ago`; `no contact yet` for nil (nothing heard since SVMM started)."
  @spec ago(DateTime.t() | nil, DateTime.t()) :: String.t()
  def ago(nil, _now), do: "no contact yet"

  def ago(%DateTime{} = at, %DateTime{} = now) do
    case max(DateTime.diff(now, at, :second), 0) do
      s when s < 60 -> "#{s}s ago"
      s when s < 3600 -> "#{div(s, 60)}m ago"
      s when s < 86_400 -> "#{div(s, 3600)}h ago"
      s -> "#{div(s, 86_400)}d ago"
    end
  end

  @doc "Seconds as `3d 4h`, `2h 5m` or `45s`."
  @spec duration(non_neg_integer()) :: String.t()
  def duration(s) when s >= 86_400, do: "#{div(s, 86_400)}d #{div(rem(s, 86_400), 3600)}h"
  def duration(s) when s >= 3600, do: "#{div(s, 3600)}h #{div(rem(s, 3600), 60)}m"
  def duration(s) when s >= 60, do: "#{div(s, 60)}m #{rem(s, 60)}s"
  def duration(s), do: "#{s}s"

  @doc "Human label for a VM state atom."
  @spec state_label(atom()) :: String.t()
  def state_label(:unknown_host_offline), do: "unknown (host offline)"
  def state_label(:unknown_session_closed), do: "unknown (session closed)"

  def state_label(state) when is_atom(state),
    do: state |> Atom.to_string() |> String.replace("_", " ")

  @doc "Connection type label."
  @spec connection_label(atom() | nil) :: String.t()
  def connection_label(:system), do: "system"
  def connection_label(:session), do: "session"
  def connection_label(_), do: "-"

  @doc """
  The agent version as shown: a release number gets a `v` ("0.3.0" is "v0.3.0"); a build from a
  commit ("7b770dd-dirty") is shown as it is. Agents that did not report one show "unknown".
  """
  @spec agent_version(String.t() | nil) :: String.t()
  def agent_version(version) when version in [nil, ""], do: "unknown"
  def agent_version("v" <> _ = version), do: version

  def agent_version(version) do
    if Regex.match?(~r/^\d+\.\d+/, version), do: "v" <> version, else: version
  end

  @doc """
  The agent version and, when this server does not support it, what to do: `v0.6.2 (older than
  this server supports: upgrade the agent)`.
  """
  @spec agent_version_note(String.t() | nil) :: String.t()
  def agent_version_note(version) do
    case version |> Svmm.Version.support() |> Svmm.Version.note() do
      nil -> agent_version(version)
      note -> "#{agent_version(version)} (#{note})"
    end
  end

  @doc "Host label: hostname, or the UUID when there is none."
  @spec host_name(map()) :: String.t()
  def host_name(%{hostname: name}) when name not in [nil, ""], do: name
  def host_name(%{uuid: uuid}), do: uuid
end
