defmodule Svmm.Fencing do
  @moduledoc """
  Fencing: powering a host off, on or back on through its management controller (BMC), without
  the host's cooperation. It is what you need when a host stopped answering and its VMs must be
  started elsewhere, and the one case where a VM must not run on two hosts at once.

  It is done by the server, over the network, with Redfish (`Svmm.Fencing.Redfish`) or IPMI
  (`Svmm.Fencing.IPMI`); nothing goes through the agent, which may be the thing that failed.
  SVMM does not decide when to fence: an operator does, and every call is audited by the caller.

  The settings of a host are kept in EKV at `fencing/<host_uuid>`, apart from the topology. The
  password is stored encrypted (`Svmm.Fencing.Secret`) and never returned.
  """

  alias Svmm.Fencing.{Address, IPMI, Redfish, Secret}

  @ekv :svmm_cluster
  @prefix "fencing/"
  @kinds ~w(redfish ipmi)
  @actions [:on, :off, :reset, :cycle]

  # How long `power/2` waits for a host to be off, and how often it asks, in milliseconds.
  # Replaceable with `config :svmm, :fencing_confirm` (the tests do not wait that long).
  @confirm [timeout: 30_000, interval: 2_000]
  @no_answer {:error, {:unreachable, "no answer in time"}}

  @type settings :: %{
          kind: String.t(),
          address: String.t(),
          system: String.t(),
          username: String.t(),
          verify_tls: boolean(),
          password_set: boolean(),
          updated_at: String.t()
        }

  @typedoc "What the controller said last about a host that was not seen off."
  @type last_answer :: {:ok, :on | String.t()} | {:error, term()}

  @doc "The power actions."
  @spec actions() :: [atom()]
  def actions, do: @actions

  @doc "The kinds of controller."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The settings of a host without its password, or `nil`."
  @spec get(String.t()) :: settings() | nil
  def get(host_uuid) do
    case stored(host_uuid) do
      nil -> nil
      entry -> public(entry)
    end
  end

  @doc """
  Saves the settings of a host: `kind` (`redfish` or `ipmi`), `address`, `system`, `username`,
  `password` and `verify_tls`. An empty `password` keeps the one stored, so the form does not have
  to ask for it again, unless `kind` or `address` changes or the certificate is no longer
  checked: a password goes only to the controller it was written for. `system` is the Redfish id
  of the computer system of this host; it is only needed when the controller has several (IPMI has
  none, so it is not kept there). When it is not given and the address is the same, the stored one
  stays; an empty one clears it. Answers the field errors when something is not valid.
  """
  @spec put(String.t(), map()) :: {:ok, settings()} | {:error, %{atom() => String.t()}}
  def put(host_uuid, attrs) when is_binary(host_uuid) and is_map(attrs) do
    previous = stored(host_uuid)

    kind = text(attrs, "kind")
    address = text(attrs, "address")
    parsed = Address.parse(address)
    system = system(kind, attrs, address, previous)
    username = text(attrs, "username")
    verify_tls = verify_tls(attrs)
    password = Map.get(attrs, "password") || Map.get(attrs, :password) || ""

    errors =
      %{}
      |> validate(:kind, kind in @kinds, "must be one of #{Enum.join(@kinds, ", ")}")
      |> validate(
        :address,
        parsed != :error,
        "must be a host name or IP, with an optional port ([IPv6]:port)"
      )
      |> validate(
        :address,
        kind != "ipmi" or not match?({:ok, %{scheme: "" <> _}}, parsed),
        "must not be a URL for ipmi"
      )
      |> validate(
        :system,
        is_binary(system) and String.length(system) <= 255,
        "must be the id of a system, up to 255 characters"
      )
      |> validate(:username, username != "", "is required")
      |> validate_password(password, previous, {kind, address, verify_tls})

    if errors == %{} do
      entry = %{
        kind: kind,
        address: address,
        system: system,
        username: username,
        password: if(password == "", do: previous.password, else: Secret.encrypt(password)),
        verify_tls: verify_tls,
        updated_at: DateTime.utc_now() |> DateTime.to_iso8601()
      }

      :ok = EKV.put(@ekv, @prefix <> host_uuid, entry)
      {:ok, public(entry)}
    else
      {:error, errors}
    end
  end

  @doc "Forgets the settings of a host."
  @spec delete(String.t()) :: :ok
  def delete(host_uuid), do: EKV.delete(@ekv, @prefix <> host_uuid)

  @doc "The power state of a host, asked of its controller."
  @spec status(String.t()) :: {:ok, :on | :off | String.t()} | {:error, term()}
  def status(host_uuid) do
    with {:ok, backend, cfg} <- connect(host_uuid), do: backend.status(cfg)
  end

  @doc """
  Powers a host: one of `actions/0`. `:off` and `:reset` are hard: the host does not shut down
  cleanly.

  A controller accepts an action before it is done. So `:off` then waits, up to 30 seconds more,
  until the controller says that the host is off: `{:ok, :confirmed}`. After `{:ok, {:unconfirmed, _}}`
  the host may still run, and its VMs must not be started elsewhere.
  """
  @spec power(String.t(), atom()) ::
          :ok | {:ok, :confirmed | {:unconfirmed, last_answer()}} | {:error, term()}
  def power(host_uuid, :off) do
    # The system is chosen once: another one that is off must not confirm this power off.
    with {:ok, backend, cfg} <- connect(host_uuid),
         {:ok, cfg} <- backend.resolve(cfg),
         :ok <- backend.power(cfg, :off) do
      {:ok, confirm_off(backend, cfg)}
    end
  end

  def power(host_uuid, action) when action in @actions do
    with {:ok, backend, cfg} <- connect(host_uuid), do: backend.power(cfg, action)
  end

  def power(_host_uuid, _action), do: {:error, :invalid_action}

  @doc "A sentence for an error of `status/1` or `power/2`."
  @spec describe(term()) :: String.t()
  def describe(:not_configured), do: "no fencing is configured for this host"
  def describe(:password_unreadable), do: "the stored password cannot be read: enter it again"
  # Saved by an older release, which checked less.
  def describe(:address_invalid), do: "the stored address is not valid: enter it again"
  def describe(:unauthorized), do: "the controller refused the user name or password"
  def describe(:ipmitool_missing), do: "ipmitool is not installed on the server"
  def describe(:invalid_action), do: "unknown action"

  def describe({:unconfirmed, last}) do
    "the controller accepted the power off, but the host was not seen off " <>
      "(#{last_answer(last)}): do not start its VMs elsewhere until it is"
  end

  def describe({:http, status}), do: "the controller answered HTTP #{status}"
  def describe({:unreachable, message}), do: "the controller cannot be reached: #{message}"
  def describe({:ipmitool, message}), do: "ipmitool failed: #{message}"
  def describe({:unexpected, message}), do: message

  def describe({:several_systems, ids}),
    do: "the controller has several systems (#{list(ids)}): set the one of this host"

  def describe({:unknown_system, id, ids}),
    do: "the controller has no system #{id} (it has #{list(ids)})"

  def describe(other), do: inspect(other)

  # --- internals ---

  defp last_answer({:ok, state}), do: "last state: #{String.slice(to_string(state), 0, 64)}"
  defp last_answer({:error, reason}), do: describe(reason)

  # A failed answer does not end the wait: the controller may be busy with the power off.
  defp confirm_off(backend, cfg) do
    confirm = Application.get_env(:svmm, :fencing_confirm, @confirm)
    deadline = now() + confirm[:timeout]
    confirm_off(backend, cfg, confirm[:interval], deadline, @no_answer)
  end

  defp confirm_off(backend, cfg, interval, deadline, last) do
    # One question has its own, longer time limits: here it may not go past the deadline. When it
    # is cut, the answer before it is still the last one.
    task = Task.async(fn -> backend.status(cfg) end)

    case Task.yield(task, max(deadline - now(), 0)) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, :off}} -> :confirmed
      {:ok, answer} -> ask_again(backend, cfg, interval, deadline, answer)
      _ -> {:unconfirmed, last}
    end
  end

  defp ask_again(backend, cfg, interval, deadline, last) do
    if now() + interval < deadline do
      Process.sleep(interval)
      confirm_off(backend, cfg, interval, deadline, last)
    else
      {:unconfirmed, last}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # The ids come from the controller: show a few, not a page of them.
  defp list(ids) do
    shown = ids |> Enum.take(8) |> Enum.map_join(", ", &String.slice(&1, 0, 64))
    if length(ids) > 8, do: shown <> ", ...", else: shown
  end

  defp connect(host_uuid) do
    with %{} = entry <- stored(host_uuid) || {:error, :not_configured},
         {:ok, address} <- Address.parse(entry.address) |> or_error(:address_invalid),
         {:ok, password} <- Secret.decrypt(entry.password) |> or_error(:password_unreadable) do
      cfg = %{
        address: address,
        # Settings saved by an older release have no system.
        system: Map.get(entry, :system, ""),
        username: entry.username,
        password: password,
        verify_tls: entry.verify_tls
      }

      {:ok, backend(entry.kind), cfg}
    end
  end

  defp or_error({:ok, _} = ok, _reason), do: ok
  defp or_error(:error, reason), do: {:error, reason}

  defp backend("redfish"), do: Redfish
  defp backend("ipmi"), do: IPMI

  defp stored(host_uuid), do: EKV.get(@ekv, @prefix <> host_uuid)

  defp public(entry) do
    entry
    |> Map.take([:kind, :address, :username, :verify_tls, :updated_at])
    |> Map.put(:system, Map.get(entry, :system, ""))
    |> Map.put(:password_set, entry.password != "")
  end

  # Without a new password the stored one stays, but only to go where it went before, as safely.
  defp validate_password(errors, "", nil, _new), do: Map.put(errors, :password, "is required")

  defp validate_password(errors, "", previous, {kind, address, verify_tls}) do
    validate(
      errors,
      :password,
      previous.kind == kind and previous.address == address and
        (verify_tls or not previous.verify_tls),
      "must be entered again for a new kind or address, or to stop checking the certificate"
    )
  end

  defp validate_password(errors, _password, _previous, _new), do: errors

  defp text(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, String.to_existing_atom(key)) do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end

  # A client that does not know the field must not clear it.
  defp system("ipmi", _attrs, _address, _previous), do: ""

  defp system(_kind, attrs, address, previous) do
    case Map.get(attrs, "system", Map.get(attrs, :system, :not_given)) do
      :not_given when is_map(previous) and previous.address == address ->
        Map.get(previous, :system, "")

      none when none in [:not_given, nil] ->
        ""

      value when is_binary(value) ->
        String.trim(value)

      other ->
        other
    end
  end

  # The certificate is checked unless the operator turns it off: many BMCs only have one they
  # generated themselves.
  defp verify_tls(attrs) do
    case Map.get(attrs, "verify_tls", Map.get(attrs, :verify_tls)) do
      value when value in [false, "false", "off", "0"] -> false
      _ -> true
    end
  end

  defp validate(errors, _field, true, _message), do: errors
  defp validate(errors, field, false, message), do: Map.put(errors, field, message)
end
