defmodule Svmm.Version do
  @moduledoc """
  The version of this server, and whether an agent's version is one it supports.

  A server supports agents of its own minor version and the one before (`SVMM_ARCHITECTURE.md`
  24.2): server 0.8.x works with agents 0.8.x and 0.7.x. An agent that is older may lack commands
  the server sends; one that is newer may send what this server does not know yet. Nothing is
  refused because of it: the page only says so, so an operator can upgrade in the right order.
  """

  @type support :: :supported | :older | :newer | :unknown

  @doc "The version of this server, as in its `VERSION` file."
  @spec server() :: String.t()
  def server do
    case Application.spec(:svmm, :vsn) do
      nil -> "unknown"
      vsn -> to_string(vsn)
    end
  end

  @doc """
  Whether a server of version `server` supports an agent of version `agent`. A build that is not a
  release number ("7b770dd-dirty") or an agent that did not say is `:unknown`.
  """
  @spec support(String.t() | nil, String.t()) :: support()
  def support(agent, server \\ server()) do
    with {:ok, {major, minor}} <- parse(server),
         {:ok, {a_major, a_minor}} <- parse(agent) do
      compare({a_major, a_minor}, {major, minor})
    else
      _ -> :unknown
    end
  end

  defp compare({a_major, _}, {major, _}) when a_major < major, do: :older
  defp compare({a_major, _}, {major, _}) when a_major > major, do: :newer
  defp compare({_, a_minor}, {_, minor}) when a_minor > minor, do: :newer
  defp compare({_, a_minor}, {_, minor}) when a_minor < minor - 1, do: :older
  defp compare(_, _), do: :supported

  @doc "What to tell an operator about a support level; `nil` when there is nothing to say."
  @spec note(support()) :: String.t() | nil
  def note(:older), do: "older than this server supports: upgrade the agent"
  def note(:newer), do: "newer than this server: upgrade the server first"
  def note(_), do: nil

  defp parse(version) when is_binary(version) do
    case Regex.run(~r/\Av?(\d+)\.(\d+)(?:\.\d+)?(?:[-+].*)?\z/, version) do
      [_, major, minor] -> {:ok, {String.to_integer(major), String.to_integer(minor)}}
      _ -> :error
    end
  end

  defp parse(_), do: :error
end
