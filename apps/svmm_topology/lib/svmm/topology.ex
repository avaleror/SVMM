defmodule Svmm.Topology do
  @moduledoc """
  The persistent topology of what SVMM manages, stored in EKV.

  This is the information worth recovering when SVMM goes down and comes back:
  which clusters exist, which hosts (and their hardware) belong to which cluster,
  which agent connections each host has, and which VMs are defined on them with
  their libvirt XML.

  It deliberately holds **no runtime information**: whether a host is alive, when
  it was last seen and the power state of a VM change constantly, are rebuilt from
  the agents after a restart, and live in the runtime layer of `:svmm`
  (`Svmm.Agents.Registry`, `Svmm.Agents.VmStates`). Because of that, a VM write
  that does not change the definition (for example only its power state) does not
  touch EKV.

  Model: `Cluster 1 -- 0..n Host 1 -- 1..2 Connection 1 -- 0..n VM`.

  | EKV key | Value |
  | --- | --- |
  | `topology/clusters/<cluster_id>` | `%Svmm.Topology.Cluster{}` |
  | `topology/hosts/<host_uuid>` | host: hardware, `cluster_id`, `first_seen` |
  | `topology/connections/<agent_id>` | connection: `host_uuid` (nil while libvirt has never worked), `checked_as` (the kinds of connection its claim to that host was checked or allowed as; missing in records of older releases), `refused_uuid` (only while a claim is refused), `refused_as` (the kind of connection that claim was made as), `refusals` (every `%{host: uuid, kind: kind}` that was refused with the agent's id, until the agent registers with its own host), `connection_type`, `user`, `agent_version`, `proto_version` (the svmm-proto release the agent was built with; "" for an agent that does not send it), `supported_commands` (the command event types it carries out), `libvirt_status`, `libvirt_error` |
  | `topology/vms/<agent_id>/<vm_uuid>` | VM definition: name, vCPUs, memory, raw `xml`, `updated_at` |

  The EKV instance is started by the application that embeds this one; its name is
  `config :svmm_topology, :ekv, name` (default `:svmm_cluster`). Every write
  broadcasts `:topology_changed` on `topic/0` through `Svmm.Topology.PubSub`.
  """

  alias Svmm.Topology.Cluster

  @clusters "topology/clusters/"
  @hosts "topology/hosts/"
  @connections "topology/connections/"
  @vms "topology/vms/"
  @topic "topology"
  @default_cluster_id "default"
  @meta_migrated "topology/meta/default_cluster_migrated"

  # What a refused claim leaves on a connection, and how many `refusals` are kept (the
  # newest): each one is reported once while it is there.
  @refusal [:refused_uuid, :refused_as, :refusals]
  @max_refusals 20

  @type host :: map()
  @type connection :: map()
  @type vm :: map()

  @doc "PubSub topic (on `Svmm.Topology.PubSub`) that receives `:topology_changed`."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Subscribes the caller to topology changes."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Svmm.Topology.PubSub, @topic)

  # --- Clusters ---

  @doc """
  Makes a cluster. Option `:require_vhostmd` (default `true`): whether every host of the cluster
  must have vhostmd working.
  """
  @spec create_cluster(String.t(), keyword()) ::
          {:ok, Cluster.t()} | {:error, :blank_name | :duplicate_name}
  def create_cluster(name, opts \\ []) do
    with {:ok, name} <- validate_name(name, nil) do
      cluster = %Cluster{
        id: new_id(),
        name: name,
        created_at: DateTime.utc_now(),
        require_vhostmd: Keyword.get(opts, :require_vhostmd, true)
      }

      :ok = EKV.put(ekv(), @clusters <> cluster.id, cluster)
      changed()
      {:ok, cluster}
    end
  end

  @doc "Checks a new cluster name (not blank, not taken by another cluster) without writing."
  @spec validate_cluster_name(String.t(), String.t() | nil) ::
          :ok | {:error, :blank_name | :duplicate_name}
  def validate_cluster_name(name, id) do
    with {:ok, _} <- validate_name(name, id), do: :ok
  end

  @spec rename_cluster(String.t(), String.t()) ::
          {:ok, Cluster.t()} | {:error, :not_found | :blank_name | :duplicate_name}
  def rename_cluster(id, name) do
    with {:ok, cluster} <- fetch_cluster(id),
         {:ok, name} <- validate_name(name, id) do
      cluster = %{cluster | name: name}
      :ok = EKV.put(ekv(), @clusters <> id, cluster)
      changed()
      {:ok, cluster}
    end
  end

  @doc """
  Whether the hosts of the cluster must have vhostmd working. A cluster stored before the
  setting existed has no such key: it counts as on.
  """
  @spec require_vhostmd?(Cluster.t() | map()) :: boolean()
  def require_vhostmd?(cluster), do: Map.get(cluster, :require_vhostmd, true) != false

  @doc """
  Sets whether the cluster requires vhostmd on its hosts. It does not look at the hosts: turning
  it on is `Svmm.Inventory.set_cluster_vhostmd/2`, which does.
  """
  @spec put_require_vhostmd(String.t(), boolean()) :: {:ok, Cluster.t()} | {:error, :not_found}
  def put_require_vhostmd(id, value) when is_boolean(value) do
    with {:ok, cluster} <- fetch_cluster(id) do
      cluster = Map.put(cluster, :require_vhostmd, value)
      :ok = EKV.put(ekv(), @clusters <> id, cluster)
      changed()
      {:ok, cluster}
    end
  end

  @doc "Deletes a cluster. Refused while any host is assigned to it, and for the built-in Default cluster."
  @spec delete_cluster(String.t()) :: :ok | {:error, :not_found | :not_empty | :builtin}
  def delete_cluster(id) do
    if id == @default_cluster_id, do: {:error, :builtin}, else: do_delete_cluster(id)
  end

  defp do_delete_cluster(id) do
    with {:ok, _cluster} <- fetch_cluster(id) do
      if Enum.any?(list_hosts(), &(&1.cluster_id == id)) do
        {:error, :not_empty}
      else
        :ok = EKV.delete(ekv(), @clusters <> id)
        changed()
      end
    end
  end

  @spec get_cluster(String.t()) :: Cluster.t() | nil
  def get_cluster(id), do: EKV.get(ekv(), @clusters <> id)

  @spec list_clusters() :: [Cluster.t()]
  def list_clusters do
    ekv()
    |> EKV.scan(@clusters)
    |> Enum.map(&elem(&1, 1))
    |> Enum.sort_by(&String.downcase(&1.name))
  end

  @doc "Assigns a host to a cluster, or to none with `nil` (Unassigned)."
  @spec assign_host(String.t(), String.t() | nil) ::
          :ok | {:error, :host_not_found | :cluster_not_found}
  def assign_host(host_uuid, cluster_id) do
    with {:ok, host} <- fetch_host(host_uuid),
         :ok <- check_cluster(cluster_id) do
      :ok = EKV.put(ekv(), @hosts <> host_uuid, %{host | cluster_id: cluster_id})
      changed()
    end
  end

  # --- The Default cluster ---

  @doc """
  The id of the built-in Default cluster, where a host lands when it registers for the first
  time, so that it has a cluster (and the policies of one) before an operator sorts it out.
  """
  @spec default_cluster_id() :: String.t()
  def default_cluster_id, do: @default_cluster_id

  @doc """
  Creates the Default cluster when it does not exist and returns its id; `nil` when the feature
  is off (`config :svmm_topology, default_cluster: false`).
  """
  @spec ensure_default_cluster() :: String.t() | nil
  def ensure_default_cluster do
    cond do
      not Application.get_env(:svmm_topology, :default_cluster, true) ->
        nil

      get_cluster(@default_cluster_id) != nil ->
        @default_cluster_id

      true ->
        name = if name_taken?("Default"), do: "Default (built-in)", else: "Default"

        :ok =
          EKV.put(ekv(), @clusters <> @default_cluster_id, %Cluster{
            id: @default_cluster_id,
            name: name,
            created_at: DateTime.utc_now()
          })

        changed()
        @default_cluster_id
    end
  end

  @doc """
  Once, moves the hosts that have no cluster into the Default cluster (the hosts that were
  registered before it existed). A host an operator takes out of every cluster later stays out.
  """
  @spec migrate_default_cluster() :: :ok
  def migrate_default_cluster do
    with id when is_binary(id) <- ensure_default_cluster(),
         nil <- EKV.get(ekv(), @meta_migrated) do
      for %{cluster_id: nil} = host <- list_hosts(),
          do: :ok = EKV.put(ekv(), @hosts <> host.uuid, %{host | cluster_id: id})

      :ok = EKV.put(ekv(), @meta_migrated, true)
      changed()
    end

    :ok
  end

  defp name_taken?(name),
    do: Enum.any?(list_clusters(), &(String.downcase(&1.name) == String.downcase(name)))

  # --- Hosts and connections ---

  @doc """
  Records a registration: creates the host on first sight (Unassigned), keeps its
  cluster assignment afterwards, refreshes its hardware and upserts the connection.
  Writes nothing when neither changed.

  A **system** connection has priority over a **session** one for the host's data
  (hardware, capabilities): a session registration does not overwrite what a system
  connection of the same host reported. When the system connection registers, it
  always overwrites.

  A **system** connection has priority over a **session** one for the host's data
  (hardware, capabilities): a session registration does not overwrite what a system
  connection of the same host reported, whatever the order they arrive in.

  A registration without a host (`libvirt_status: :unavailable`) still upserts the
  connection, so the agent is known. The connection keeps the host it had before,
  or has `host_uuid: nil` if it never had one.

  With `alive_elsewhere?: true` another stream has the agent now: a claim that is refused is
  recorded in `refusals` and changes nothing else of the connection.
  """
  @spec register(String.t(), map(), DateTime.t(), alive_elsewhere?: boolean()) ::
          :ok | {:error, :invalid_registration | :host_claimed | :identity_changed}
  def register(agent_id, payload, now, opts \\ [])

  def register(agent_id, %{host: %{uuid: uuid}} = payload, %DateTime{} = now, opts)
      when is_binary(uuid) and uuid != "" do
    one_agent_and_host(agent_id, uuid, fn ->
      cond do
        identity_changed?(agent_id, uuid) -> refuse_identity_change(agent_id, uuid, payload)
        claim_conflict?(agent_id, uuid, payload) -> refuse_claim(agent_id, uuid, payload, opts)
        true -> register_host(agent_id, payload, now)
      end
    end)
  end

  def register(agent_id, %{host: nil} = payload, %DateTime{}, _opts),
    do: one_agent_at_a_time(agent_id, fn -> register_without_host(agent_id, payload) end)

  def register(_agent_id, _payload, _now, _opts), do: {:error, :invalid_registration}

  defp register_without_host(agent_id, payload) do
    previous = get_connection(agent_id)

    connection =
      Map.merge(
        %{
          agent_id: agent_id,
          host_uuid: nil,
          connection_type: previous_type(previous, payload),
          user: Map.get(payload, :user, ""),
          agent_version: Map.get(payload, :agent_version, ""),
          proto_version: Map.get(payload, :proto_version, ""),
          supported_commands: Map.get(payload, :supported_commands, []),
          libvirt_status: :unavailable,
          libvirt_error: Map.get(payload, :libvirt_error, "")
        },
        claimed(previous)
      )

    if put_if_changed(@connections <> agent_id, connection, previous), do: changed()
    :ok
  end

  # What a registration that names no host cannot change: the host the connection has or was
  # refused, as what that was checked, and as what (type and user) it has it, which is what
  # `claim_conflict?/3` compares.
  defp claimed(%{host_uuid: host} = conn) when is_binary(host),
    do: Map.take(conn, [:host_uuid, :checked_as, :connection_type, :user] ++ @refusal)

  defp claimed(%{refused_uuid: _} = conn),
    do: Map.take(conn, [:connection_type, :user] ++ @refusal)

  defp claimed(_none), do: %{}

  @doc """
  Runs `fun` while nobody else decides about the connection of the agent: who speaks for it, and
  what that one says about its host. May be nested. Registrations are only handled by the primary,
  so a lock on this node is enough.
  """
  @spec one_agent_at_a_time(String.t(), (-> result)) :: result when result: term()
  def one_agent_at_a_time(agent_id, fun), do: locked({:agent, agent_id}, fun)

  @doc """
  Runs `fun` while nobody else decides who may have the host `uuid`. May be nested. Whoever also
  needs `one_agent_at_a_time/2` takes that one first.
  """
  @spec one_host_at_a_time(String.t(), (-> result)) :: result when result: term()
  def one_host_at_a_time(uuid, fun), do: locked({:host, uuid}, fun)

  # Claims of one host are decided one after the other too. Always the agent first, then the host.
  defp one_agent_and_host(agent_id, uuid, fun),
    do: one_agent_at_a_time(agent_id, fn -> one_host_at_a_time(uuid, fun) end)

  defp locked(what, fun) do
    # `:global` does not count: an inner lock on the same thing would release the outer one.
    held = {__MODULE__, what}

    if Process.get(held) do
      fun.()
    else
      :global.trans(
        {held, self()},
        fn ->
          Process.put(held, true)

          try do
            fun.()
          after
            Process.delete(held)
          end
        end,
        [node()]
      )
    end
  end

  @doc """
  Whether the connection of `agent_id` was refused the host it claimed: that host UUID already
  belongs to the connections of another agent. A refused connection writes nothing to the host
  and takes no events (`Svmm.Agents.Ingress`) until an administrator allows it with `bind/2`.
  """
  @spec refused?(String.t()) :: boolean()
  def refused?(agent_id) do
    case get_connection(agent_id) do
      %{refused_uuid: uuid} when is_binary(uuid) -> true
      _ -> false
    end
  end

  @doc "The UUID of the host the agent belongs to, or `nil` when it has none yet."
  @spec bound_host(String.t()) :: String.t() | nil
  def bound_host(agent_id) do
    case get_connection(agent_id) do
      %{host_uuid: uuid} -> uuid
      nil -> nil
    end
  end

  @doc """
  What was refused with the id of the agent since it last registered with its own host. A stream
  that cannot say its host may be one of those, so it does not get in while there is any.
  """
  @spec refusals(String.t()) :: [%{host: String.t(), kind: :system | {:session, String.t()}}]
  def refusals(agent_id), do: Map.get(get_connection(agent_id) || %{}, :refusals, [])

  @doc """
  Records that the registration `payload` was refused while the agent is connected, which keeps its
  host and everything else.
  """
  @spec note_refusal(String.t(), map()) :: :ok
  def note_refusal(agent_id, %{host: %{uuid: uuid}} = payload) do
    one_agent_at_a_time(agent_id, fn ->
      with %{} = conn <- get_connection(agent_id),
           noted = Map.merge(conn, refusal(conn, uuid, kind(payload))),
           true <- put_if_changed(@connections <> agent_id, noted, conn),
           do: changed()

      :ok
    end)
  end

  # The refusals of a connection with one more.
  defp refusal(conn, uuid, kind) do
    known = Map.get(conn || %{}, :refusals, [])
    new = %{host: uuid, kind: kind}

    if new in known,
      do: %{refusals: known},
      else: %{refusals: Enum.take(known ++ [new], -@max_refusals)}
  end

  @doc """
  Allows a refused connection to be the connection of host `uuid` (an administrator's decision: a
  second agent on the host, or a new agent id for a host that was reinstalled). The agent's next
  registration then goes through.
  """
  @spec bind(String.t(), String.t()) :: :ok | {:error, :not_found}
  def bind(agent_id, uuid) do
    one_agent_and_host(agent_id, uuid, fn ->
      case get_connection(agent_id) do
        nil ->
          {:error, :not_found}

        conn ->
          # Allowed as what it claimed to be, which may not be what the connection was before.
          kind = Map.get(conn, :refused_as, kind(conn))

          allowed =
            Map.merge(as_kind(conn, kind), %{
              host_uuid: uuid,
              checked_as: checked_as(conn, uuid, kind)
            })

          :ok =
            EKV.put(
              ekv(),
              @connections <> agent_id,
              conn |> Map.drop(@refusal) |> Map.merge(allowed)
            )

          changed()
      end
    end)
  end

  # The agent id is the name in the agent's certificate, and the first host UUID it registers is
  # its host from then on: the host can change its name or its IP address, but the pair
  # (certificate, UUID) stays. The same certificate on a machine with another UUID is a copied
  # key, or a host that was reinstalled: nothing is taken from it until an administrator says so.
  defp identity_changed?(agent_id, uuid) do
    case get_connection(agent_id) do
      %{host_uuid: bound} when is_binary(bound) and bound != uuid -> true
      _ -> false
    end
  end

  # The connection keeps its host and records what it claimed now. It is on another machine, so
  # nothing of the host is offered through it.
  defp refuse_identity_change(agent_id, uuid, payload) do
    previous = get_connection(agent_id)

    connection =
      previous
      |> Map.merge(refusal(previous, uuid, kind(payload)))
      |> Map.merge(%{
        refused_uuid: uuid,
        refused_as: kind(payload),
        libvirt_status: :unavailable,
        libvirt_error:
          "the agent belongs to the host #{previous.host_uuid} but now says #{uuid}: " <>
            "an administrator must allow it"
      })

    if put_if_changed(@connections <> agent_id, connection, previous), do: changed()

    {:error, :identity_changed}
  end

  # A host UUID belongs to the agent that registered it first. Another agent claiming it, with a
  # certificate of its own, would take over the host's record (hardware, capabilities) and be chosen
  # to place VMs on it, so it is refused until an administrator says it is the same host.
  #
  # The connection type is what the agent says about itself, so it cannot be what lets it in: only
  # a plain `:session` is a reason to coexist (a session agent of a user next to the system agent
  # of one machine, or next to a session agent of another user), and even that agent only adds a
  # connection: it never writes the host (`session_yields?/4`), and `SvmmScheduler.Placement` sends
  # a create to a system connection first. Anything else (`:system`,
  # `:unknown`, a type that does not exist) is treated as a system agent.
  #
  # An agent that has the host already is checked again when it comes back as another kind, was
  # refused, or got the host from an older release, which did not check it (no `checked_as`).
  # Agents that were refused the host do not count against one that was checked as this kind.
  defp claim_conflict?(agent_id, uuid, payload) do
    kind = kind(payload)
    known = get_connection(agent_id)
    checked? = checked?(known, uuid, kind)

    if checked? and known[:refused_uuid] == nil and kind(known) == kind do
      false
    else
      get_host(uuid) != nil and
        Enum.any?(
          list_connections(),
          &(conflicts_with?(&1, agent_id, uuid, payload) and
              not (checked? and &1[:refused_uuid] == uuid))
        )
    end
  end

  defp conflicts_with?(conn, agent_id, uuid, payload) do
    holds?(conn, uuid) and conn.agent_id != agent_id and not coexists?(conn, payload)
  end

  # An agent that was refused this very host stays bound to it, but does not hold it against others.
  # One that was never checked does: of two such agents nothing says which one is right, so both
  # wait for the administrator, and no third one gets the host meanwhile.
  defp holds?(conn, uuid),
    do:
      conn.host_uuid == uuid and
        (conn[:refused_uuid] != uuid or not is_map_key(conn, :checked_as))

  defp checked?(%{host_uuid: uuid, checked_as: kinds}, uuid, kind), do: kind in kinds
  defp checked?(_conn, _uuid, _kind), do: false

  # The kinds a connection was checked as on this host, with one more.
  defp checked_as(%{host_uuid: uuid, checked_as: kinds}, uuid, kind),
    do: Enum.uniq([kind | kinds])

  defp checked_as(_conn, _uuid, kind), do: [kind]

  # What a refused connection keeps of it. One of an older release that comes back as another kind
  # never had the host as that kind: it was checked as nothing, and does not hold the host.
  defp refused_checks(%{checked_as: kinds}, _uuid, _kind), do: %{checked_as: kinds}

  defp refused_checks(%{host_uuid: uuid} = conn, uuid, kind),
    do: if(kind(conn) == kind, do: %{}, else: %{checked_as: []})

  defp refused_checks(_none, _uuid, _kind), do: %{}

  # The kind of a connection or a registration. What does not say it is a session connection counts
  # as a system one, the kind that is checked the most.
  defp kind(%{connection_type: :session} = conn), do: {:session, Map.get(conn, :user, "")}
  defp kind(_conn), do: :system

  defp as_kind(_conn, {:session, user}), do: %{connection_type: :session, user: user}
  defp as_kind(%{connection_type: :session}, :system), do: %{connection_type: :system, user: ""}
  defp as_kind(_conn, :system), do: %{}

  # Two session agents are told apart by their user; a session next to a full agent, and a full
  # agent next to a session one, are not in each other's way.
  defp coexists?(conn, payload), do: kind(conn) != kind(payload)

  defp refuse_claim(agent_id, uuid, payload, opts) do
    if opts[:alive_elsewhere?],
      do: note_refusal(agent_id, payload),
      else: keep_refused_claim(agent_id, uuid, payload)

    {:error, :host_claimed}
  end

  defp keep_refused_claim(agent_id, uuid, payload) do
    previous = get_connection(agent_id)

    connection = %{
      agent_id: agent_id,
      # An agent that has the host already stays bound to it (`identity_changed?/2`).
      host_uuid: previous && previous.host_uuid,
      refused_uuid: uuid,
      refused_as: kind(payload),
      connection_type: previous_type(previous, payload),
      user: Map.get(payload, :user, ""),
      agent_version: Map.get(payload, :agent_version, ""),
      proto_version: Map.get(payload, :proto_version, ""),
      supported_commands: Map.get(payload, :supported_commands, []),
      libvirt_status: :unavailable,
      libvirt_error:
        "another agent already has the host #{uuid}: an administrator must allow this one"
    }

    connection =
      connection
      |> Map.merge(refused_checks(previous, uuid, kind(payload)))
      |> Map.merge(refusal(previous, uuid, kind(payload)))

    if put_if_changed(@connections <> agent_id, connection, previous), do: changed()
  end

  defp register_host(agent_id, %{host: %{uuid: uuid} = hw} = payload, now) do
    previous = get_host(uuid)
    known = get_connection(agent_id)

    host = %{
      uuid: uuid,
      hostname: Map.get(hw, :hostname, ""),
      os: Map.get(hw, :os, %{}),
      cpu_model: Map.get(hw, :cpu_model, ""),
      cpu_generation: Map.get(hw, :cpu_generation, ""),
      cpu_vendor: Map.get(hw, :cpu_vendor, ""),
      cpu_count: Map.get(hw, :cpu_count, 0),
      memory_bytes: Map.get(hw, :memory_bytes, 0),
      nics: Map.get(hw, :nics, []),
      capabilities: Map.get(hw, :capabilities, %{}),
      cluster_id: if(previous, do: previous.cluster_id, else: ensure_default_cluster()),
      first_seen: (previous && previous.first_seen) || now
    }

    connection = %{
      agent_id: agent_id,
      host_uuid: uuid,
      checked_as: checked_as(known, uuid, kind(payload)),
      connection_type: Map.get(payload, :connection_type, :system),
      user: Map.get(payload, :user, ""),
      agent_version: Map.get(payload, :agent_version, ""),
      proto_version: Map.get(payload, :proto_version, ""),
      supported_commands: Map.get(payload, :supported_commands, []),
      libvirt_status: :ok,
      libvirt_error: ""
    }

    # A session agent sees less than a system one (its own user's domains, fewer
    # capabilities): once a system connection has described the host, the session
    # one only adds its connection.
    host_changed? =
      if session_yields?(payload, agent_id, uuid, previous),
        do: false,
        else: put_if_changed(@hosts <> uuid, host, previous)

    conn_changed? = put_if_changed(@connections <> agent_id, connection, known)
    if host_changed? or conn_changed?, do: changed()
    :ok
  end

  # True when this is a session registration that must not write the host: another, system
  # connection already describes it, or the host is known and this agent is new to it (it only
  # adds its connection; the one that was there first keeps the record).
  defp session_yields?(%{connection_type: :session}, agent_id, uuid, %{}) do
    bound? = match?(%{host_uuid: ^uuid}, get_connection(agent_id))

    not bound? or
      Enum.any?(list_connections(), fn conn ->
        holds?(conn, uuid) and kind(conn) == :system and conn.agent_id != agent_id
      end)
  end

  defp session_yields?(_payload, _agent_id, _uuid, _previous), do: false

  # A down libvirt cannot tell how the agent connects: keep what was known.
  defp previous_type(%{connection_type: type}, %{connection_type: :unknown}), do: type
  defp previous_type(_previous, payload), do: Map.get(payload, :connection_type, :unknown)

  @spec get_host(String.t()) :: host() | nil
  def get_host(uuid), do: EKV.get(ekv(), @hosts <> uuid)

  @spec list_hosts() :: [host()]
  def list_hosts, do: ekv() |> EKV.scan(@hosts) |> Enum.map(&elem(&1, 1))

  @spec get_connection(String.t()) :: connection() | nil
  def get_connection(agent_id), do: EKV.get(ekv(), @connections <> agent_id)

  @spec list_connections() :: [connection()]
  def list_connections, do: ekv() |> EKV.scan(@connections) |> Enum.map(&elem(&1, 1))

  # --- VMs ---

  @doc """
  Stores a VM definition. Returns `:unchanged` (and does not write) when the
  name, vCPUs, memory and XML are the same as the stored ones.
  """
  @spec put_vm(String.t(), map(), DateTime.t()) ::
          {:ok, :created | :updated | :unchanged} | {:error, :invalid_vm}
  def put_vm(agent_id, %{uuid: uuid} = vm, %DateTime{} = now)
      when is_binary(uuid) and uuid != "" do
    previous = get_vm(agent_id, uuid)

    record = %{
      agent_id: agent_id,
      uuid: uuid,
      name: Map.get(vm, :name, ""),
      vcpus: Map.get(vm, :vcpus, 0),
      memory_bytes: Map.get(vm, :memory_bytes, 0),
      xml: Map.get(vm, :xml, ""),
      # Optional bools: nil is "the agent did not say", never false.
      autostart: Map.get(vm, :autostart),
      persistent: Map.get(vm, :persistent),
      inactive_xml: Map.get(vm, :inactive_xml, ""),
      max_memory_bytes: Map.get(vm, :max_memory_bytes, 0),
      current_memory_bytes: Map.get(vm, :current_memory_bytes, 0),
      online_vcpus: Map.get(vm, :online_vcpus, 0),
      max_vcpus: Map.get(vm, :max_vcpus, 0),
      snapshot_count: Map.get(vm, :snapshot_count, 0),
      updated_at: now
    }

    cond do
      previous == nil ->
        :ok = EKV.put(ekv(), vm_key(agent_id, uuid), record)
        changed()
        {:ok, :created}

      same_definition?(previous, record) ->
        {:ok, :unchanged}

      true ->
        :ok = EKV.put(ekv(), vm_key(agent_id, uuid), record)
        changed()
        {:ok, :updated}
    end
  end

  def put_vm(_agent_id, _vm, _now), do: {:error, :invalid_vm}

  @spec delete_vm(String.t(), String.t()) :: :ok
  def delete_vm(agent_id, uuid) do
    :ok = EKV.delete(ekv(), vm_key(agent_id, uuid))
    changed()
  end

  @doc "Removes this connection's VMs that are not in `uuids`. Returns the removed UUIDs."
  @spec sync_vms(String.t(), [String.t()]) :: [String.t()]
  def sync_vms(agent_id, uuids) do
    keep = MapSet.new(uuids)

    removed =
      for {key, vm, _vsn} <- Enum.to_list(EKV.scan(ekv(), @vms <> agent_id <> "/")),
          not MapSet.member?(keep, vm.uuid) do
        EKV.delete(ekv(), key)
        vm.uuid
      end

    if removed != [], do: changed()
    removed
  end

  @spec get_vm(String.t(), String.t()) :: vm() | nil
  def get_vm(agent_id, uuid), do: EKV.get(ekv(), vm_key(agent_id, uuid))

  @spec list_vms() :: [vm()]
  def list_vms, do: ekv() |> EKV.scan(@vms) |> Enum.map(&elem(&1, 1))

  # --- Report ---

  @doc """
  A summary of the topology, for recovery checks and status pages.

  `clusters` has one entry per cluster plus the Unassigned one (`id: nil`), each
  with its hosts (`uuid`, `hostname`), `host_count` and `vm_count`.
  """
  @spec report() :: map()
  def report do
    hosts = list_hosts()
    connections = list_connections()
    vms = list_vms()

    host_of_agent = Map.new(connections, &{&1.agent_id, &1.host_uuid})
    vms_per_host = vms |> Enum.frequencies_by(&Map.get(host_of_agent, &1.agent_id))

    cluster_entries =
      [nil | list_clusters()]
      |> Enum.map(fn cluster ->
        id = cluster && cluster.id

        members =
          hosts |> Enum.filter(&(&1.cluster_id == id)) |> Enum.sort_by(&{&1.hostname, &1.uuid})

        %{
          id: id,
          name: (cluster && cluster.name) || "Unassigned",
          hosts: Enum.map(members, &%{uuid: &1.uuid, hostname: &1.hostname}),
          host_count: length(members),
          vm_count: members |> Enum.map(&Map.get(vms_per_host, &1.uuid, 0)) |> Enum.sum()
        }
      end)

    %{
      totals: %{
        clusters: length(cluster_entries) - 1,
        hosts: length(hosts),
        connections: length(connections),
        vms: length(vms)
      },
      connections_by_type: Enum.frequencies_by(connections, & &1.connection_type),
      clusters: cluster_entries
    }
  end

  # --- Helpers ---

  defp ekv, do: Application.get_env(:svmm_topology, :ekv, :svmm_cluster)

  defp put_if_changed(_key, same, same), do: false

  defp put_if_changed(key, value, _previous) do
    :ok = EKV.put(ekv(), key, value)
    true
  end

  defp same_definition?(a, b), do: Map.drop(a, [:updated_at]) == Map.drop(b, [:updated_at])

  defp fetch_cluster(id) do
    case get_cluster(id) do
      nil -> {:error, :not_found}
      cluster -> {:ok, cluster}
    end
  end

  defp fetch_host(uuid) do
    case get_host(uuid) do
      nil -> {:error, :host_not_found}
      host -> {:ok, host}
    end
  end

  defp check_cluster(nil), do: :ok
  defp check_cluster(id), do: if(get_cluster(id), do: :ok, else: {:error, :cluster_not_found})

  defp validate_name(name, own_id) when is_binary(name) do
    name = String.trim(name)

    cond do
      name == "" ->
        {:error, :blank_name}

      Enum.any?(
        list_clusters(),
        &(&1.id != own_id and String.downcase(&1.name) == String.downcase(name))
      ) ->
        {:error, :duplicate_name}

      true ->
        {:ok, name}
    end
  end

  defp validate_name(_name, _own_id), do: {:error, :blank_name}

  defp vm_key(agent_id, uuid), do: @vms <> agent_id <> "/" <> uuid
  defp new_id, do: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

  defp changed do
    Phoenix.PubSub.broadcast(Svmm.Topology.PubSub, @topic, :topology_changed)
    :ok
  end
end
