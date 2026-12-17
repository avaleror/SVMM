defmodule Svmm.Grpc.TLS do
  @moduledoc """
  Mutual TLS of the agent channel.

  With TLS on (the default; `GRPC_TLS=false` is for development only) the listener presents
  the server certificate and **requires** a client certificate signed by the private CA,
  TLS 1.3 only. The agent's identity is then the common name of its certificate: the server
  refuses events whose CloudEvent `source` names anyone else (see `Svmm.Grpc.AgentServer`),
  so an agent cannot speak for another one.

  Settings: `GRPC_TLS_CERT`, `GRPC_TLS_KEY` and `GRPC_TLS_CA` (default `/etc/svmm/pki/server.crt`,
  `server.key` and `ca.crt`).
  """

  require Logger

  @doc """
  The credential for the listener: `{:ok, nil}` for plain gRPC (when TLS is off), a credential,
  or `{:error, message}` when the files are missing or unreadable.
  """
  @spec credential(map()) :: {:ok, GRPC.Credential.t() | nil} | {:error, String.t()}
  def credential(config) do
    if Svmm.Config.grpc_tls?(config) do
      config |> Svmm.Config.grpc_tls_files() |> tls_files()
    else
      Logger.warning(
        "The agent channel has no TLS (GRPC_TLS=false): anyone who can reach the port can " <>
          "claim any agent identity. Development only."
      )

      {:ok, nil}
    end
  end

  defp tls_files(files) do
    case Enum.reject(files, fn {_name, path} -> readable?(path) end) do
      [] -> {:ok, tls_credential(files)}
      missing -> {:error, missing_files_message(missing)}
    end
  end

  defp tls_credential(files) do
    GRPC.Credential.new(
      ssl: [
        certfile: to_charlist(files.cert),
        keyfile: to_charlist(files.key),
        cacertfile: to_charlist(files.ca),
        verify: :verify_peer,
        fail_if_no_peer_cert: true,
        versions: [:"tlsv1.3"]
      ]
    )
  end

  defp missing_files_message(missing) do
    "the agent channel needs TLS but these files cannot be read: " <>
      Enum.map_join(missing, ", ", fn {name, path} -> "#{name} (#{path})" end) <>
      ". Set GRPC_TLS_CERT, GRPC_TLS_KEY and GRPC_TLS_CA, or GRPC_TLS=false for development."
  end

  @doc """
  Who the peer of `stream` is by its certificate: `{:ok, name}`, `:none` on a plain
  connection, or `:invalid` when the certificate has no usable common name.
  """
  @spec peer_identity(GRPC.Server.Stream.t()) :: {:ok, String.t()} | :none | :invalid
  def peer_identity(%{adapter: adapter, payload: payload}) do
    case adapter.get_cert(payload) do
      der when is_binary(der) ->
        case common_name(der) do
          nil -> :invalid
          name -> {:ok, name}
        end

      _ ->
        :none
    end
  end

  @doc "The subject common name of a DER certificate, or `nil`."
  @spec common_name(binary()) :: String.t() | nil
  def common_name(der) do
    {:OTPCertificate, {:OTPTBSCertificate, _, _, _, _, _, {:rdnSequence, rdns}, _, _, _, _}, _, _} =
      :public_key.pkix_decode_cert(der, :otp)

    Enum.find_value(List.flatten(rdns), fn
      {:AttributeTypeAndValue, {2, 5, 4, 3}, value} -> to_name(value)
      _ -> nil
    end)
  rescue
    _ -> nil
  end

  defp to_name({:utf8String, v}), do: non_empty(v)
  defp to_name({:printableString, v}), do: non_empty(to_string(v))
  defp to_name(v) when is_binary(v), do: non_empty(v)
  defp to_name(v) when is_list(v), do: non_empty(to_string(v))
  defp to_name(_), do: nil

  defp non_empty(""), do: nil
  defp non_empty(v), do: v

  defp readable?(path) do
    match?({:ok, _}, File.read(path))
  end
end
