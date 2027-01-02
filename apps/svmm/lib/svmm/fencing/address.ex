defmodule Svmm.Fencing.Address do
  @moduledoc """
  The address of a management controller (BMC): a host name or an IP, with an optional port, and
  for Redfish an optional `http://` or `https://` before it. An IPv6 address goes in brackets
  when a port follows: `[2001:db8::1]:623`.
  """

  @type t :: %{scheme: String.t() | nil, host: String.t(), port: 1..65_535 | nil}

  @doc """
  Splits an address. The host never starts with a dash, so an option parser cannot take it for a
  flag, and an IPv6 host comes without its brackets.
  """
  @spec parse(String.t()) :: {:ok, t()} | :error
  def parse("https://" <> rest), do: parse(rest, "https")
  def parse("http://" <> rest), do: parse(rest, "http")
  def parse(address) when is_binary(address), do: parse(address, nil)

  @doc "The base URL of the controller, HTTPS unless the address says otherwise."
  @spec url(t()) :: String.t()
  def url(%{scheme: scheme, host: host, port: port}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    "#{scheme || "https"}://#{host}#{port && ":#{port}"}"
  end

  @doc """
  What the audit trail keeps of an address someone typed. One that is not valid may have a
  password in it (`https://root:secret@bmc`), so its text is not kept.
  """
  @spec for_audit(term()) :: String.t()
  def for_audit(address) do
    text = if is_binary(address), do: String.trim(address), else: ""
    if parse(text) == :error, do: "(not valid)", else: text
  end

  defp parse(rest, scheme) do
    with {:ok, host, port} <- split(rest),
         {:ok, port} <- port(port) do
      {:ok, %{scheme: scheme, host: host, port: port}}
    end
  end

  defp split(rest) do
    if ipv6?(rest) do
      {:ok, rest, nil}
    else
      split_port(rest)
    end
  end

  defp split_port(rest) do
    case Regex.run(
           ~r/\A(?:\[([^\]]+)\]|([A-Za-z0-9][A-Za-z0-9.\-]{0,252}))(?::(\d{1,5}))?\z/,
           rest
         ) do
      [_, "", name | port] -> {:ok, name, List.first(port)}
      [_, ip | port] -> if ipv6?(ip), do: {:ok, ip, List.last(port)}, else: :error
      nil -> :error
    end
  end

  # No zone (`%eth0`): it means nothing in a URL.
  defp ipv6?(text) do
    Regex.match?(~r/\A[0-9A-Fa-f:.]+\z/, text) and
      match?({:ok, _}, text |> String.to_charlist() |> :inet.parse_ipv6strict_address())
  end

  defp port(nil), do: {:ok, nil}

  defp port(text) do
    case String.to_integer(text) do
      port when port in 1..65_535 -> {:ok, port}
      _ -> :error
    end
  end
end
