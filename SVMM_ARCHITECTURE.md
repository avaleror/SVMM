# SVMM - Architecture & Setup Guide

SVMM (Simple Virtual Machine Manager) is an Elixir umbrella application that manages physical hosts and their virtual machines. It uses a primary/replica architecture: the primary runs the full stack (EKV + DurableServer + Phoenix), replicas run EKV in observer mode and sync data from the primary via Erlang distribution.

---

## 1. Project Generation

```bash
mix phx.new svmm --umbrella --no-ecto --no-mailer --no-dashboard
```

- `--umbrella`: creates `apps/svmm/` (core OTP app) and `apps/svmm_web/` (Phoenix web app). A third app, `apps/svmm_grpc/` (the agent transport adapter, section 21), was added afterwards.
- `--no-ecto`: no database — persistence is handled by EKV (embedded key-value store backed by SQLite)
- `--no-mailer`, `--no-dashboard`: not needed

```
svmm_umbrella/
  apps/
    svmm/           # core OTP logic, config, durable state, domain modules
    svmm_web/       # Phoenix endpoint, LiveView UI, router
    svmm_topology/  # persistent topology (EKV): clusters, hosts, connections, VM definitions
    svmm_grpc/      # gRPC agent transport adapter (independent OTP app, depends on svmm)
  config/           # shared config (config.exs, dev.exs, test.exs, runtime.exs, prod.exs)
  mix.exs           # umbrella root
  scripts/          # dev/ops scripts
```

---

## 2. Dependencies

### 2.1 Core app (`apps/svmm/mix.exs`)

```elixir
defp deps do
  [
    {:libcluster, "~> 3.4"},
    {:phoenix_pubsub, "~> 2.1"},
    {:durable_server, "~> 0.1.4"},
    {:ekv, "~> 0.4.0"}
  ]
end
```

| Dependency | Purpose |
| --- | --- |
| `libcluster` | Automatic cluster formation using pluggable strategies (EPMD, DNS, gossip). Replaces the simpler `dns_cluster` — used here with the `Cluster.Strategy.Epmd` strategy. |
| `phoenix_pubsub` | In-process pub/sub for broadcasting state changes to LiveViews. |
| `durable_server` | GenServer wrapper that persists state to an EKV backend. Handles `dump_state`, `load_state`, versioning (`vsn`), `permanent: true`, and `auto_sync: true`. |
| `ekv` | Embedded key-value store backed by SQLite. Supports sharding, observer mode for replicas, and region-based routing. |

The core has **no transport dependencies** (no `grpc`, `protobuf`). Those belong to the adapter apps.

### 2.1.1 gRPC adapter (`apps/svmm_grpc/mix.exs`)

```elixir
defp deps do
  [
    {:svmm, in_umbrella: true},
    # Shared wire contract (generated protobuf + CloudEvents helpers).
    # Pinned to a release tag, never main. To work on the contract at the same time, temporarily use
    #   {:svmm_proto, path: "../../../svmm-proto/elixir"}
    {:svmm_proto, github: "virtmm/svmm-proto", sparse: "elixir", tag: "v0.2.0"},
    {:grpc_server, "~> 1.1"}
  ]
end
```

`protobuf`, `grpc` and `gun` come in transitively through `svmm_proto`.

`svmm_grpc` depends on `svmm`; `svmm` must never depend on `svmm_grpc`.

### 2.2 Web app (`apps/svmm_web/mix.exs`)

```elixir
defp deps do
  [
    {:phoenix, "~> 1.8.8"},
    {:phoenix_html, "~> 4.1"},
    {:phoenix_live_reload, "~> 1.2", only: :dev},
    {:phoenix_live_view, "~> 1.2.0"},
    {:lazy_html, ">= 0.1.0", only: :test},
    {:phoenix_live_dashboard, "~> 0.9"},
    {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
    {:tailwind, "~> 0.3", runtime: Mix.env() == :dev},
    {:heroicons,
     github: "tailwindlabs/heroicons",
     tag: "v2.2.0",
     sparse: "optimized",
     app: false,
     compile: false,
     depth: 1},
    {:telemetry_metrics, "~> 1.0"},
    {:telemetry_poller, "~> 1.0"},
    {:gettext, "~> 1.0"},
    {:svmm, in_umbrella: true},
    {:jason, "~> 1.2"},
    {:bandit, "~> 1.5"}
  ]
end
```

### 2.3 Compile-time config in `apps/svmm_web/mix.exs`

Add to `project/0`:

```elixir
compilers: [:phoenix_live_view] ++ Mix.compilers(),
listeners: [Phoenix.CodeReloader]
```

---

## 3. Configuration Files

### 3.1 `config/config.exs`

```elixir
import Config

config :svmm_web,
  generators: [context_app: :svmm]

config :svmm_web, SvmmWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: SvmmWeb.ErrorHTML, json: SvmmWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Svmm.PubSub,
  live_view: [signing_salt: "<generate-with-mix-phx.gen.secret-32>"]

config :phoenix_live_view,
  root_tag_attribute: "phx-r"

config :esbuild,
  version: "0.25.4",
  svmm_web: [
    args: ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../apps/svmm_web/assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

config :tailwind,
  version: "4.3.0",
  svmm_web: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("../apps/svmm_web", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :phoenix, :json_library, Jason

import_config "#{config_env()}.exs"
```

### 3.2 `config/test.exs`

```elixir
import Config

config :svmm_web, SvmmWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "<generate-with-mix-phx.gen.secret>",
  server: false

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  enable_expensive_runtime_checks: true

config :phoenix,
  sort_verified_routes_query_params: true

config :svmm,
  ekv_data_dir: Path.join(System.tmp_dir!(), "svmm_test_ekv")
```

### 3.3 `config/prod.exs`

```elixir
import Config

config :svmm_web, SvmmWeb.Endpoint,
  url: [host: "example.com", port: 80],
  cache_static_manifest: "priv/static/cache_manifest.json"

# No compile-time force_ssl: SvmmWeb.Plugs.ForceHTTPS reads WEB_TLS at start (section 21.23).

config :logger, level: :info
```

### 3.4 `config/runtime.exs`

```elixir
import Config

config :svmm_web, SvmmWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if config_env() == :prod do
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise "environment variable SECRET_KEY_BASE is missing."

  # PHX_HOST falls back to DNS_CLUSTER_QUERY so replicas promoted to primary
  # automatically serve the right hostname without extra configuration.
  host = System.get_env("PHX_HOST") || System.get_env("DNS_CLUSTER_QUERY") || "localhost"

  config :svmm_web, SvmmWeb.Endpoint,
    http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}],
    secret_key_base: secret_key_base

  config :svmm, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  for {env_key, app_key} <- [
        {"NODE_ROLE", :node_role},
        {"NODE_NAME", :node_name},
        {"ERLANG_COOKIE", :erlang_cookie},
        {"EKV_DATA_DIR", :ekv_data_dir}
      ] do
    if value = System.get_env(env_key) do
      config :svmm, [{app_key, value}]
    end
  end
end
```

---

## 4. Configuration Module (`Svmm.Config`)

Reads every `svmm.conf` that exists (dotenv-style), from the lowest priority to the highest: `/usr/etc/svmm/svmm.conf` (the defaults the package ships; openSUSE UsrEtc, never edited, replaced by an update), `/etc/svmm.conf`, `/etc/svmm/svmm.conf` (the administrator's settings and the secrets made at the first install) and `./svmm.conf`, each followed by the files of its `.d` directory (`svmm.conf.d/*.conf`, alphabetical). This is the openSUSE UsrEtc scheme (hermetic-usr): the shipped file is never edited and not marked `%config`; the page's variant 2, `/etc` holds only the overrides and is merged, plus the drop-in directories of variant 1. The files are merged key by key, then with environment variables and `Application.get_env/2`. The release scripts (`rel/env.sh.eex`), `svmm-promote` (which writes to `/etc/svmm/svmm.conf`) and `config/runtime.exs` use the same files in the same order; the agent's systemd unit reads `/usr/etc/svmm-agent/agent.conf`, then `/etc/svmm-agent/agent.conf`.

**Configuration priority (highest to lowest):**

```
Application.get_env(:svmm, key) > environment variables > ./svmm.conf > /etc/svmm/svmm.conf > /etc/svmm.conf > /usr/etc/svmm/svmm.conf
```

The file can also be used as a systemd `EnvironmentFile`.

The file is the lowest-priority source so that an operator can override any value for a single run with an environment variable. In `prod`, `config/runtime.exs` copies `NODE_ROLE`, `NODE_NAME`, `ERLANG_COOKIE` and `EKV_DATA_DIR` env vars into the application environment, so those take effect through the highest-priority source.

### Environment variables reference

| Variable | Required | Default | Description |
| --- | --- | --- | --- |
| `NODE_ROLE` | No | `primary` | `primary` or `replica` |
| `NODE_NAME` | Yes (for clustering) | `nil` | Full Erlang node name, e.g. `primary@10.0.0.1` |
| `ERLANG_COOKIE` | No | VM default | Shared cookie for all nodes. Dev scripts default to `svmm_dev`. |
| `EKV_DATA_DIR` | No | `<cwd>/data/ekv_store` | Directory where EKV stores SQLite shard files |
| `DNS_CLUSTER_QUERY` | No | `nil` | IP/hostname of the primary node (used by libcluster EPMD to connect) |
| `CLUSTER_SIZE` | No | `1` | Number of EKV cluster members |
| `EKV_SHARDS` | No | `2` | Number of EKV SQLite shards |
| `PORT` | No | `4000` | HTTP port for Phoenix |
| `GRPC_ENABLED` | No | `true` | Set to `false`/`0`/`no` to disable the agent gRPC listener (read by `svmm_grpc`) |
| `GRPC_PORT` | No | `1139` | Port of the agent gRPC listener (primary only) |
| `EKV_STALE_STARTUP` | No | — | `trust` or `wipe`. Operator decision for a primary with `CLUSTER_SIZE>1` whose EKV data is stale at boot (§10.3). Set for **one** start, then remove. Ignored on replicas and single-member primaries. |
| `SECRET_KEY_BASE` | Yes in prod | — | Phoenix secret key base |
| `PHX_HOST` | No in prod | `DNS_CLUSTER_QUERY` | Public hostname for URL generation |

### Public API

```elixir
Svmm.Config.load()            # %{String.t() => String.t() | nil}
Svmm.Config.node_role(config) # :primary | :replica
Svmm.Config.node_name(config) # atom() | nil
Svmm.Config.cookie(config)    # atom() | nil
Svmm.Config.primary_address(config)  # String.t() | nil  (DNS_CLUSTER_QUERY value)
Svmm.Config.ekv_data_dir(config)     # String.t()
Svmm.Config.cluster_size(config)     # integer()
Svmm.Config.ekv_shards(config)       # integer()
```

Note: `parse_file/1` and `parse_string/1` are public (`@doc false`) for testing.

---

## 5. Application Module (`Svmm.Application`)

Reads config, sets up Erlang distribution, optionally verifies no existing primary, then starts the appropriate supervision tree for the role.

```elixir
defmodule Svmm.Application do
  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    config = Svmm.Config.load()
    role = Svmm.Config.node_role(config)

    setup_distribution(config)

    if role == :primary do
      verify_no_existing_primary(config)
    end

    children = children_for_role(config)

    {:ok, pid} = Supervisor.start_link(children, strategy: :one_for_one, name: Svmm.Supervisor)

    if role == :primary, do: start_primary_services()

    {:ok, pid}
  end
```

### Supervision tree shape

`children_for_role/1` builds the child list based on role:

```elixir
def children_for_role(config) do
  role = Svmm.Config.node_role(config)

  [
    {Cluster.Supervisor, [topologies(config), [name: Svmm.ClusterSupervisor]]},
    {Phoenix.PubSub, name: Svmm.PubSub}
  ] ++ role_children(role, config)
end
```

Common children also include `Svmm.Agents.Registry` (agent liveness). The gRPC listener and command dispatcher are **not** started here: they are supervised by `SvmmGrpc.Application` (section 21.4), so a transport failure cannot restart the core tree.

**Primary children:**

```elixir
[
  {EKV, [name: :svmm_cluster, data_dir: ..., cluster_size: ..., shards: ...]},
  {DurableServer.Supervisor,
   name: Svmm.DurableServer.Supervisor,
   prefix: "svmm/",
   backend: {DurableServer.Backends.EKVStore, [name: :svmm_cluster, start: false]}}
]
```

**Replica children:**

```elixir
[
  {EKV, [name: :svmm_cluster, data_dir: ..., cluster_size: ..., shards: ...,
         mode: :observer, region: "replica", region_routing: ["default"]]}
]
```

### Post-start: `start_primary_services/0`

After the supervisor tree is started, primaries call:

```elixir
defp start_primary_services do
  {:ok, _} =
    DurableServer.Supervisor.ensure_started_child(
      Svmm.DurableServer.Supervisor,
      {Svmm.Hosts, key: Svmm.Hosts.topic(), initial_state: %{hosts: []}}
    )
end
```

This starts all domain DurableServer children (e.g. `Svmm.Hosts`). A failure to start any of them raises and aborts boot, so a primary never serves requests with missing domain servers. This two-phase approach (supervisor first, then `ensure_started_child`) is required because DurableServer children need the supervisor and EKV to be running first.

### libcluster topology

Replicas discover and connect to the primary using the `Cluster.Strategy.Epmd` strategy:

```elixir
defp topologies(config) do
  case Svmm.Config.primary_address(config) do
    nil -> []
    addr ->
      [
        svmm: [
          strategy: Cluster.Strategy.Epmd,
          config: [hosts: [:"primary@#{addr}"]]
        ]
      ]
  end
end
```

The primary **must** be named `primary@<IP>` — all replicas look for that exact node name via EPMD.

### Distribution setup

```elixir
defp setup_distribution(config) do
  node_name = Svmm.Config.node_name(config)
  cookie = Svmm.Config.cookie(config)

  if node_name && not Node.alive?() do
    case Node.start(node_name, name_domain: :longnames) do
      {:ok, _pid} -> Logger.info("Node started with name #{node_name}")
      {:error, {:already_started, _pid}} -> Logger.info("Node already started with name #{node_name}")
      {:error, reason} -> raise "Failed to start node: #{inspect(reason)}"
    end

    if cookie do
      Node.set_cookie(cookie)
    end
  end
end
```

### Primary uniqueness check

```elixir
def verify_no_existing_primary(config) do
  primary_address = Svmm.Config.primary_address(config)
  node_name = Svmm.Config.node_name(config) || Node.self()

  with true <- primary_address != nil,
       true <- Node.alive?(),
       primary_node = :"primary@#{primary_address}",
       true <- primary_node != node_name,
       :pong <- :net_adm.ping(primary_node) do
    raise "Another primary is already running at #{primary_node}. ..."
  else
    _ -> :ok
  end
end
```

Prevents split-brain by refusing to start a second primary when one is reachable.

### Architecture decisions

**Why `one_for_one`?** EKV, DurableServer.Supervisor, and the web endpoint are independent at the process level.

**Why no endpoint on replicas?** `SvmmWeb.Application` checks the role and only starts `SvmmWeb.Endpoint` and `SvmmWeb.Telemetry` on primaries. Replicas are headless — they only replicate data.

**Why `start_primary_services/0` after `Supervisor.start_link`?** DurableServer children need EKV to be running. Starting them post-supervision avoids a circular dependency in the child list.

---

## 6. Web Application (`SvmmWeb.Application`)

Role-aware: only starts the HTTP server and telemetry on primaries.

```elixir
defmodule SvmmWeb.Application do
  use Application

  @impl true
  def start(_type, _args) do
    config = Svmm.Config.load()

    children =
      if Svmm.Config.node_role(config) == :primary do
        [SvmmWeb.Telemetry, SvmmWeb.Endpoint]
      else
        []
      end

    opts = [strategy: :one_for_one, name: SvmmWeb.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
```

---

## 7. EKV Configuration Details

EKV is an embedded distributed key-value store backed by SQLite.

- **Member mode**: Full read/write (primary)
- **Observer mode**: Read-only replica that receives writes from the primary via Erlang distribution

The EKV instance is registered as `:svmm_cluster` on all nodes. **Both primary and replica use the same default `EKV_DATA_DIR`.** In production, each node runs on a separate host so the same path (e.g. `./data/ekv_store`) points to a different filesystem. This makes promotion zero-effort: a replica restarted as primary already has the replicated data at the expected path. The only structural difference between roles is the `mode` option passed to EKV.

The local dev scripts use different directories (`ekv_store` vs `replica_ekv_store`) solely to avoid file conflicts when running two BEAM nodes on the same machine.

### Primary EKV config

```elixir
[
  name: :svmm_cluster,
  data_dir: "./data/ekv_store",   # same default path on every node
  cluster_size: 1,
  shards: 2
]
```

### Replica EKV config

```elixir
[
  name: :svmm_cluster,
  data_dir: "./data/ekv_store",   # same path — different filesystem in production
  cluster_size: 1,
  shards: 2,
  mode: :observer,
  region: "replica",
  region_routing: ["default"]
]
```

### Data directory structure

```
data/ekv_store/
  shard_0.db  shard_0.db-shm  shard_0.db-wal
  shard_1.db  shard_1.db-shm  shard_1.db-wal
```

Add `/data/` to `.gitignore`.

---

## 8. DurableServer Integration

DurableServer is a GenServer wrapper that persists state to EKV on every change, recovers state on restart, and supports state versioning.

### Supervisor config

```elixir
{DurableServer.Supervisor,
 name: Svmm.DurableServer.Supervisor,
 prefix: "svmm/",
 backend: {DurableServer.Backends.EKVStore, [name: :svmm_cluster, start: false]}}
```

- `name: Svmm.DurableServer.Supervisor` — registered name (used for `lookup` and `ensure_started_child`)
- `prefix: "svmm/"` — all EKV keys are namespaced under this prefix
- `start: false` — EKV is started separately in the supervision tree

### Domain module pattern

```elixir
defmodule Svmm.SomeDomain do
  use DurableServer, vsn: 1

  alias Phoenix.PubSub
  require Logger

  def topic, do: "svmm:some_domain"

  @impl true
  def init(state) do
    state = Map.merge(%{field: default}, state)
    {:ok, state, permanent: true, auto_sync: true}
  end

  @impl true
  def dump_state(state) do
    # Only persist desired/permanent fields; exclude transient runtime state
    %{field: state.field}
  end

  @impl true
  def load_state(_old_vsn, persisted_state), do: persisted_state

  # Public API
  def get_field do
    {pid, _meta} = DurableServer.Supervisor.lookup(Svmm.DurableServer.Supervisor, topic())
    GenServer.call(pid, :get_field)
  end
end
```

### Key callbacks

| Callback | Purpose |
| --- | --- |
| `dump_state(state)` | Returns the subset of state to persist. Exclude transient data (session counters, connection state, heartbeats). |
| `init(state)` | Receives persisted state (or `initial_state`). Merge with transient defaults and return `{:ok, state, opts}`. |
| `load_state(old_vsn, state)` | Migrate state from older `vsn` values. |

### Permanent vs transient data

- **Permanent** (persisted via `dump_state`): host definitions, VM specs, cluster membership, resource allocations, desired state
- **Transient** (excluded from `dump_state`): runtime status, heartbeat timestamps, active connections, computed values

### Starting domain children

Domain children are started post-supervisor via `start_primary_services/0`:

```elixir
DurableServer.Supervisor.ensure_started_child(
  Svmm.DurableServer.Supervisor,
  {Svmm.SomeDomain, key: Svmm.SomeDomain.topic(), initial_state: %{field: default}}
)
```

---

## 9. Domain Modules

### `Svmm.Hosts`

Manages the desired state of physical hosts.

```
topic: "svmm:hosts"
state: %{hosts: [hostname, ...]}
```

**Public API:**

```elixir
Svmm.Hosts.get_hosts()          # -> [String.t()]
Svmm.Hosts.add_host(hostname)   # -> :ok  (cast, async)
```

**Persistence:** only `%{hosts: [...]}` is persisted. The list is prepended on `add_host`.

---

## 10. Supervision Tree Summary

Every node starts the same OTP applications (`svmm_topology`, `svmm`, `svmm_scheduler`, `svmm_grpc`,
`svmm_web`); each one looks at `NODE_ROLE` and starts processes only for the role. A replica only holds a
copy of the database, with as little running as possible.

### Primary node

```
Svmm.Topology.Supervisor (one_for_one)     [svmm_topology]
  +-- Phoenix.PubSub (name: Svmm.Topology.PubSub)

Svmm.Supervisor (one_for_one)              [svmm]
  +-- Cluster.Supervisor (name: Svmm.ClusterSupervisor)
  +-- Phoenix.PubSub (name: Svmm.PubSub)
  +-- Svmm.Agents.Registry
  +-- Svmm.Agents.RuntimeTables
  +-- Svmm.Agents.Commands
  +-- Svmm.Console
  +-- EKV (name: :svmm_cluster, mode: member)
  +-- DurableServer.Supervisor (name: Svmm.DurableServer.Supervisor)
  (after start: admin user bootstrap, Default cluster migration)

SvmmScheduler.Supervisor (one_for_one)     [svmm_scheduler]
  +-- SvmmScheduler.Reservations

SvmmGrpc.Supervisor (one_for_one)          [svmm_grpc, independent of Svmm.Supervisor]
  +-- Svmm.Grpc.CommandDispatcher
  +-- GRPC.Server.Supervisor (Svmm.Grpc.Endpoint)   [GRPC_ENABLED]

SvmmWeb.Supervisor (one_for_one)           [svmm_web]
  +-- SvmmWeb.Telemetry
  +-- SvmmWeb.Endpoint
```

### Replica node

```
Svmm.Topology.Supervisor (one_for_one)     [svmm_topology]
  +-- Phoenix.PubSub (name: Svmm.Topology.PubSub)   [idle; the app does not read NODE_ROLE]

Svmm.Supervisor (one_for_one)              [svmm]
  +-- Cluster.Supervisor (name: Svmm.ClusterSupervisor)   [finds the primary]
  +-- EKV (name: :svmm_cluster, mode: observer)           [the copy]

SvmmScheduler.Supervisor   [empty: a replica places nothing]
SvmmGrpc.Supervisor        [empty: no dispatcher, no listener]
SvmmWeb.Supervisor         [empty: no endpoint]
```

### How clustering works

1. Primary starts with `NODE_NAME=primary@<IP>` and `DNS_CLUSTER_QUERY=<IP>`
2. Replica starts with `NODE_NAME=replica@<IP>` and `DNS_CLUSTER_QUERY=<primary_IP>`
3. `Cluster.Strategy.Epmd` on the replica connects to `primary@<primary_IP>`
4. Once Erlang distribution connects the nodes, EKV observer mode automatically receives writes from the primary EKV member
5. `verify_no_existing_primary/1` on the primary prevents split-brain

### 10.1 Failover model: manual, by design

**Decision (current scope): active/passive, always manual.** One active primary, passive replicas, and the operator moves the role. Nothing in this model moves the role or the floating IP by itself; only the 3-node cluster of §10.2 may do that, because only a quorum can tell a dead primary from an unreachable one. A VRRP tool such as keepalived may hold the floating IP only where the operator has already made that node the primary; it must not decide who the primary is.

SVMM deliberately has **no automatic failover, quorum or leader election**. A customer runs one main server (primary) plus any number of replicas that hold a copy of the data. If the primary fails, the operator decides to promote a replica and starts it by hand with `NODE_ROLE=primary`.

Consequences:

- Replicas are cold standbys: headless, read-only EKV observers. Their only job is to keep a current copy of the state.
- Promotion is a restart with a different role. No data movement is needed because the replica's EKV directory already has the data.
- The operator is solely responsible for making sure the old primary is really down before promoting. SVMM does not try to detect a primary that is alive but partitioned away.
- **Floating IP check (built, `Svmm.FloatingIp`; replaces the ping-based `verify_no_existing_primary/1` when `FLOATING_IP` is set; the text below is the design).** The operator moves the address with `scripts/svmm-promote` (`release`, `take`, `replica`, `status`), see the wiki *Primary and replicas*. The check only matters when a floating IP is configured (`FLOATING_IP`); without one, the change of master is entirely manual and no check runs. On boot with a floating IP, the primary:
  1. verifies the floating IP is assigned to one of its own interfaces, and refuses to start if it is not;
  2. checks that no other manager answers on that IP (for example a second cluster in the same network). Note that a TCP connection cannot detect this once the IP is local, because the connection would reach the node itself. It needs a layer-2 duplicate-address check (for example `arping -D`), which requires the `arping` tool and raw-socket permission. Whether EKV also refuses to start in that situation is unverified: EKV members discover each other through connected Erlang nodes, so the outcome depends on the cookie and node names. This needs a test.
  Any failure aborts the start.
- **No floating IP:** the new master tells the agents that the address changed (see `docs/agent-spec.md`, `redirect` event). This is only possible while the old master is still connected to the agents (a planned move). If the old master is already dead, agents find the new master through the endpoint list they already hold.
- The old primary must not be restarted as a primary after a promotion. Bring it back as a replica.
- Anything that depends on a replica being current (promotion runbook, UI) should show how fresh the copy is, because the operator decides based on it. This is not built yet.

The "relinquish the lead on quorum loss" wording in the parent `ARCHITECTURE.md` (§5) and the quorum/leader-election items in the root `AGENTS.md` do not apply to this model.

### 10.2 Future: 3-node primary cluster

The current model is one primary plus cold-standby replicas with manual promotion. A **3-node primary cluster** is planned for a later version and is **not designed yet**. This section records the intent so today's choices do not close the door.

- Three EKV voting members (`cluster_size: 3`) instead of one voter plus observers, so the data survives the loss of one node and CAS has a real quorum.
- Coordination (which node runs the active manager) can then use EKV/DurableServer CAS instead of operator judgement. *Decision:* automatic migration is for the 3-node cluster only, where a quorum can tell a dead primary from an unreachable one. Whether the manual flow stays available next to it is still open.
- Agent endpoint lists (see `docs/agent-spec.md` §4) would contain the cluster members.
- Items that today assume a single primary and will need revisiting: the boot-time `verify_no_existing_primary/1` check, the primary record in EKV, `cluster_size` defaults, and the promotion runbook.
- Today a primary started with `CLUSTER_SIZE=3` and no other members up fails at boot even with an empty data dir: `DurableServer.LifecycleManager` cannot write its node heartbeat without a quorum (`:heartbeat_deadline_exceeded`). This is expected until the 3-node design exists.

Until then, every feature should keep working with exactly one primary, and avoid assumptions that would make a third voting member impossible (for example hard-coded `primary@<IP>` node names).

### 10.3 Stale data at startup (`Svmm.StaleStartup`)

EKV stores when a node was last active. If that is older than `tombstone_ttl`
(7 days), EKV refuses to start: other members may have purged the records of keys
deleted in the meantime, so the old data could bring those keys back. A node that
was off for more than a week (a stopped dev machine, a replica kept as a cold
standby, a primary being promoted) hits this.

`Svmm.Application` catches EKV's `{:stale_db, info}` start error, decides, and
retries once:

| Node | Decision | Why |
| --- | --- | --- |
| replica | **wipe** shard files (`shard_N.db`, `-wal`, `-shm` only) and resync from the primary | a replica never holds data the primary lacks |
| primary, `CLUSTER_SIZE=1` | **trust** the data (`allow_stale_startup: true`) | it is the only voting copy; nobody else can have purged anything |
| primary, `CLUSTER_SIZE>1`, `EKV_STALE_STARTUP=trust\|wipe` | as set | the operator already decided |
| primary, `CLUSTER_SIZE>1`, started from a terminal | **prompt**: `t` trust, `w` wipe, anything else aborts (5 min timeout → abort) | only a person knows whether the other members are newer |
| primary, `CLUSTER_SIZE>1`, no terminal (systemd) | **refuse to start**, with instructions to set `EKV_STALE_STARTUP` | never guess for the operator |

Every case is visible twice:

- **Console (stderr):** a framed `SVMM startup: stale EKV data` notice with the
  age, the limit, the decision and why, and the list of deleted files.
- **Log:** one line `EKV stale data at startup: decision=<trust|wipe|abort>
  role=… cluster_size=… path=… reason=… age=… threshold=…` (warning; error for
  abort), plus `EKV stale data: deleted N file(s): …` on a wipe.

EKV logs its own `[error] … refusing stale database startup` just before this. That
line is expected and is followed by the SVMM decision.

Not covered: EKV's separate partition quarantine (`partition_ttl_policy`), which
applies when a *running* node reconnects to a member that was gone longer than
`tombstone_ttl`.

---

### 10.4 Who may join, and what a replica holds (current state and plan)

**Today.** A replica joins with the Erlang cookie and, with cluster TLS, a certificate of the cluster CA (below). The primary has no allowlist and no approval step; every write reaches every connected node, and a copy of `EKV_DATA_DIR` is plain SQLite. Stored secrets: user passwords as PBKDF2-SHA256 (`pbkdf2-sha256$210000$salt$hash`), API tokens as a SHA-256 digest, BMC passwords as AES-256-GCM under a key derived from `secret_key_base`; nothing else is encrypted. The cookie also gives code execution on the primary, so it is the root credential of the installation. The runbook is in the wiki ("What a replica can read, and who can become one").

**Planned, in this order** (none is implemented; keep new code from assuming that "any node with the cookie is trusted"):

1. *Fencing key apart from `secret_key_base`* (`FENCING_KEY`, config `:svmm, :fencing_key`). `Svmm.Fencing.Secret` takes the key from there; a replica's `/etc/svmm.conf` does not hold it, the operator adds it to the primary configuration at promotion. Without it the server starts, fencing reports "cannot decrypt" (it must never crash the node or the host page), and an admin can re-enter the passwords. One-time migration: with both keys present, entries are decrypted with the old derived key and written again under the new one.
2. *Allowlist of replicas*: `REPLICA_NODES=replica@10.0.0.2,...` on the primary; the primary disconnects every other node that joins distribution (`:net_kernel.monitor_nodes` plus `Node.disconnect/1`), and logs and audits the attempt. Node names are self-declared, so this stops mistakes, not an attacker with the cookie.
3. *TLS for Erlang distribution with client certificates*: **done** (server 0.6.0), see "The cluster link" below. Left: tying a certificate to a node (the allowlist of step 2 checking the certificate's name against the node name), and revocation.
4. *Approval in the UI*: a pending replica (connected, certificate valid, not on the list) is shown to an admin who approves it, which adds it to the allowlist. Data must not flow before approval, which is only meaningful after step 3.

**The cluster link (done).** The release runs Erlang distribution on one port and without epmd, encrypted with mutual TLS when the node has its certificate:

* *One port.* `rel/env.sh.eex` gives the VM `-start_epmd false -erl_epmd_port $CLUSTER_PORT` (default 9100, validated 1024-65535, refused when `ss` shows it in use): the node listens on that port and reaches every other node on the same port, so the value is cluster-wide. The client commands (`stop`, `rpc`, `remote`, `pid`, `restart`) get `-dist_listen false` as well and open no port. The firewalld service `svmm-cluster` is `9100/tcp`. Running from source (`mix`, `iex`, the dev scripts) keeps epmd and any port, so two nodes fit on one machine.
* *TLS.* `CLUSTER_TLS=auto|on|off` (auto: on when `CLUSTER_TLS_CERT`, default `/etc/svmm/pki/node.crt`, exists). On: `-proto_dist inet_tls` and inline `-ssl_dist_opt` with `server_`/`client_` `certfile`, `keyfile`, `cacertfile` (default `cluster-ca.crt`), `verify_peer` both ways and `server_fail_if_no_peer_cert true`. The release refuses to start, before the VM, when a file is missing or unreadable, with a message naming the file and the fix. The cluster CA is separate from the agents' CA (§21.17): an agent key cannot join. `svmm-pki node <addr>` makes the CA on first use and one certificate per node (EKU serverAuth+clientAuth, SAN: the address, `127.0.0.1`, `localhost`, `FLOATING_IP` from the local configuration, `--additional-node-addr`); `--local` installs it as `node.crt`/`node.key` (`root:svmm 0640`). The connecting side checks the other node's SAN against the host it dialled (OTP's `server_name_indication` in `inet_tls_dist`); the accepting side checks only the CA, so a certificate is not tied to the address it connects from.
* *Diagnosis.* `Svmm.ClusterLink`: `tls/0` and `port/0` read the VM arguments, `summary/2` is the `Cluster link:` line of the startup summary (files, expiry, a warning for `CLUSTER_TLS=on` without TLS in the VM). `diagnose/2` connects the way the VM would (TCP to the port, then `ssl:connect` with the node's files, then a read: TLS 1.3 delivers the server's refusal of the client certificate on the first read; without TLS a ClientHello tells a TLS primary from a plain one) and returns a cause; `explain/3` says what to do. On a replica the same module is a child that checks 15 s after start and after `nodedown`, then every minute while not connected, and logs each new cause once (again after 10 minutes). `reuse_sessions: false` matters: a resumed TLS session skips the certificate checks.
* *Tests.* `cluster_link_test.exs` runs `:peer` nodes on a free port with the release's flags and certificates made by `svmm-pki` itself: a member joins, a node of another CA and a plain node do not, and each cause of the diagnosis is produced for real (including a primary certificate that does not cover the dialled address). The release was tried on one machine (primary over TLS, `svmm rpc` and `pid` through it, the refusals of `env.sh`); two machines were not tried yet.

Design constraints: promotion stays manual (§10.1); a replica must still be promotable with the data it has, so nothing in steps 1 to 4 may put data a promoted primary needs only on the old primary; a 3-node primary cluster (§10.2) will make every voting member a full member, so the allowlist must be a list of nodes, not "one primary and N observers".


## 11. Scripts (`scripts/`)

All scripts use `SCRIPT_DIR` for portable relative paths. The dev cookie defaults to `svmm_dev`.

> **Note on EKV directories in these scripts:** In production each node is on a separate host, so primary and replica both use the same default path (`./data/ekv_store`). These scripts run two nodes on the same machine, so they use different directories to avoid SQLite file conflicts. That is the only reason the paths differ.

### `scripts/PRIMARY.sh`

```bash
#!/usr/bin/env bash
SCRIPT_DIR=$(dirname $(readlink -f "${BASH_SOURCE[0]}"))

export NODE_NAME="primary@127.0.0.1"
export EKV_DATA_DIR="$SCRIPT_DIR/../data/ekv_store"
export NODE_ROLE="primary"
export ERLANG_COOKIE="${ERLANG_COOKIE:-svmm_dev}"
export DNS_CLUSTER_QUERY="${DNS_CLUSTER_QUERY:-127.0.0.1}"

iex --name "$NODE_NAME" -S mix phx.server "$@"
```

### `scripts/REPLICA.sh`

```bash
#!/usr/bin/env bash
SCRIPT_DIR=$(dirname $(readlink -f "${BASH_SOURCE[0]}"))

export NODE_NAME="replica@127.0.0.1"
export PORT="4001"
export EKV_DATA_DIR="$SCRIPT_DIR/../data/replica_ekv_store"   # different dir: same-machine workaround
export NODE_ROLE="replica"
export ERLANG_COOKIE="${ERLANG_COOKIE:-svmm_dev}"
export DNS_CLUSTER_QUERY="${DNS_CLUSTER_QUERY:-127.0.0.1}"

iex --name "$NODE_NAME" -S mix phx.server "$@"
```

### `scripts/REPLICA_AS_PRIMARY.sh` (local failover simulation)

```bash
#!/usr/bin/env bash
SCRIPT_DIR=$(dirname $(readlink -f "${BASH_SOURCE[0]}"))

export NODE_NAME="primary@127.0.0.1"
export PORT="4002"
export EKV_DATA_DIR="$SCRIPT_DIR/../data/replica_ekv_store"   # points at replica's data dir
export NODE_ROLE="primary"
export ERLANG_COOKIE="${ERLANG_COOKIE:-svmm_dev}"
export DNS_CLUSTER_QUERY="${DNS_CLUSTER_QUERY:-127.0.0.1}"

iex --name "$NODE_NAME" -S mix phx.server "$@"
```

Simulates promoting a replica to primary on a single machine. In production, promotion is simply restarting the replica process with `NODE_ROLE=primary` — no data movement needed because the EKV path is already the same on every host.

### `scripts/CLEAN_STORAGE.sh`

Deletes both local test EKV data directories. Run between test sessions to start clean.

Make scripts executable: `chmod +x scripts/*.sh`

---

## 12. Manual Testing (`scripts/MANUAL_TESTING.md`)

### Scenario A — Single machine (two terminals)

**Terminal 1 — Primary:**

```bash
./scripts/PRIMARY.sh
```

Add data in iex:

```elixir
Svmm.Hosts.add_host("myserver.example.com")
Svmm.Hosts.get_hosts()
# => ["myserver.example.com"]
```

**Terminal 2 — Replica:**

```bash
./scripts/REPLICA.sh
```

Verify in replica iex:

```elixir
Node.list()
# => [:"primary@127.0.0.1"]

Svmm.Hosts.get_hosts()
# => ["myserver.example.com"]  (replicated via EKV observer)
```

Verify no web server on replica:

```bash
curl http://localhost:4001   # => connection refused
```

**Promote replica to primary** (after stopping the primary):

```bash
./scripts/REPLICA_AS_PRIMARY.sh
```

This script reads from the replica's separate local data dir (`data/replica_ekv_store`). In production on separate hosts, you would just restart the replica process with `NODE_ROLE=primary` — no data movement needed.

Verify data is intact and web UI available:

```elixir
Svmm.Hosts.get_hosts()
# => ["myserver.example.com"]
```

```bash
curl http://localhost:4002   # => HTTP 200
```

### Scenario B — Two machines

`DNS_CLUSTER_QUERY` points to the primary's IP. Both machines must have TCP open on:

- `4369` — epmd
- `9100–9155` — Erlang distribution (configure via `ELIXIR_ERL_OPTIONS="-kernel inet_dist_listen_min 9100 inet_dist_listen_max 9155"`)

(From source. The release uses one port, `CLUSTER_PORT`, 9100 by default, and no epmd: §10.4, "The cluster link".)

### Using `svmm.conf` files

```
# primary.conf
NODE_NAME=primary@127.0.0.1
NODE_ROLE=primary
ERLANG_COOKIE=svmm_dev
EKV_DATA_DIR=data/ekv_store
DNS_CLUSTER_QUERY=127.0.0.1
```

```
# replica.conf  (local testing — different EKV dir only because both nodes share the same machine)
NODE_NAME=replica@127.0.0.1
NODE_ROLE=replica
ERLANG_COOKIE=svmm_dev
EKV_DATA_DIR=data/replica_ekv_store
DNS_CLUSTER_QUERY=127.0.0.1
PORT=4001
```

In production the `EKV_DATA_DIR` line is omitted and defaults to `./data/ekv_store` on every host.

Copy or symlink to `./svmm.conf` before running. Environment variables override the file.

---

## 13. Testing

### `apps/svmm/test/test_helper.exs`

```elixir
ekv_dir = Application.get_env(:svmm, :ekv_data_dir)

if ekv_dir do
  File.rm_rf!(ekv_dir)
end

unless Node.alive?() do
  Node.start(:"test_node@127.0.0.1", name_domain: :longnames)
end

ExUnit.start()
```

Cleans the EKV test directory and starts Erlang distribution before each test run. Uses `name_domain: :longnames` (same as production).

### `apps/svmm/test/svmm/config_test.exs`

Tests `parse_string/1`, `node_role/1`, `node_name/1`, `cookie/1`, `ekv_data_dir/1`.

Key cases:

- Parses `KEY=value` pairs, skips blank lines and `#` comments
- Splits on the first `=` only (preserves `secret=with=equals`)
- Trims whitespace from keys and values
- `node_role/1` defaults to `:primary` for any value except `"replica"`
- `node_name/1` and `cookie/1` return `nil` for `nil` or `""`

### `apps/svmm/test/svmm/cluster_test.exs`

Tests the clustering infrastructure using `:peer` to start real BEAM nodes.

**`primary safety check`**

- Raises when `primary@127.0.0.1` is reachable and the config's `NODE_NAME` is different
- Succeeds when no primary is reachable (unreachable IP `192.0.2.99`)

**`supervision tree shape`**

- Primary: `children_for_role` includes `EKV` and `DurableServer.Supervisor`
- Replica: `children_for_role` includes `EKV` but not `DurableServer.Supervisor`

Note: `async: false` is required because distribution and `:peer` tests are not isolated.

---

## 14. Umbrella `mix.exs` Aliases

```elixir
defp aliases do
  [
    setup: ["deps.get", "assets.setup", "assets.build"],
    "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
    "assets.build": ["compile", "tailwind svmm_web", "esbuild svmm_web"],
    "assets.deploy": [
      "tailwind svmm_web --minify",
      "esbuild svmm_web --minify",
      "phx.digest"
    ],
    precommit: [
      "compile --warnings-as-errors",
      "deps.unlock --unused",
      "format",
      "credo",
      "dialyzer",
      "test"
    ]
  ]
end
```

Run `mix precommit` before committing. It compiles with warnings-as-errors, removes unused deps, formats code, runs `credo` and `dialyzer` (the first run builds the PLT, a few minutes; `.dialyzer_ignore.exs` lists the unknown `GRPC.*` types the grpc library does not export) and runs all tests.

---

## 15. `.gitignore` Additions

```
/data/
```

---

## 16. `.formatter.exs`

```elixir
[
  import_deps: [:phoenix],
  plugins: [Phoenix.LiveView.HTMLFormatter],
  inputs: ["*.{heex,ex,exs}", "{config,lib,test}/**/*.{heex,ex,exs}"]
]
```

---

## 17. Headless Mode

- **With web**: `iex -S mix phx.server` (starts both `:svmm` and `:svmm_web`)
- **Headless**: `iex -S mix` — `SvmmWeb.Application` starts with empty children; no HTTP server

Replicas are always headless by design (`SvmmWeb.Application` starts no children for `:replica`).

---

## 18. Version Reference

| Component | Version |
| --- | --- |
| Elixir | ~> 1.15 |
| Phoenix | ~> 1.8.8 |
| Phoenix LiveView | ~> 1.2.0 |
| Bandit | ~> 1.5 |
| DurableServer | ~> 0.1.4 |
| EKV | ~> 0.4.0 |
| libcluster | ~> 3.4 |
| esbuild | 0.25.4 |
| Tailwind CSS | 4.3.0 |

---

## 19. Adding New Domain Modules

1. Create `apps/svmm/lib/svmm/<domain>.ex` using `use DurableServer, vsn: 1`
2. Define `topic/0`, `init/1`, `dump_state/1`, `load_state/2`, and GenServer callbacks
3. Add `ensure_started_child` call in `Svmm.Application.start_primary_services/0`
4. Only include permanent (desired) state in `dump_state/1` — exclude runtime/transient fields
5. Broadcast changes via `Phoenix.PubSub` from within callbacks so LiveViews can react

See `Svmm.Hosts` as the reference implementation.

---

## 20. Authentication

See [`docs/Authentication.md`](../docs/Authentication.md) for the full design. This section covers the implementation structure within the umbrella.

### Auth behaviour (`apps/svmm/lib/svmm/auth.ex`)

```elixir
defmodule Svmm.Auth do
  @callback authenticate(credentials :: map()) :: {:ok, user :: map()} | {:error, atom()}
  @callback verify_agent_token(token :: String.t()) :: {:ok, agent_id :: String.t()} | :error

  def authenticate(credentials), do: backend().authenticate(credentials)
  def verify_agent_token(token), do: backend().verify_agent_token(token)
  defp backend, do: Application.get_env(:svmm, :auth_backend, Svmm.Auth.EKVBackend)
end
```

### EKV backend (`apps/svmm/lib/svmm/auth/ekv_backend.ex`)

Implements `Svmm.Auth`. Stores credentials in EKV under the `svmm/auth/` prefix.

EKV keys:

- `svmm/auth/users/<username>` → `%{password_hash: ..., roles: [...], created_at: ...}`
- `svmm/auth/agents/<agent_id>` → `%{token_hash: ..., created_at: ...}`

Exposes `bootstrap/0`, called from `start_primary_services/0`. When no user has the admin role, it creates `admin` from `SVMM_ADMIN_PASSWORD`. It never changes an existing one: when the variable holds another password, it is ignored and a warning is logged. When the password is lost, `sudo svmm-reset-password` on the primary (it calls `reset_admin_password/0` in the running server) prints a new random one, gives `admin` the admin role again (or creates it) and writes `user.password` to the audit trail with the actor `server`. Bootstrap runs only on the primary; credentials replicate to replicas automatically via EKV observer mode.

### OIDC backend (`apps/svmm/lib/svmm/auth/oidc_backend.ex`)

Delegates user authentication to an external IdP. Agent token validation continues to use EKV. Enabled via `AUTH_BACKEND=oidc` in config/env.

### Session tokens

On successful user login, `SvmmWeb.Auth` issues a JWT signed with `SECRET_KEY_BASE`. Stored client-side (HttpOnly cookie). No server-side session storage required.

### Wiring bootstrap into `start_primary_services/0`

```elixir
defp start_primary_services do
  {:ok, _} =
    DurableServer.Supervisor.ensure_started_child(
      Svmm.DurableServer.Supervisor,
      {Svmm.Hosts, key: Svmm.Hosts.topic(), initial_state: %{hosts: []}}
    )

  :ok = Svmm.Auth.EKVBackend.bootstrap()
end
```

---

## 21. Agent Communication (transport-agnostic, gRPC first)

SVMM talks to Go agents over a **transport-agnostic boundary** (ports & adapters).
The current adapter is **gRPC** (`apps/svmm_grpc`); the earlier plan of Phoenix
Channels over WebSocket was dropped, and so was AMQP: no message broker is used. Another
transport can still be added as an adapter app, without touching the domain.

The wire contract lives in its own repository, **`svmm-proto`**
(`github.com/virtmm/svmm-proto`), shared by this server and the Go agent
**`svmm-agent`** (`github.com/virtmm/svmm-agent`). Every message in both
directions is a [CloudEvent](https://cloudevents.io/) in the protobuf format, sent on a
single bidirectional RPC, `svmm.agent.v1.AgentService/Connect`. The message kind is the
CloudEvent `type` and the payload is `proto_data`, so adding a message never changes the
service. How to add one: `svmm-proto/docs/adding-a-message.md`.

The previous contracts (`proto/agent.proto` with unary `Register`, `StatusDiff`, …, and the
AMQP protocol of the `amqp-libvirt-bridge` agent) are **no longer compatible** with this server.
Their features are re-added as CloudEvents one at a time.

### 21.1 Guiding principles

- **Core owns contracts, not transports.** `apps/svmm` depends on neither Phoenix
  (web) nor any transport library. It ships a behaviour + canonical structs; every transport is an
  adapter that depends *on* the core, never the reverse.
- **Fire-and-forget is acceptable.** Commands and events may be lost on disconnect
  (at-most-once). No durable queue is built on the gRPC path.
- **Two symmetric pipelines.** The inbound (agent → state/UI) path and the outbound
  (intent → command → agent) path both cross the same transport boundary, so a new
  transport lights up both directions at once.
- **Independent of the external Commanded system.** SVMM never imports
  `commanded`. Integration happens later through an anti-corruption layer in its own
  app that maps the external system's events onto `Svmm.Agents` intents.

### 21.2 Tiers

```
API tier         apps/svmm_web  — REST/JSON controllers, LiveView UI
                      │ Svmm.Agents.command/3 (intent)        ▲ subscribes Svmm.PubSub
DECISION tier    apps/svmm      — runtime layer (Svmm.Agents.Registry, VmStates), Svmm.Inventory
                 apps/svmm_topology — persistent topology in EKV (Svmm.Topology)
                      │ Svmm.Agents.Transport (behaviour)     ▲ Svmm.Agents.Ingress
EDGE/TRANSPORT   adapter apps   — gRPC (svmm_grpc)
                      ▲ gRPC (default :1139)
                                        Go agents
```

Tiers are separate umbrella apps communicating through `Svmm.PubSub` and the
transport behaviour. Adapters depend on the core, never the reverse. Each adapter has
its own supervision tree, so a crash, restart or hang in the transport cannot restart
EKV, DurableServer or the registry.

**Fail-fast rule.** The core never waits on the network. When no adapter is configured
the default `Svmm.Agents.Transport.Noop` returns `{:error, :no_transport}` and reports
no agent as connected. Agent liveness is judged from `last_seen` in
`Svmm.Agents.Registry`, not from an open stream.

### 21.2.1 State layers

State is split in two, and `svmm_topology` depends on nothing else in the umbrella:

| Layer | App | Lives in | Holds | After a restart |
| --- | --- | --- | --- | --- |
| **Topology** | `svmm_topology` | EKV (persistent, replicated) | clusters, hosts and hardware, agent connections, VM definitions with raw XML | complete immediately |
| **Runtime** | `svmm` | memory (`Svmm.Agents.Registry`, `Svmm.Agents.VmStates`) | `last_seen` and liveness, VM power state | empty; rebuilt as agents report. Hosts read as offline, VM states as unknown |

`Svmm.Agents.Ingress` updates both; the topology is written only when something in it
changed (a power-state change or a heartbeat never touches EKV). `Svmm.Inventory` is the
read model that merges the two for the UI. `Svmm.Topology.report/0` summarises the
topology (totals, hosts and VMs per cluster, connections by type). EKV itself is started
by `Svmm.Application`, because that is where roles and stale-data recovery live.

### 21.3 Core contracts (`apps/svmm`, no transport deps)

Canonical structs — the internal representation, independent of any wire format.
Every adapter marshals its wire payloads to/from these; the domain never sees a
wire format.

```elixir
# apps/svmm/lib/svmm/agents/command.ex   (server → agent, outbound)
defmodule Svmm.Agents.Command do
  @enforce_keys [:action]
  defstruct [:action, params: %{}, id: nil]   # action: :start_vm | :stop_vm | :reboot_vm | :pause_vm | :resume_vm | :full_refresh
  @type t :: %__MODULE__{action: atom(), params: map(), id: String.t() | nil}
end

# apps/svmm/lib/svmm/agents/event.ex      (agent → server, inbound, normalized)
defmodule Svmm.Agents.Event do
  @enforce_keys [:kind, :agent_id]
  defstruct [:kind, :agent_id, payload: %{}, received_at: nil]  # kind: :registration | :heartbeat | :status
  @type t :: %__MODULE__{kind: atom(), agent_id: String.t(), payload: map(), received_at: DateTime.t() | nil}
end
```

The outbound **port** (behaviour) — the only thing the decision tier knows about
transport. Runtime dispatch via config avoids a compile-time core→adapter dep.

```elixir
# apps/svmm/lib/svmm/agents/transport.ex
defmodule Svmm.Agents.Transport do
  @callback send_command(agent_id :: String.t(), Svmm.Agents.Command.t()) :: :ok | {:error, term()}
  @callback connected?(agent_id :: String.t()) :: boolean()

  def impl, do: Application.fetch_env!(:svmm, :agent_transport)
  def send_command(agent_id, cmd), do: impl().send_command(agent_id, cmd)
  def connected?(agent_id), do: impl().connected?(agent_id)
end
```

The inbound **funnel** — a single door every adapter calls, so decision logic has
one entry point regardless of wire. (`Phoenix.PubSub` is a standalone lib, not the
web framework, so it is fine in core.)

```elixir
# apps/svmm/lib/svmm/agents/ingress.ex
defmodule Svmm.Agents.Ingress do
  @spec handle(Svmm.Agents.Event.t()) :: :ok
  def handle(%Svmm.Agents.Event{} = ev) do
    Svmm.Agents.Registry.touch(ev.agent_id)               # liveness, transport-agnostic
    Phoenix.PubSub.broadcast(Svmm.PubSub, "agents", ev)   # domain + LiveViews react
  end
end
```

Supporting core modules:

- `Svmm.Agents` — context facade; `command(agent_id, action, params)` builds a
  `%Command{}` and calls `Transport.send_command/2`. Public API for the API tier and orchestrator.
- `Svmm.Agents.Registry` — transport-agnostic agent liveness (who is connected /
  last seen), so the domain never queries `Presence` directly.
- `Svmm.Orchestrator` — decision tier: consumes the `"agents"` PubSub topic, decides,
  emits commands through the port.

### 21.4 gRPC adapter (now, `apps/svmm_grpc`)

Modules (all under `apps/svmm_grpc/lib/svmm/grpc/`):

| Module | Role |
|---|---|
| `Svmm.Grpc.AgentServer` | Implements `Connect`. The agent id is taken from the CloudEvent `source` (`svmm-agent/<id>`); events with any other source are dropped. Each known `type` is parsed with `SvmmProto.Events` and mapped to `%Event{}` for `Svmm.Agents.Ingress.handle/1`. Unknown types are logged and dropped. When the stream ends the agent is marked offline. |
| `Svmm.Grpc.Endpoint` | `GRPC.Endpoint` that runs `AgentServer`. |
| `Svmm.Grpc.CommandDispatcher` | GenServer holding the open streams per agent (monitored) and request/response correlation. Commands pushed to a stream are **dropped with a warning** until a command message exists in `svmm-proto`. |
| `Svmm.Grpc.Transport` | Implements `Svmm.Agents.Transport` by delegating to the dispatcher. |

`SvmmGrpc.Application` starts `CommandDispatcher` on every node and the
`GRPC.Server.Supervisor` listener only on a primary with `GRPC_ENABLED` not false
(port `GRPC_PORT`, default 1139). The child spec must include `start_server: true`;
without it `grpc_server` starts but never binds the port.

Wiring:

```elixir
# config/config.exs
config :svmm, :agent_transport, Svmm.Grpc.Transport
```

If the adapter is not in the release, `:agent_transport` falls back to
`Svmm.Agents.Transport.Noop`.

Known gaps: `CommandDispatcher.send_command/3` is a synchronous `GenServer.call`, so a
stuck dispatcher can block a caller; `grpc_port/1`, `grpc_enabled?/1` and the `GRPC_*`
variable mapping still live in `Svmm.Config`; the gRPC listener has no authentication
yet (see section 20).

### 21.5 External Commanded integration (anti-corruption layer)

When integrating the external system that uses Commanded, add
`apps/svmm_integration`. It translates *their* Commanded events onto
`Svmm.Agents.command/2` and reads SVMM's `"agents"` PubSub events back. SVMM core
never imports `commanded`; the two systems meet only at this ACL.

### 21.5a Actions go through the scheduler

Callers (UI, REST API, CLI) never pick an agent. They call `SvmmScheduler.submit(action, params)`
(`apps/svmm_scheduler`), which asks `SvmmScheduler.Placement` for the target, refuses work that
cannot be placed (`:vm_not_found`, `:host_offline`, `:ambiguous_vm`) and only then calls
`Svmm.Agents.command/3`. Actions on an existing VM go to the agent that owns it. Creating a VM (`SvmmScheduler.create_vm/2`) has
no owner, so `Placement.choose_host/4` picks one: live hosts with libvirt working that can run x86_64 or aarch64
guests, with room for the memory (host memory minus the memory of **every** VM defined on it, running or
not), preferring hardware virtualization and then the most free memory, and a system connection over a
session one. An operator-chosen host skips the memory check. The UI (`/vms/new`, Options and XML tabs)
follows the command and opens the VM once the agent reports it. `svmm_web` has a test that fails if it
calls `Agents.command` itself.

### 21.6 Event reference

The authoritative list is the table in `svmm-proto/README.md`. Implemented today:

| CloudEvent `type` | Direction | Payload | Maps to `%Event{}` |
| --- | --- | --- | --- |
| `io.svmm.agent.heartbeat.v1` | agent → server | `svmm.agent.v1.Heartbeat` (`sent_at`, `agent_version`) | `kind: :heartbeat`, `payload: %{agent_version, sent_at}` |
| `io.svmm.agent.registration.v1` | agent → server | `svmm.agent.v1.Registration` (connection type, user, agent version, libvirt status and error, host hardware, host capabilities) | `kind: :registration`, `payload: %{connection_type, user, agent_version, libvirt_status: :ok \| :unavailable, libvirt_error, host: %{uuid, hostname, os: %{name, version, kernel, id, version_id}, cpu_model, cpu_generation, cpu_count, memory_bytes, nics, capabilities: %{libvirt_version, hypervisor_type, hypervisor_version, hardware_virtualization, max_vcpus, guest_architectures, available_tools, tuned_profile, image_formats, domain: %{..., disk_devices, disk_models, filesystem, filesystem_drivers, memory_backing_sources}}} \| nil}`. Capabilities are stored with the host and shown on the host page. The agent always registers; `host` is set only when libvirt works. A host-less registration still stores the connection (`host_uuid: nil`), shown under "Agents without a host". Connections of one machine share the host through its hardware UUID. |
| `io.svmm.agent.vm.v1` | agent → server | `svmm.agent.v1.Vm` (one VM with raw XML; added/modified/removed) | `kind: :vm`, `payload: %{change, uuid, name, state, vcpus, memory_bytes, xml, observed_at}` |
| `io.svmm.agent.vm_sync_complete.v1` | agent → server | `svmm.agent.v1.VmSyncComplete` (all VM UUIDs) | `kind: :vm_sync_complete`, `payload: %{vm_uuids}` |
| `io.svmm.agent.vm_usage.v1` | agent → server | `svmm.agent.v1.VmUsage` (one sample per running VM: summed vCPU time in ns, memory total and used) | `kind: :vm_usage`, `payload: %{samples: [%{vm_uuid, observed_at, vcpus, cpu_time_ns, memory_total_bytes, memory_used_bytes \| nil}]}` |
| `io.svmm.agent.host_usage.v1` | agent → server | `svmm.agent.v1.HostUsage` (the whole host: CPU time total and idle in ns, memory total and available) | `kind: :host_usage`, `payload: %{observed_at, cpu_total_ns, cpu_idle_ns, memory_total_bytes, memory_available_bytes}` |
| `io.svmm.agent.host_resources.v1` | agent → server | `svmm.agent.v1.HostResources` (virtual networks and storage pools of the host, a full snapshot every minute) | `kind: :host_resources`, `payload: %{networks: [%{name, uuid, active, persistent, autostart, bridge, forward_mode, address, dhcp}], pools: [%{name, uuid, active, persistent, autostart, type, path, capacity_bytes, allocation_bytes, available_bytes, volume_count}]}` |

`Svmm.Grpc.Payload` converts the protobuf structs to these plain maps; `Svmm.Agents.Ingress` stores registration and VM data through `Svmm.Inventory` (see `docs/inventory-views.md`) and broadcasts the event on `"agents"` (the routine kinds, `Ingress.routine_kinds/0`, only on `Ingress.agent_topic/1`, see 21.33).

Commands (server → agent) and their result (agent → server):

| CloudEvent `type` | Direction | Payload | In Elixir |
| --- | --- | --- | --- |
| `io.svmm.command.ping.v1` | server → agent | `PingCommand` (`echo`) | `Command` action `:ping`, params `%{echo}` |
| `io.svmm.command.start_vm.v1` | server → agent | `StartVmCommand` (`vm_uuid`) | `:start_vm`, `%{vm_uuid}` |
| `io.svmm.command.stop_vm.v1` | server → agent | `StopVmCommand` (`vm_uuid`, `force`) | `:stop_vm`, `%{vm_uuid, force}` |
| `io.svmm.command.reboot_vm.v1` | server → agent | `RebootVmCommand` (`vm_uuid`) | `:reboot_vm`, `%{vm_uuid}` |
| `io.svmm.command.pause_vm.v1` | server → agent | `PauseVmCommand` (`vm_uuid`) | `:pause_vm`, `%{vm_uuid}` |
| `io.svmm.command.resume_vm.v1` | server → agent | `ResumeVmCommand` (`vm_uuid`) | `:resume_vm`, `%{vm_uuid}` |
| `io.svmm.command.define_vm.v1` | server → agent | `DefineVmCommand` (`xml`, `start`) | `:define_vm`, `%{xml, start}` |
| `io.svmm.command.create_vm.v1` | server → agent | `CreateVmCommand` (`VmSpec`, `start`) | `:create_vm`, `%{spec, start}` (`spec` is a normalized `Svmm.Agents.VmSpec` map) |
| `io.svmm.command.create_network.v1` | server → agent | `CreateNetworkCommand` (name, mode, bridge, address, dhcp, autostart, start) | `:create_network`, `%{name, mode, bridge, address, dhcp, autostart, start}` |
| `io.svmm.command.network_action.v1` | server → agent | `NetworkActionCommand` (name, action) | `:network_action`, `%{name, op}` with `op` one of `:start :stop :delete :autostart_on :autostart_off` |
| `io.svmm.command.full_refresh.v1` | server → agent | `FullRefreshCommand` | `:full_refresh`, `%{}` |
| `io.svmm.command.result.v1` | agent → server | `CommandResult` (`status`, `error_code`, `message`, `data`); `correlationid` = command id | `kind: :command_result`, `payload: %{command_id, status, error_code, message, data}` |

How a command flows:

1. `Svmm.Agents.command(agent_id, action, params)` validates it (`Svmm.Agents.Command.build/3`), generates the id, **tracks it as pending** in `Svmm.Agents.Commands` (runtime layer, memory only) and hands it to the transport. It returns `{:ok, id}` immediately, or an error (`:invalid_params`, `:unknown_action`, `:not_connected`, `:no_transport`) with nothing tracked or queued.
2. `Svmm.Grpc.CommandEncoder` turns it into a CloudEvent whose `id` is the command id; `Svmm.Grpc.AgentServer` sends it on the agent's open stream.
3. The agent answers with one `command.result.v1`. `Svmm.Agents.Ingress` completes the pending command (`:ok` or `:error`). A result from a different agent, for an unknown id, or without `correlationid` is dropped with a warning.
4. A command with no result after 60 s (`command_ttl_s`) becomes `:timeout`. Its result still counts if it comes later, so a timed out record is kept 12 hours, the longest an agent lets a command run. The others are purged after 10 min (`command_retention_s`).
5. Every change is broadcast as `{:command_updated, record}` on `Svmm.Agents.Commands.topic/0`; `Svmm.Agents.command_status/1` reads one.

Delivery is at-most-once: no retries, no queue for offline agents. Still to be re-added from the old contract: status of networks and storage pools, `define_vm`/`delete_vm`, VM startup query, graceful disconnect.

### 21.7 Migration steps (each shippable)

1. ✅ Add core contracts: `Command`, `Event`, `Transport` behaviour, `Ingress`,
   `Registry`, `Agents` facade.
2. ✅ gRPC adapter behind the port, then extracted into its own app `svmm_grpc`
   with the `Noop` default transport in the core. (The WebSocket channel path was
   never built.)
3. Introduce `Svmm.Orchestrator` (decision tier) consuming `"agents"` PubSub,
   emitting commands via the port.
4. Add API-tier controllers calling `Svmm.Agents.command/3`.
5. *(Future)* `apps/svmm_integration` ACL for the external Commanded system.

### 21.30 Images from outside: download and security of uploads

An ISO or qcow2 file is untrusted input that the hypervisor parses, and a qcow2 can point to other files. Only administrators bring images in (`POST .../volumes/:name/download` is admin-only, audited as `volume.download`). The rules, which hold for every way an image gets into a pool:

1. **The image itself.** The agent runs `qemu-img info --output=json` on the file before it is a volume (`internal/imagecheck`). It refuses: a backing file or an external data file (a qcow2 can name `/etc/shadow` or another VM's disk, and the guest would read it through the hypervisor); a format that differs from the declared one (a "raw" file that is really a qcow2 is the same attack, so the format is never probed and trusted, and a volume is always attached with its format stated); an "iso" without an ISO 9660 header; a format other than `qcow2`, `raw` or `iso`. A missing `qemu-img` refuses the download (fail closed). qemu-img runs unprivileged-parsing-wise on a temporary file; keep qemu patched.
2. **The channel.** The file is written under a hidden temporary name in the pool directory, checked, given 0644, and only then linked to its final name (`link` fails if the name exists, so nothing is overwritten and no half-written image is ever a volume). The name is validated (`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`), never a path. A failed or cancelled download removes its file. The agent stops at the limit (the command's `max_bytes`, 64 GiB at most, and the free space of the pool), with or without a `Content-Length`.
3. **The URL (SSRF).** The agent downloads, so the URL is a way into the network of the host. Only `https`, no user or password in the URL, no proxy variables, at most 5 redirects and each one `https`. The address is checked on every connection, after name resolution (so a redirect or a DNS answer that changes cannot get round it): loopback, private (RFC 1918, unique local), link-local (cloud metadata is 169.254.169.254), carrier-grade NAT, multicast, unspecified and reserved ranges are refused. Certificates are verified (TLS 1.2 at least). The server also refuses a URL that is not `https` before sending it.
4. **Integrity.** A SHA-256 is required (64 hex digits). The digest is computed while the file is written and compared at the end.
5. **Who.** Administrators only, on every cluster. Narrower token scopes (not built) would allow, for example, a token that may only download.
6. **Not done, and a rule for the streamed upload when it is built:** the browser-to-agent tunnel must run only over a TLS link with client certificates (refuse it when `GRPC_TLS=false`), stream in chunks (the server holds nothing), carry the SHA-256, write to a temporary name and use the same checks as the download.
7. **Partly done:** the same `qemu-img` gate now runs on the qcow2 disks of a clone (§21.31). Not done: images that are put into a pool by hand or already there, and a path-based disk attach. Today SVMM trusts what is in a pool there; those paths should call `imagecheck` with the declared format.

Tested with mocks and a local TLS server only (checksum, limits, redirects, private addresses, a qcow2 with a backing file, a raw that is a qcow2, no leftover files); not yet on a real libvirt host or a real mirror.


## 22. Feature catalogue derived from the Cockpit machines specification

`docs/cockpit-spec/` describes, behaviour by behaviour, what the Cockpit VM manager (cockpit-machines)
offers on top of libvirt. It is the reference for **what** SVMM's agent and UI must be able to do.
It is *not* the reference for **how**: its transport (a UI-to-agent gRPC API with one service per
domain) is replaced by the CloudEvents contract of section 21.

> **License rule.** The spec is derived from LGPL-2.1-or-later code. We reuse its *behaviour* (gates,
> flag selection, edge cases), described in our own words. Do not copy its UI strings, validation
> texts or XML templates into SVMM.

### 22.1 Rules that apply to every feature

| Rule | Meaning for SVMM |
| --- | --- |
| Identity | A resource is `(agent connection, uuid)`; a volume is `(pool uuid, name)`. Names are display only. The libvirt connection is `system` or `session`, which is exactly one SVMM agent connection (see section 21 registration). |
| Two XML views | Keep the **live** XML and the **inactive** (persistent) XML of a VM. Their difference drives the "changes pending" indicator and every edit dialog. Today only one XML is stored; the inactive XML has to be added to `svmm_topology`. |
| Hot-plug flags | The agent, not the server, picks the libvirt flags: shut off -> config only; running and persistent -> live and config; running and "do not keep" -> live only; transient -> live only; paused counts as running. |
| Gates | A feature is offered only if libvirt says so (domain capabilities, hypervisor capabilities, libvirt version, connection type, VM state, persistent or transient). The agent reports these in its registration or a capabilities event and the UI hides or disables the action with a reason. |
| Events | Each mutation produces a state event (as `vm.v1` does). libvirt has no event for some changes (snapshots, volumes, autostart, migration of the source); the agent re-emits state itself after those. |
| Errors | A command result carries the libvirt error text plus a coarse code (not found, denied, invalid state, invalid argument, already exists, other) so the UI can react without parsing text. |
| Long operations | Create, install, clone, migrate, download and delete-with-storage need progress. Done: one command plus `CommandProgress` events correlated to the command id (§21.24). |
| Secrets | Never store passwords or password hashes in the domain XML or in topology. Console credentials are per-session and never persisted. |

### 22.2 Catalogue

Status: ✅ done, 🟡 partly, ⬜ not started. "New" means the spec itself marks it as not in Cockpit.
Detail for each row is in the named file of `docs/cockpit-spec/`.

**Hosts and capabilities** (`architecture.md`, `vm.md` section 3)

| Feature | Status |
| --- | --- |
| Host hardware (CPU, memory, NICs) in registration | ✅ |
| libvirt version, tool availability, hardware virtualization, node max memory | ⬜ |
| Domain and hypervisor capabilities (max vCPU, firmware, CPU models, disk buses, TPM, SPICE, external snapshots) | ⬜ |
| Host node devices (USB, PCI, SCSI, mdev) for passthrough | ⬜ |
| Host network interfaces, OS list (read the osinfo-db XML files directly) | ⬜ |

**VM lifecycle** (`vm.md` section 5)

| Feature | Status |
| --- | --- |
| VM list with raw XML, state and sync | ✅ |
| Start, stop, force stop | ✅ (command exists, no UI buttons yet) |
| Reboot, force reboot, pause, resume, NMI, send key | ⬜ |
| Rename (only when shut off), autostart, description | ⬜ |
| Define and delete VM (with snapshots, NVRAM, optional disk removal) | ⬜ |
| Clone (copy disks, new UUID/MAC/NVRAM) | ✅ full copy of a shut-off VM on its host (§21.31); mocks only |
| Migrate (live, peer-to-peer, persistent or temporary, shared or copied storage) | ⬜ |
| "Operation in progress" state while a command is pending | ✅ progress on the VM, create and host pages (§21.24) |
| VM start time for confirm dialogs | ⬜ |

**VM configuration** (`vm.md` sections 6 and 9)

| Feature | Status |
| --- | --- |
| Memory current/maximum, vCPU count, topology, CPU mode and model | ⬜ |
| Firmware BIOS/UEFI, TPM, watchdog, vsock | ⬜ |
| Boot order across disks, NICs and host devices | ⬜ |
| Changes pending (live vs inactive diff) with "shut down and restart" | ⬜ |
| Host device passthrough (USB, PCI) add/remove | ⬜ |
| Shared directories (virtiofs) | ⬜ |
| Replace SPICE with VNC | ⬜ |

**Usage** (`vm.md` section 7)

| Feature | Status |
| --- | --- |
| CPU percentage, memory used, per-disk allocation (domain statistics, balloon period) | ⬜ |

**Snapshots** (`vm.md` section 8)

| Feature | Status |
| --- | --- |
| List, create (internal, external, disk-only rules), revert (with force), delete | ⬜ |

**Consoles and logs** (`vm.md` sections 9.1, 9.2, 9.7, 9.8)

| Feature | Status |
| --- | --- |
| Graphical (VNC) console through a server-side proxy to the agent | ⬜ |
| Serial console | ⬜ |
| Desktop viewer file (`.vv`) | ⬜ |
| Log viewer: QEMU log, serial log, libvirt journal, event history (new) | ⬜ |

**Create and install** (`vm.md` section 10)

| Feature | Status |
| --- | --- |
| Create from ISO, URL, PXE, existing disk image, cloud image, OS download | ⬜ |
| Cloud-init install (agent builds the seed itself), OS auto-detect | ⬜ |
| Unattended (OS installer scripts) install | ⬜ later phase, no decision yet |

**Networking** (`network.md`)

| Feature | Status |
| --- | --- |
| Virtual networks: list, create, activate, deactivate, delete, autostart | ⬜ |
| Static DHCP host entries | ⬜ |
| VM NICs: add, edit, remove, plug/unplug, port forwarding | ⬜ |
| Guest IP discovery (agent, lease, ARP sources merged by MAC) | ⬜ |

**Storage** (`storage.md`)

| Feature | Status |
| --- | --- |
| Pools: list, create, activate, deactivate, delete, refresh | ⬜ |
| Volumes: list, create, delete, usage across VMs | ⬜ |
| VM disks: add (new, existing, path), edit, detach with optional image delete | ⬜ |
| CD-ROM insert and eject | ⬜ |

### 22.3 Mapping onto the CloudEvents contract

The spec's services are not adopted. The same capabilities map to the existing patterns:

* **State the server needs to display** is pushed by the agent as events, one type per resource, each
  with a `*_sync_complete` companion so the server can drop what vanished (as `vm.v1` and
  `vm_sync_complete.v1` do). Proposed: `io.svmm.agent.network.v1`, `storage_pool.v1`,
  `storage_volume.v1`, `snapshot.v1`, `host_capabilities.v1`, `node_device.v1`, `vm_usage.v1`.
* **Actions** are commands `io.svmm.command.<action>.v1` answered by one `command.result.v1`, or by a
  series of progress results for long operations. Naming follows the spec's operation list, for
  example `reboot_vm`, `pause_vm`, `resume_vm`, `define_vm`, `delete_vm`, `clone_vm`, `migrate_vm`,
  `set_memory`, `set_cpu`, `attach_device`, `detach_device`, `create_snapshot`, `revert_snapshot`,
  `delete_snapshot`, `create_network`, `create_pool`, `create_volume`.
* **Device edits** (disks, NICs, host devices, filesystems, watchdog, TPM, vsock) can share two
  commands, `attach_device` and `detach_device`, plus `update_device`, carrying a device kind and
  fields. The agent builds the XML and picks the flags (22.1).
* **Consoles** are byte streams, not commands. They need a separate channel, not the control stream
  (decision below).
* **Queries** that return data on demand (OS list, path listing, free space, disk probing) are
  commands whose `data` field holds the answer.

Rule for adding any of these: follow `svmm-proto/docs/adding-a-message.md`.

### 22.4 Known defects of the original, not to repeat

Hostdev at boot index 0 losing its boot entry; vsock CID chosen by string sort; stale `unit` left on
`<memory>`; domain-capabilities cache keyed without the connection; a VM removed from the list on any
read error; secrets stored in domain metadata; crash when a RHEL image list has no boot ISO; partial
downloads not removed; the memory-save directory created even for internal snapshots. The full list is
`docs/cockpit-spec/vm.md` section 12 and the quirk notes in `network.md` section 6.

### 22.5 Decisions and open questions

Decided:

* **No Python on the host.** The agent must not depend on `virt-install`, `virt-clone`, `virt-xml`
  or any Python helper. It builds domain XML with `libvirtxml` and uses the libvirt API. This covers
  create, clone and every device edit. The OS list comes from reading the osinfo-db XML files, not
  from libosinfo through Python.
* **VNC is the graphical console; no RDP.** libvirt supports VNC fully and it works without guest
  cooperation. The spec's RDP console (`vm.md` section 9.7) and its gateway are dropped. Serial
  console is the second console. SPICE is not offered; existing SPICE VMs get "Replace SPICE with VNC".
* **Phases.** Capabilities are added in phases; section 22.2 is the catalogue, not the order.

Open:

1. ~~**Consoles transport**~~ Decided: see section 22.6.
2. **Clone** has no libvirt API; the agent must copy volumes itself. Done in §21.31 (a source with snapshots is refused: overlays would be copied as full disks).
3. **Roles**: viewer, operator and admin are proposed for the actions above. They depend on the
   permission model in the TODO (section 7).
4. **Inactive XML** storage in `svmm_topology` (a second field on the VM record).
5. **Unattended OS install** relies on libosinfo install scripts, which have no non-Python
   replacement we know of. Decide later whether to support it at all.

### 22.6 Console transport and agent channel security

**Agent channel security.** The agent channel must be protected against man-in-the-middle and
impersonation.

* Production uses **mTLS**. The server has a certificate, every agent has its own client certificate,
  and both sides trust a private CA. *(The way an agent gets and proves its identity is redesigned for 1.0:
  a key of its own approved by an administrator, §21.17.1.)* The agent identity (the CloudEvent `source`) must match the
  identity in the client certificate; the server must reject events whose `source` differs, and
  register the stream under the certificate identity.
* `-insecure` / `GRPC_TLS=false` stays available for development only. Both ends must opt out
  explicitly, a warning is logged at startup and on every reconnect, and the documentation says it
  must never be used in production.
* Keys are generated on the machine that uses them. **Packages never contain a CA key or a shared
  agent key.** The server package creates the CA and the server certificate on first install (empty
  `/etc/svmm/pki`); the agent package generates its own key. The agent gets its certificate by
  enrolling (`svmm-agent enroll --server host:1139 --token <t>`), where the token embeds the CA
  fingerprint so there is no trust-on-first-use window, with an offline CSR flow as fallback. Enrolment
  is never automatic in the package scriptlet.
* Documented limitation until mTLS exists: agent identity is self-declared, so anyone with network
  access to `:1139` can claim any agent id. Network isolation is the only mitigation.
* Later options, not planned now: TPM-bound agent keys, FIDO Device Onboard (FDO) for first-boot
  enrolment, WebAuthn/passkeys for operator login.

**Future enhancement: operator pairing with a short authentication string (SAS).** Not planned for
the first release; token enrolment (above) stays the current workflow. The idea is to identify a host
in two steps, once per host, like Bluetooth numeric comparison:

1. The agent generates its keypair and connects over TLS. It is *pending*: the server knows the
   hypervisor exists, but only heartbeats are accepted. No commands, inventory or console, and the
   server stores only what it needs to list the host.
2. The agent shows a 5 digit code, `truncate(hash(server_cert_fingerprint || agent_public_key))`, on
   its console, in the journal or through `svmm-agent status`. The server computes the same code from
   what it sees and shows it in the UI next to the pending host.
3. The operator compares the two codes and adds the host to the default cluster or another one. The
   server signs the agent's CSR, the agent pins the CA and from then on uses mTLS.

The code is a checksum of the connection, not a shared secret. A man in the middle makes the two sides
see different certificates or keys, so the codes differ and the operator rejects the host. An attacker
has about a 1 in 100,000 chance per attempt and every failed attempt is visible. A bare 5 digit key that
is typed in as a secret would not be safe: it can be guessed, or read on an unauthenticated channel.

Rules for the pending state: key pending hosts by public key, not by the claimed agent id (the id and
hostname are untrusted labels); cap the number of pending hosts and rate-limit connections per source;
expire pending entries; a rejected key cannot retry in a loop; a host that loses its key pairs again and
the operator decides whether it is the same host. Token enrolment stays useful afterwards for automated
provisioning, as the same signing step authorized by a token instead of an operator click.

**VNC console.** *Implemented for system connections (see "As built" below).* Decision: tunnel through the agent over the existing mTLS connection. No VNC port is
exposed on the network and no libvirt `vnc_tls` certificates are needed.

```
Browser (noVNC) --WSS--> SVMM (Phoenix) <==mTLS gRPC==> svmm-agent --localhost/unix--> qemu VNC
```

1. The user opens the console in the UI. SVMM checks the user may access that VM and creates a
   single-use session token with a short TTL, bound to the user, VM and host.
2. SVMM sends an "open console" command on the agent's `Connect` stream.
3. The agent reads the VM's VNC endpoint from the domain XML, opens a new gRPC stream to SVMM for the
   session (a separate method, for example `ConsoleTunnel`, carrying raw bytes) and relays between
   that stream and the local VNC socket. The agent only dials the VM's own endpoint.
4. The browser opens a WebSocket to SVMM with the token and SVMM bridges it to the agent's stream.
   noVNC runs in a LiveView hook.

Rules:

* Libvirt VNC listens only on a unix socket or `127.0.0.1`, never on a network address. The agent
  package ensures this.
* The tunnel is a separate stream, not CloudEvents on `Connect`, so bulk console traffic cannot delay
  heartbeats and commands. HTTP/2 multiplexes it on the same connection. This adds a method to the
  service and is therefore a deliberate contract change (see `svmm-proto/docs/adding-a-message.md`).
* Tokens are single use and expire quickly. Sessions are closed when either side disconnects, and the
  number of sessions per user and per host is limited.
* No console credential is persisted (see the secrets rule in section 22.1).
* SVMM relays all console bytes. If this becomes a bottleneck, move it to a dedicated gateway.
* The serial console can use the same tunnel. Rejected: browser connecting straight to the host
  (certificates and open ports on every host), SSH tunnels or websockify per host (a second identity
  system), Guacamole (heavy for a thin relay).

**VNC console: as built.**

* Entry point: `SvmmScheduler.open_console/2` (placement: the VM's own agent, **system** connections
  only, host alive). It creates a session in `Svmm.Console` and sends `open_console` with the agent's
  `session_key`. The browser's session `id` and the agent's key are two different secrets.
* Agent: reads the live domain XML. Only a unix socket (absolute, clean path) or a loopback address with
  a port is relayed; a VNC server listening on any other address is refused with `UNSUPPORTED`, a VM that
  is not running with `INVALID_STATE`. After answering the command it opens `ConsoleTunnel`, sends the key
  as the first frame, and copies bytes both ways. It dials only the endpoint read from the VM's own XML.
* Server: `Svmm.Grpc.ConsoleTunnel` redeems the key (single use, 30 s to be fully attached) and pairs the
  stream with the browser's WebSocket (`SvmmWeb.ConsoleSocket`, `/console/websocket`). The socket needs
  the login session **and** the page's `_csrf_token`, and only the session's owner may attach. Bytes sent
  before the other side attaches are buffered (256 KiB per direction), because a VNC server speaks first.
  Either side ending closes the other. The key is never stored in the command record or logged.
* **Stream size limit.** `grpc_server` counts `max_body_size` (default 4 MiB) over the whole life of a stream, not per message. With the default a console is cut off after about 4 MiB of VNC data (found 2026-12-23: a console of the lab closed after 3 minutes, agent log `ResourceExhausted: Request body too large`, server log `Request body exceeded max_body_size (4194304 bytes, ...)`), and the agent's `Connect` stream would be cut the same way once it had sent 4 MiB. `SvmmGrpc.Application` starts the listener with `max_body_size` of 1 TiB (a sanity cap on a stream: the size of one message is bounded by `:max_message_length`, and agents are authenticated with mTLS). Regression test: `Svmm.Grpc.LongStreamTest` sends 6 MiB through a console tunnel.
* Limits: 5 sessions per user, 20 per agent. No console credential is persisted; a VNC password set in
  libvirt is asked for in the browser and sent straight to the VNC server.
* Serial console: same session and tunnel, `kind: :serial`. The agent opens the first `<console type="pty">` with `virDomainOpenConsole` when it accepts the command, so "ok" means the console exists and is free (libvirt allows one client). It works on session connections too. The browser side is xterm.js (vendored). Adding a pty console to a VM that has none is not done.
* Inline or in a window of its own: the console appears inline on the VM page, and "Open in a new window" (in the panel, and as a button on the page) opens `/vms/:agent_id/:uuid/console` (`SvmmWeb.VmLive.Console`) and closes the inline console. The window shows only the VNC screen, scaled to the window, so the operator resizes the window to resize the console. It opens its own session when it connects, reports a refusal from the agent, and closes the session when the window goes away. Serial has no window of its own yet.
* Not done: VNC on session (user-level) connections, backpressure on the relay.

### 21.9 Usage and capability gates

**Usage.** Every `usage_interval` (10 s) the agent samples the running domains with
`virConnectGetAllDomainStats(STATE|BALLOON|VCPU, RUNNING)` and sends one `vm_usage` event with counters,
not percentages: the summed vCPU time and the balloon sizes (the first time it sees a VM it also asks
libvirt for a 10 s memory-stats period, once; if that fails the VM reports CPU only). Used memory is
`balloon.current - balloon.usable`, known only once the guest's balloon driver has reported. The server
keeps the latest sample per VM in `Svmm.Agents.VmUsage` (ETS, runtime layer, never persisted) and computes
CPU % from two consecutive samples: CPU time used divided by `wall time x vCPUs`, capped at 100. The first
sample, a counter that went back (VM restart) and a missing time give no percentage. A VM absent from a
report is not running, so its entry is dropped; an entry not refreshed for 60 s reads as absent. The value is
added to the VM view (`usage`) by `Svmm.Inventory` only for live hosts and running VMs.

**Capabilities.** The registration's `HostCapabilities.domain` (`DomainCapabilities`) carries what libvirt's
domain capabilities say for the host's own architecture and default machine: max vCPUs, UEFI loader,
firmware values, CPU models, disk buses, SPICE/VNC, TPM, interface backends, plus disk and external snapshot
support from the hypervisor capabilities. `Svmm.Capabilities.gate/3` turns them into `:yes`, `:no` or
`:unknown` for a feature (the rules of the Cockpit machines spec, section 3.3, including the libvirt
version and connection-type rules for shared directories and network boot). `:unknown` (an agent that did
not say) lets the feature through and leaves refusal to the agent. The host page shows the capabilities and
every gate; the create form disables UEFI and network boot for a host that cannot do them and refuses them
if sent anyway.

**System over session.** The system and the session agents of a machine share one host record, but on one server
they are never connected at the same time (`Svmm.Grpc.AgentServer`). Session agents of several users can be. When
the system agent registers, the session agents of the host are disconnected, told why and written in the audit
log (`agent.session_closed`), and they are refused while it is connected. Their VMs are not touched. The host page
still lists them as "in the session of alice, not managed", with what the agent last said: SVMM cannot know if they
still run or exist. When the system agent goes, a session agent gets in again on its next try. Every server
decides on its own, so a session agent can use another server meanwhile. The system
connection sees more (all domains, full capabilities), so it has priority: a session registration never
overwrites the host's hardware or capabilities once a system connection has described it, in either order of
arrival (`Svmm.Topology.register/3`). The scheduler likewise prefers the system connection of a host.

**One agent id, one host.** The first host UUID an agent registers is its host from then on, and only a
connection that names that host (or, while no other one is alive, one that cannot name any because libvirt is
down) gets the agent's command stream (`Svmm.Grpc.AgentServer`), once its registration was taken. What a
connection sends before that is dropped. Another machine with the same agent id or
certificate is refused and disconnected. While the agent is connected nothing of it changes; when it is not, the
other machine waits on the *Security log* page for an administrator to allow it. A second agent, with an id of
its own, that claims a host UUID in use is refused too, except a session agent next to the system one or to
the session agent of another user. The page, the audit trail and the server log say what is duplicated: the
agent id or certificate, or the host UUID. Two cases cannot be told from the agent: a machine that copies the
certificate *and* reports the same host UUID, and one that comes while the agent is away and says it cannot
reach its libvirt. Once a copy was refused, that second one stays out too, and so does the agent itself if it
comes back without libvirt: it gets in when it can name its host. A refused connection is always closed. The
agent tries again on its own, at most every 30 seconds.

**Session agents are not for production.** They let macOS and users without root run VMs for development and
demos.

**When the agent cannot say what guests can use.** `HostCapabilities.domain` stays unset and
`HostCapabilities.domain_error` carries libvirt's own reason (for example that no emulator binary is
installed for the host's architecture). The host page shows that reason in place of the generic "older agent,
or libvirt could not say" text, which is only used when the agent gave none. The gates stay `:unknown`.


### 21.10 Networks, storage pools, VM disks and interfaces

**Host resources.** Every minute the agent lists libvirt's virtual networks and
storage pools and sends one `host_resources` event, a full snapshot that replaces the previous one. Pool
sizes are only read for active pools. The server keeps it per agent connection in
`Svmm.Agents.HostResources` (ETS, runtime layer, never persisted; it shows in `Svmm.Inventory` as
`resources` on each connection). The host page lists each connection's networks and pools apart, system
first, because a session connection sees different ones.

**VM disks and interfaces.** Nothing new travels: `Svmm.VmDevices.parse/1` reads the disks and network
interfaces from the raw domain XML already stored with the VM (`Svmm.Xml`: OTP's SAX parser into a tree of strings, so no atoms; documents with a DOCTYPE or ENTITY, too
big, too deep or with too many elements are refused). The VM page shows them, or says the XML could not be read.

* Not done: volumes per pool, disk usage, managing storage pools (networks: see 21.11).

### 21.11 Managing virtual networks

`create_network` and `network_action` (see the event table in §21) manage the virtual networks of a **system**
connection. The host page offers them on that connection only: start or stop, delete (only when stopped),
autostart on or off, and a form to create a network (NAT, isolated, or a bridge to an existing host
bridge). Requests go through `SvmmScheduler.submit/2` with the agent named; the server checks that the agent
belongs to the host shown, is a live system connection with libvirt working, and the command's
parameters, before anything is sent. After a network command the agent sends `host_resources` again, so
the page updates without waiting for the minute timer.

The host page also shows, for each network, how many VMs use it (from the interfaces in their XML, by
network name or by bridge) and asks for confirmation before stopping a network that running VMs use, or
deleting one that any VM uses. The agent refuses to delete an active network.

Not done: editing a network (address, DHCP range, static DHCP hosts), IPv6, port forwards, and the same for
storage pools.

## 23. Desired state, placement and failover (design, not implemented)

Today `SvmmScheduler` is stateless: one request, one placement, one command. This section is the design
for a scheduler that holds a **desired state** and works to keep it true. Decisions marked *open* are not
settled.

### 23.1 Workload (desired state)

A `Workload` is stored in topology (`topology/workloads/<id>`): the VM spec (or raw XML, one replica
only), `replicas`, desired power state, `placement` (`{:pinned, host_uuid}` or `:cluster`, see 23.4), `spread` (`:required | :preferred | :none`, cluster-managed only), `failover`
(`:none | :on_goodbye | :on_loss`, default `:none`), `restart_grace`, optional `cluster_id`. A single VM is a workload with one replica;
existing VMs can be adopted. More than one replica needs a spec or template (UUID, MAC, name and disk
paths must differ per replica).

### 23.2 Reconciler

A GenServer in `svmm_scheduler` (the first scheduler state: in-flight commands, backoff, memory
reservations). It compares workloads with `Svmm.Inventory` on events and on a periodic tick, and acts only
through `SvmmScheduler.submit/2`. Idempotent. After an SVMM restart it waits for agents to reconnect before
judging anything down. Reservations also close the existing race where two quick creates read the same
stale inventory.

### 23.3 Placement

`Placement` becomes hard filters plus soft scoring.

**Done (step 1).** `Placement.evaluate/4` gives one verdict per host (`result: :ok | {:rejected, reason}`,
and a `score` when it passes). The filters run in this order, the first that fails is the reason:
`:default_cluster`, `:other_cluster`, `:host_offline`, `:system_connection_required`, `:architecture`,
`:vhostmd_unavailable`, `:hugepages_unavailable`, `:devices_unavailable`, `:resources_taken`, `:insufficient_memory`
(`detail` in the verdict says why, for the two that have a sentence; see §23.7). The score is `{kvm?, free_bytes, uuid}`, the biggest wins.
Free memory counts every VM defined on the host and the `:reserved` option (`%{host_uuid => bytes}`).
`choose_host/4` takes the best score; a named host still skips the memory check.
`SvmmScheduler.Reservations` holds the memory of a create: `create_vm/2` places and records the hold in one
call. A hold ends when its command is unknown or did not end `:ok`, when its VM is in the inventory, 2 minutes
after the command ended `:ok`, or 15 minutes after it was made, whatever the command says.

Still to come:

* Filters: host alive, libvirt working, architecture, memory, the networks and pools the VM needs
  (from `host_resources`), capability gates, cluster, `spread: :required`, host not cordoned.
* Scores: free memory, KVM, `spread: :preferred`.
* With `:required` spread and too few hosts the replica stays pending with a visible reason.

### 23.4 Restart: pinned or cluster-managed

Every workload has a **placement mode**. It decides who restarts the VM and, with it, the libvirt
`autostart` flag, which the scheduler sets (`set_autostart`) and checks (the agent reports it per VM).

**Pinned** (`placement: {:pinned, host_uuid}`). The VM only ever runs on that host, for things that must
live in one place. Libvirt restarts it: autostart on, `on_crash` restart. The scheduler never moves it and
needs no agent connection to bring it back after a host reboot. The restart is a toggle: autostart off
means the VM stays off after a reboot until someone starts it. SVMM being down changes nothing for it.

**Cluster-managed** (`placement: :cluster`). The scheduler decides where the VM runs, so the agent never
starts it by itself: autostart is **off**. After any (re)connect the agent sends its current state (the
existing registration and VM sync) and then **waits for the scheduler**, which answers with what to do:

* start a VM that should run here (or create it, from the stored spec or XML),
* leave it alone when it is already right,
* stop or undefine a copy that is stale because the workload now runs, or ran last, elsewhere.

No new message is needed for this: it is the sync that already exists plus ordinary commands
(`create_vm`, `define_vm`, `start_vm`, `stop_vm`, and new `undefine_vm` and `set_autostart`). The
workload carries a **generation** and its current host, so the reconciler can tell the current copy
from a stale one when a partitioned host reconnects with its VM still running.

What the scheduler does with a cluster-managed VM that is not running:

1. If the host's agent is connected, start it there (a host that rebooted).
2. Otherwise, and only if the workload is tagged `failover: :on_goodbye` or `:on_loss` (default
   `:none`: never moved), create or start it on another host after `restart_grace` (default 5 minutes
   from the `goodbye` or the stream drop; a `goodbye` with reason `reboot` waits all of it).

The cost of this mode: while SVMM or the agent connection is down, a rebooted host leaves its
cluster-managed VMs off. Workloads that cannot accept that should be pinned.

**Agent `goodbye`** (agent to server): reason `reboot`, `poweroff`, `maintenance` or `agent_restart`
(reboot versus poweroff read from systemd, best effort). There is no server to agent notice; if SVMM
goes down the hosts keep running unmanaged and the agents reconnect with backoff, and SVMM judges nothing
down until agents have had time to reconnect after it starts.

**Shared storage and live migration** build on the same mode. A cluster-managed VM on shared storage
(with libvirt's lock manager, `virtlockd` or `sanlock`, to stop two hosts writing one image) can be moved
by live migration (§23.5) instead of being restarted. Without shared storage a failover recreates the VM
with a new disk, so it suits stateless workloads. A silent stream drop does not prove a host is dead,
hence the grace period; fencing (§21.22: IPMI or Redfish, started by an operator) exists, but the failover does not use it yet.

### 23.5 Cluster and live migration

* A cluster is the migration and failure domain.
* Compatibility between two hosts: architecture and machine type, a common CPU model (not
  `host-model`/`passthrough`), the same networks and pools, shared storage or copy-storage, host to host
  libvirt connectivity. System connections only.
* Agent action `migrate_vm` on the source agent, with a progress event.
* A workload tracks its VM by UUID wherever it is; a VM reported by two agents during a migration is not
  `:ambiguous_vm`.
* Cordon (no new placements) and drain (evacuate by migration, else restart) per host.
* **Live migration (vMotion)** is `migrate_vm`: libvirt's peer-to-peer migration from the source host to the
  target's libvirt, over `qemu+tls` (the agent certificates, as for the agent channel) or `qemu+ssh`. One
  command, progress events with the data transferred and the downtime, an abort, and options for bandwidth,
  auto-converge, post-copy and maximum downtime. A pinned or SAP VM moves only to a host with the same CPU
  layout, huge pages and vhostmd; a VM with passthrough devices does not move live.
* **Storage migration (storage vMotion)** moves disks, not the VM: on one host, `virDomainBlockCopy` copies a
  running VM's disk to another pool and a pivot switches the VM to the copy (a shut-off VM uses the volume copy
  and a redefine); between hosts that share no storage, `migrate_vm` with copied storage (non-shared disks over
  NBD) moves both. It makes sense where storage is local or a pool is being retired; between hosts that share a
  pool the data does not move at all. The source volume is deleted only after the pivot and only on request.
  Refused: shareable and block disks, a backing chain or external snapshots (as for clone), a target pool
  without room, a session connection.

### 23.6 Order

1. `Placement` refactor and reservations (no new behaviour). **Done**, see §23.3.
2. Workloads and reconciler: replicas and spread, status and reasons in the UI.
3. `goodbye`, autostart, host-loss failover.
4. Cordon, `migrate_vm`, compatibility checks.


### 23.9 Management modes and VMs created outside SVMM (decided)

**Step 1 is done** (mocks and the lab host): `Svmm.Workloads` keeps `workloads/<vm_uuid>` in EKV (`created` or `adopted`); the result of a `create_vm`, or of a `define_vm` with `new: true` (what `SvmmScheduler.create_vm/2` sends; an XML edit does not), records a VM as created; the agent writes `<svmm:origin>created</svmm:origin>` in the metadata of the XML it builds, and the server counts that marker as managed too (a hint: a hand copy of such an XML has it). `Svmm.Inventory` gives every VM `origin` (`managed`/`external`) and `origin_source`, `adopt_vm/3` and `adopt_cluster/2` adopt (a host outside any cluster refuses). The VM list shows an *external* badge and filters on origin (`?origin=` in REST), the VM page has an *Adopt* button, the cluster page counts external VMs and has *Adopt all*, REST `POST /vms/:agent_id/:uuid/adopt` and `POST /clusters/:id/adopt`. The built-in Default cluster (`Svmm.Topology.ensure_default_cluster/0`, id `default`) takes new hosts and, once at start, the hosts without a cluster; it cannot be deleted. The cluster mode itself (unmanaged is the only one) comes with step 2.

Each cluster has a management mode:

* **unmanaged**: nothing is reconciled; VMs are labelled and shown (today's behaviour plus the label).
* **reactive**: only workloads marked `cluster-persistent` are reconciled (recreated, restarted, failed over). Other VMs are shown, labelled and never touched.
* **full**: strict reconciliation. A VM found on a host of the cluster that has no workload is *quarantined*: stopped, its libvirt autostart disabled, its definition and disks kept, labelled `quarantined`. Undefining it is a separate, explicit action. Disks are never deleted automatically.

**Origin.** Every VM is `managed` (created by SVMM, or adopted) or `external` (found without a record). The server record is the authority. A small `<metadata>` element in SVMM's own namespace carries the workload id in the domain XML, so a VM is recognised after the loss of the server's data and shows to `virsh` users; it never holds a secret, and XML edits must keep it. The server writes the workload first and assigns the VM's UUID itself (injected in the XML), so the VM's first event matches its record and is not taken for an external one.

**Policies are per cluster, so adopting a VM needs a cluster.** A new host joins a built-in **Default** cluster, in *unmanaged* mode, until an operator moves it; hosts that are unassigned today move there once. Moving a host applies the mode of its new cluster. Adopting makes an external VM a workload of the host's cluster.

**No loop.** Quarantine keeps the definition, and a stopped VM with autostart off does not come back after a libvirt restart. If something else keeps recreating or restarting VMs (a configuration management tool, a script), a circuit breaker stops acting after N actions on the same name or UUID in a window, marks it `blocked: recreated by something else` and raises an alert; the VM is stopped and left for the operator. An external VM must also be seen for a grace period, with the host fully synced, before any action.

**Switching a cluster to full** is guarded: every VM already there is external, so the UI first offers *adopt all current VMs*, shows a preview of what would be quarantined, and the cluster starts in dry-run (it only reports what it would do) until the operator confirms. A per-cluster kill switch pauses the reconciler.

Order: (1) origin label, shown in the VM list with a filter, an *Adopt* action and the Default cluster, no automatic change; (2) workload store, `cluster-persistent` and the reactive reconciler; (3) full mode with preview, quarantine, circuit breaker and kill switch; (4) failover with fencing (§23.4, §21.22).

### 23.7 CPU pinning, PCI and GPU passthrough (for SAP and similar)

These tie a VM to hardware, in two different ways:

* **CPU pinning, NUMA, huge pages** (SAP HANA is the case in point) tie a VM to one host. Such a workload
  is **pinned** (§23.4).
* **PCI and GPU passthrough** work in **both** placement modes (cluster-managed: on any node of the
  cluster that has a free matching device). A passthrough VM cannot be live migrated,
  but a cluster-managed one can still be started or restarted on any host that has a free matching device.

How a device is asked for depends on the mode:

* **Pinned:** a PCI address on the named host.
* **Cluster-managed:** a **device class** and a count (for example "1 GPU, vendor 10de, product 2684"), not
  an address. The scheduler places the VM on a host with that many free devices of that class, and maps the
  class to the actual addresses of the host it chose when it builds the XML.

Needed in the VM spec and the XML builder:

* **CPU pinning:** `<cputune>` (`vcpupin`, `emulatorpin`, `iothreadpin`), explicit vCPU topology, NUMA
  (`<numatune>`, `<cpu><numa>`), huge pages (`<memoryBacking>`), `cpu mode=host-passthrough` (also blocks
  migration).
* **Passthrough:** PCI devices as `<hostdev>` through VFIO (GPUs, NICs, NVMe, SR-IOV virtual functions).
  The whole IOMMU group goes together, which for a GPU includes its audio function. UEFI firmware is
  usually needed for a GPU guest, so the builder and the gates must agree on it.

Needed from the host (agent reports, like `host_resources`):

* NUMA topology (nodes, CPUs per node, memory per node, huge pages free).
* Host devices (`virNodeDeviceList`: PCI address, vendor and product, class, IOMMU group, driver in use,
  whether bound to `vfio-pci`). **Reported:** the PCI devices (`HostResources.devices`, from
  `virConnectListAllNodeDevices`) and the host's own network interfaces (`HostResources.interfaces`, from
  `/sys/class/net`: physical cards, bridges, bonds, VLANs, with link, speed, MTU, addresses, the bridge or bond
  a port belongs to, and the driver; the taps and veth ports of VMs are left out). Both are shown on the host page.
  Each device is marked assignable or not, with the reason (the host uses it: the boot display, the controller of
  a host disk, a NIC that is up; its IOMMU group has a device the host uses; the IOMMU is off).
* Gates (`Svmm.Capabilities`): IOMMU enabled, VFIO available, huge pages configured.
* Already reported in the registration: the **CPU generation** (`HostHardware.cpu_generation`, the host CPU model
  libvirt names, such as `Cascadelake-Server`: it decides which hosts a VM can live migrate between), the **OS
  release** (`OperatingSystem.id`, `version_id`, `version` and `kernel`, from `/etc/os-release` and the kernel)
  and the active **TuneD profile** (`HostCapabilities.tuned_profile`, from `/etc/tuned/active_profile`, empty when
  TuneD is not installed). The host page shows the CPU generation and the profile. Still to use: the scheduler
  refusing a migration to an older CPU generation, and a gate for SAP hosts that checks the profile.

Placement and bookkeeping (**done**, server 0.6.0 and agent 0.6.0, proto v0.11.0; tried with mocks and unit tests only):

* **Claims** (`Svmm.HostClaims`). What a VM holds exclusively is read from its saved definition, so a VM made
  from raw XML or outside SVMM counts too: the host CPUs of its `<vcpupin>` (exclusive), of its `<emulatorpin>`
  and `<iothreadpin>` (housekeeping: they may share CPUs with each other, never with another VM's vCPUs), the
  huge pages of its memory (`<memoryBacking>`, per page size) and its `<hostdev>` PCI addresses. Every VM
  defined on the host counts, running or not, as memory does.
* **Checks.** A create (spec or raw XML) is placed only where its claim fits next to the claims of the host's
  VMs and of the creates in flight: no CPU pinned by another VM, the huge pages of all of them within what the
  host reserves (`Svmm.HugePages.configured_kib/2`; unknown is not checked), no device given twice. Automatic
  placement skips such a host (`:resources_taken`, with the sentence in `detail`); a named host is refused
  (`{:resources_taken, text}`, REST 409), although its memory is still not checked. A new tuning
  (`change_vm_settings`) is checked the same way, without the VM itself. `SvmmScheduler.Reservations`
  keeps each create's claim with its memory until the VM is in the inventory.
* Not counted: VMs whose vCPUs float (keeping them off pinned CPUs is the host's job: `isolcpus` or systemd
  `CPUAffinity`), huge pages per NUMA node (only per host), a clone of a pinned VM (it copies the pins and
  devices, so the two conflict until one is changed; not refused).
* **Passthrough** (`Svmm.Passthrough`). A new VM asks by address (`host_devices`, a pinned workload) or by kind
  (`device_requests`: vendor, optional product, count; a cluster-managed one). The scheduler resolves the request
  on each candidate host against its report (assignable and free), completes each IOMMU group (PCI bridges
  excepted; every device added must be assignable and free too), and sends the addresses (`VmSpec.host_devices`,
  proto v0.11.0). The agent builds a managed VFIO `<hostdev>` for each and refuses, before it makes anything, a
  device it does not report, one not assignable, an incomplete group and a session connection. An older agent
  would ignore the field, so the server sends devices only to svmm-agent 0.6.0 or later (or a `dev` build):
  `{:devices_unavailable, text}` otherwise. Not built: adding or removing devices of an existing VM, mediated
  devices, the create form (REST only), a device's NUMA node in placement.
* **Placement mode** (`Svmm.PlacementMode`, §23.4). A VM whose definition pins CPUs, binds memory to host NUMA
  nodes or has `<hostdev>` is *pinned*; any other is *cluster-managed*. Huge pages, locked memory,
  `host-passthrough` and vhostmd do not pin. The VM page shows it and REST has `placement` (mode, reasons, what
  it holds). Until the workload store (§23.1) keeps a VM's device request, a VM created with
  `device_requests` reads as pinned, since its definition has the addresses.
* A VM holding a passthrough device is excluded from live migration and from drain by migration (§23.5);
  draining a host restarts it elsewhere, if its workload allows and a matching free device exists (not built).
* Still to do: the host page showing which CPUs and devices are free or taken.

Later: mediated devices (vGPU through `mdev`) as a way to share one GPU between VMs.

**SAP host monitoring (`vhostmd`).** SAP requires the guest to see metrics of the host it runs on, which on
KVM `vhostmd` provides: a daemon on the host that collects host metrics and hands them to each guest, for
the guest to read (`vm-dump-metrics`). SAP's rule for the libvirt XML is that the **domain XML builder must
configure a communication channel into the guest**, preferably a **virtio-serial UNIX channel**:

    <channel type='unix'><target type='virtio' name='org.github.vhostmd.1'/></channel>

or else a **read-only shared-memory virtual disk**. To support it:

* The VM spec has an option "vhostmd metrics". The builder (`internal/domainxml`) then adds the channel
  above, named `org.github.vhostmd.1`; libvirt picks the socket path and `vhostmd` finds it in the domain.
  The read-only shared-memory disk is the fallback, used only when the channel cannot be.
* The agent reports whether `vhostmd` is installed and running, next to the other available tools. This is
  a gate: `Svmm.Capabilities` answers `:no` on a host without it, and a VM that asks for it is not placed there.
* A VM defined from raw XML is passed to libvirt untouched, so the page tells the operator when an SAP
  workload's XML has neither the channel nor the disk.
* The VM page shows that the channel is attached.
* SVMM does not install or configure `vhostmd`; the host setup is documented.
* It adds a host dependency to a pinned workload, so a "SAP" profile (pinning, NUMA, huge pages,
  `host-passthrough`, vhostmd) is offered only on hosts that can do all of it.

### 23.8 Connection type decides what is offered

The agent normally runs on a **system** libvirt connection; a **session** one is the exception, for hosts
where system is not possible. Capabilities follow the connection (`Svmm.Capabilities.gate/3`):

* Session connections get **no** PCI or GPU passthrough (VFIO needs root), no CPU pinning that needs host
  privileges, no graphical console relay and no system networks. The agent reports these as
  unsupported, and the server also derives it from `connection_type`.
* A host with both connections uses the system one for all of this (§21.9).
* The scheduler never places a workload that needs one of these on a host that only has a session
  connection, and never counts such a host's devices as available.
* **What cannot be done is not offered.** Forms and pages leave the option out for a host where the gate is
  `:no`, and with "Automatic" host they offer it only if some host of the cluster can do it. `:unknown`
  (agent did not say) stays available and the agent has the last word, as today.

**PXE** depends on the VM's network, not on the connection type. The server is external (SVMM does not run
one and cannot check it). PXE is offered when the VM is attached to the LAN: a host bridge or macvtap on a
system connection, or on a session connection only when the agent reports a working `qemu-bridge-helper`.
A libvirt NAT network or session user-mode networking cannot reach an external PXE server, so PXE is not
offered there. This needs the Create VM form to let the operator attach the VM to a host bridge (the agent
reports the host's bridges) and the builder to put the network device first in the boot order. The host
also needs the iPXE ROMs for QEMU (usually the `ipxe-qemu` package); the agent should report if they are
missing.

### 23.10 Workloads API v1 (store and routes built, no reconciler)

**Built:** the store (`Svmm.WorkloadSpecs`, EKV `workload_specs/<id>`, not the `workloads/` records of
§23.9) and the four `/workloads` routes (`SvmmWeb.API.WorkloadController`, schemas in
`docs/rest_api.yaml`). **Not built:** the reconciler, so a stored workload has no effect on any VM and its
`status` is always `pending`; the adopt route; `cloud_init` and `host_selector`, which are refused with 422.

The REST contract for §23.1 workloads, so `svmmctl`, the UI and gitops speak to one store. A PUT only
stores; the reconciler (§23.2) will be the only thing that creates, starts, stops or moves a VM. Nothing here
changes `/api/v1/vms`: a workload points at its VM by uuid, and the VM routes keep working on it.

#### Routes

Permissions are those of `Svmm.Auth.Policy`: `view` is any role, `manage` (as for `POST /vms`) is
`power_user` or `admin`. Who sees a workload follows its cluster, as for VMs; outside it is a 404. A pinned
workload is in the cluster its host has now; the others keep the cluster they were stored with.

| Route | Permission | What it does |
|---|---|---|
| `GET /api/v1/workloads` | view | Workloads the caller can see; filters `cluster_id`, `managed_by`, `phase` |
| `GET /api/v1/workloads/:id` | view | One workload: `spec`, `status`, `generation`; `ETag: "<generation>"` |
| `PUT /api/v1/workloads/:id` | manage | Create (`If-None-Match: *`) or replace (`If-Match: "<generation>"`) the spec |
| `DELETE /api/v1/workloads/:id` | manage | Removes the workload, no VM and no disk; honours `If-Match`. `remove_storage` is accepted and does nothing until there is a reconciler |
| `POST /api/v1/vms/:agent_id/:uuid/workload` | manage | **Not built.** Turns an existing managed VM into a workload (adopt, §23.9) |

`:id` is the VM uuid, lower case 8-4-4-4-12. It is the identity for the life of the workload, also after a
failover: the reconciler creates the VM with that uuid (`VmSpec.uuid`, proto v0.4.0). v1 covers workloads of
**one replica**, so one workload is one VM. Workloads with several replicas (§23.1) need one uuid per replica
and a workload id of their own; they are not part of v1.

#### Spec

The fields of `POST /vms` `vm` (name, memory_mib, vcpus, firmware, network, disk, source, tuning) plus:

* `placement`: `{"pinned": host_uuid}` or `{"cluster": cluster_id}`; `host_selector` beside `cluster` is not
  built. A create without `placement` follows the rules of `POST /vms`: an admin may leave it out (the workload is then
  in no cluster and only admins see it), a user with one cluster gets that one, others must say it.
  A replace without `placement` keeps the cluster the workload is in.
* `lifecycle`: `create` (made once, then left alone), `libvirt-autostart` (pinned only; the agent sets
  autostart) or `cluster` (the reconciler restarts it, on another host when `failover` allows; §23.4).
* `failover`: `none` (default), `on_goodbye`, `on_loss`; `restart_grace` in seconds (default 300).
* `power`: `running` or `stopped`, the desired power at creation. A stop from the UI or CLI later is kept.
* `orphan`: what the reconciler does when gitops drops the workload, `enforce` (keep it from starting) or
  `strict` (delete the VM and its disks, as answered in #4). Default from the cluster.
* `cloud_init` (**not built**, refused: it can hold passwords that every viewer would read): `user_data`, `meta_data`, `network_config`; the agent builds the seed ISO (TODO, "Cloud-init
  install"). Never stored in the domain XML (TODO, "Never persist secrets").
* `managed_by`: free text set by the writer, for example `gitops:<repo_id>`. A PUT whose `managed_by`
  differs from the stored one is refused (409 `managed_elsewhere`) unless `force=true`, so two writers do not fight.

Unknown fields are refused with 422 and the field named (today `VmSpec.normalize/1` drops them).
`GET` returns the `spec` exactly as the last PUT stored it: the server adds no defaults and normalises no
value in it. Defaults it applies go in `status`, so a client that compares its file with `spec` sees no change
when nothing changed.

#### Status

Until there is a reconciler every workload has `phase` `pending`, no host and no agent, empty `reasons` and
`observed_generation` 0. The rest is the design. Written only by the reconciler:

* `phase`: `pending` (not placed yet), `creating`, `running`, `stopped`, `failed`, `orphaned`.
* `host_uuid`, `agent_id`: where it runs or last ran.
* `reasons`: the list of `{host_uuid, reason}` from `Placement.evaluate/4` when it cannot be placed.
* `restart_required`: the spec changed in a way that needs a power cycle.
* `incarnation`: the generation counter written in the domain `<metadata>`; a copy with a lower one is stale.
* `genid` (x86 only): last seen value; a change SVMM did not make means a revert or clone outside SVMM.
* `observed_generation`: the spec generation the reconciler last acted on.

#### Concurrency

Every PUT raises `generation`, and a delete keeps the last one, so a generation is never used twice for an id.
Each write is one EKV compare-and-set on the record that was checked. `If-Match` with an older one gets 412; a create on an id that exists gets 412
with `If-None-Match: *`. A `DELETE` with `If-Match` on an older generation gets 412 too, so a writer that read
the workload before someone else changed or took it over does not remove it; gitops always sends it when it
prunes. The `ETag` names the spec generation only: the reconciler changes `status` without changing it, so a
`GET` never answers 304 and a reader that wants fresh status reads again. Placement holds memory for in-flight creates (§23.3 reservations), so two workloads
placed at once do not land on the same last gigabytes.

#### Errors

* Size and types: a `spec` over 64 KiB of JSON, or a field of the wrong type, is a 422 with
  `spec` or that field in `fields`; numbers as text are accepted.
* Audit: `name` and `managed_by` are cut to 255 characters in the detail, also for a refused request.

The usual shape `{"error": {"code", "message", "fields"}}`: 404, 409 `managed_elsewhere`, 412
`generation_mismatch`, 422 with `fields`, 428 `precondition_required` for a PUT with neither `If-Match` nor
`If-None-Match`, 503 `unconfirmed` when the store did not say whether the write was done (read it again).

### 21.12 UI organisation

The nav is Overview (`/`), Clusters, Hosts, VMs. "Infrastructure" (`/server`, the state of the SVMM control plane) is in the user menu: it is operations of SVMM itself, not needed all the time. The host page follows Cockpit: VMs first with per-row actions, then collapsed network and storage cards with expandable rows, then connections, hardware and capabilities. The hosts list expands each host's agent connections. Networks and storage have no top-level page; a cluster-level view would be derived from the hosts and is not built. See `docs/inventory-views.md`.

### 21.13 Deleting a VM and editing its XML

`delete_vm` (`vm_uuid`, `remove_storage`) goes through the scheduler to the agent that owns the VM. The agent destroys the VM if it runs, undefines it with NVRAM, snapshot metadata and managed save, and with `remove_storage` deletes the file disks only this VM uses, through the libvirt storage API (`LookupStorageVolByPath`): never a CD-ROM, a read-only or shareable image, a block device, or an image another VM of the host uses. The result data lists `removed` and `kept` paths; the agent then reports the VM as `CHANGE_REMOVED`. Editing the XML of a VM is `define_vm` pinned to the VM's agent: libvirt updates the persistent definition of the same name and UUID, and it applies at the next start. For that the agent reports the persistent XML (`VIR_DOMAIN_XML_INACTIVE`) of each VM; the live XML is read only for consoles.

### 21.14 Volumes and CD-ROM media

Volumes of a storage pool are not part of the topology: they are fetched on demand. The host page's "Volumes" button sends `list_volumes` (`pool`) to the host's agent; the agent answers with a `pool_volumes` event (`pool`, `volumes`, `truncated`; at most 500 volumes, sorted by name). `Svmm.Agents.PoolVolumes` (ETS, owned by `RuntimeTables`) keeps the last answer per agent and pool with its time, so the page shows it with its age and a refresh button. `delete_volume` (`pool`, `name`) removes one; the agent refuses a volume a defined VM uses, and the UI disables the button with the names of those VMs.

`change_media` (`vm_uuid`, `target`, `path`) inserts an image in a CD-ROM drive of a VM, or ejects it when `path` is empty. The agent updates the saved definition and, when the VM runs, the live one too (`UpdateDeviceFlags` with CONFIG|LIVE). The VM page offers the drives of the VM, with ISO images of the pools already listed as suggestions; a typed path must be absolute. Creating volumes is not done yet.

### 21.15 VNC console toolbar

Both VNC consoles (inline and pop-out window) share `assets/js/vnc_console.js` and the `ConsoleToolbar` component. The toolbar has: Ctrl+Alt+Del, a "Send key…" list (Alt+Tab, Alt+F4, Ctrl+Esc, Super, Print Screen, Ctrl+Alt+F1/F2/F3/F7, Ctrl+Alt+Backspace), full screen (requests the browser's keyboard lock in Chromium so Esc and Alt+Tab reach the guest), size (fit the window, real size with scrollbars, or ask the guest to resize to the window, which needs guest support) and picture quality (low/medium/high). Size and quality are remembered in the browser (`localStorage`). The serial console has no toolbar. Not yet: clipboard sync, VNC resolution presets.

### 21.16 REST API, tokens, roles and audit

`/api/v1` (`SvmmWeb.API.*`, contract in `docs/rest_api.yaml`) exposes the same operations as the UI through the same entry points (`Svmm.Inventory`, `SvmmScheduler`), so there is no second implementation. Writes are asynchronous: `202` plus a command id, read the result at `/commands/:id`. Consoles are not in the API.

- **Authentication**: `Authorization: Bearer svmm_<id>_<secret>`. `Svmm.Auth.Tokens` stores only the SHA-256 of the secret in EKV; tokens are created on the UI page `/account/tokens` or by `POST /tokens`, have a role and an expiry, and are re-checked against the user on every request (deleting a user or lowering their role takes effect at once). `SvmmWeb.API.Auth` is the one place that knows the scheme: JWT will replace it (`Svmm.Auth.Policy.principal/2` is what it must produce).
- **Authorization**: `Svmm.Auth.Policy`. Three roles: `viewer` sees VMs only (and their console in the UI); `power_user` does everything on the clusters an admin selected (hosts, volumes, create/delete VMs, edit XML, power, CD-ROM) and creates VMs only in those clusters; `admin` sees every cluster and manages clusters, host assignment, users (including which clusters a user gets), tokens of others and audit. A token can only lower its user's role. The clusters of a viewer or power user are in their user record (`clusters`, set by an admin with `PATCH /users/:name`); everything outside answers 404, including commands, volumes and hosts. Hosts without a cluster are admin-only. The old role name `operator` is read as `power_user`.
- **Audit**: `Svmm.Audit` (EKV, `audit/...`, 180 days). `SvmmWeb.API.AuditPlug` records every non-read request and every 401/403 with actor, token id, action, target, status and IP; controllers name the action with `SvmmWeb.API.audit/4` (kept in the process dictionary so refused requests keep their name). No secrets or XML bodies are stored. Refused requests without a valid token are counted per address (an IPv6 /64 network) and hour, and only the 1st, 10th, 100th, 1000th... get an entry, with the count in `detail.times`. After 20 addresses in an hour the rest are counted together, so people without an account cannot fill the store. Behind a proxy (`WEB_TLS=proxy`) the address is the last one of `X-Forwarded-For`.
- **Not yet**: no rate limiting of failed token attempts; the audit pruning runs on writes.

### 21.18 Roles, cluster scope and audit in the web UI

The UI enforces the same `Svmm.Auth.Policy` as the API, in three places, all in `svmm_web`:

- **Pages** (`SvmmWeb.Permissions`, one table): `on_mount {SvmmWeb.UserAuth, :authorize}` assigns the `:principal` and sends a user to `/vms` when their role may not open the page (a viewer on `/` just goes on to the VMs). Viewers get VMs and consoles; power users add overview, clusters (read-only), hosts and VM creation; admins add Infrastructure and Users. The navigation shows only what the role may open.
- **Sessions** (`SvmmWeb.UserAuth`): a session ends when the password changes, when the user is deleted, and 24 hours after the login. After any change of a user (password, role, clusters) the open pages of that user connect again and get what is valid now, and the consoles close. A page that stays open is not closed by the 24 hours alone, and API tokens do not depend on the password.
- **Events**: the same hook attaches a `handle_event` check. An event needs `:operate` unless the table lists it as open (filters, sorting, console) or admin-only (cluster create/rename/delete, host assignment, everything on the Users page). A refused event shows "Your role does not allow that action" and nothing is sent. The buttons are hidden for roles that cannot use them, but the check does not depend on that.
- **Scope**: `SvmmWeb.Scope` narrows hosts, VMs, connections, clusters and the overview counts to the clusters of the principal; a host or VM page of another cluster answers "not found". Creating a VM through "Automatic" stays inside the user's cluster (a user with several clusters must pick a host).

Every changing event is written to `Svmm.Audit` as `ui.<page>.<event>` (for example `ui.vm.show.nic_add`) with `via: :session`, also when refused (`outcome: :denied`). Only whitelisted parameters are kept (`SvmmWeb.Permissions.safe_detail/1`: names, uuids, macs, ops), never passwords, secrets or XML. When the event names nothing, the target is the host or the VM of the page. The Users page and the password page write their own entries with the API's action names (`user.create`, `user.update`, `user.delete`, `user.revoke_tokens`, `user.password`). An admin cannot delete themself or take their own admin role away.

### 21.19 VM interfaces, storage pools and guest capabilities

- **`change_interface`** (`ChangeInterfaceCommand`, VM-resolved by the scheduler): ops `add`, `edit`, `remove`, `set_link`. The agent reads the saved definition, finds the NIC by MAC, and applies add, remove and plug/unplug to the running VM and the definition (`AttachDeviceFlags` and friends with LIVE|CONFIG); `edit` changes the definition only, and a new MAC needs a shut-off VM (done as detach and attach). A MAC the VM already has is refused.
- **`create_pool`, `pool_action`** (agent-pinned like the network commands): directory and NFS pools, start, stop, delete, autostart, refresh. Delete stops an active pool, optionally deletes its volumes, and is refused (`INVALID_STATE`) while a VM disk lies in the pool's directory or names the pool. A pool defined but not started is kept so the failure can be seen and fixed.
- **Guest capabilities**: `HostCapabilities.guests` has one `DomainCapabilities` per guest architecture and machine type (aliases such as `pc`, `q35`, `virt`; their versioned targets are skipped) and `guest_machines` lists every machine type. `domain` stays the host's own architecture.
- REST: `POST /connections/:agent/networks`, `POST /connections/:agent/networks/:network/actions/:op`, `POST /connections/:agent/pools`, `POST /connections/:agent/pools/:pool/actions/:op`, `GET|POST /vms/:agent/:uuid/interfaces`, `PATCH|DELETE .../interfaces/:mac`, `PUT .../interfaces/:mac/link`.

### 21.20 Host devices, host interfaces and VM IP discovery

- **Host PCI devices and host interfaces** travel in `host_resources` (new `devices` and `interfaces` lists, additive; an older agent sends neither and the lists are empty). The agent reads PCI devices from libvirt (`virConnectListAllNodeDevices`, PCI only) and interfaces from `/sys/class/net`. They belong to the machine, so the host page shows the report of the system connection (or the first connection that has one).
- **VM IP addresses** are a separate event, `io.svmm.agent.vm_addresses.v1`, every 30 seconds, so a slow guest agent cannot delay usage or resources. For each running VM the agent asks libvirt (`virDomainInterfaceAddresses`) for three sources in order of trust, in parallel for up to 8 VMs:
  1. **agent**: the guest agent inside the VM. It also sees addresses libvirt did not hand out (static IPs, bridged NICs). Needs `qemu-guest-agent` and its channel; without it the source is skipped.
  2. **lease**: the DHCP lease of a libvirt network (the VM must be on such a network).
  3. **arp**: the host's ARP table. Works for any VM that spoke lately, but gives no netmask.
  An address that several sources report keeps the most trusted one. The guest's loopback is dropped. A VM with no address is left out.
- The server keeps them in `Svmm.Agents.VmAddresses` (memory only, replaced by every report, ignored after 120 seconds without one). The VM page shows them next to each NIC (matched by MAC) with their source; the REST API has `addresses` on a VM and `devices` and `interfaces` under a connection's `resources`.
- **Not done:** using the PCI devices to place passthrough VMs (§23.7), and discovering VM addresses on a host whose VMs are on a bridge with neither a guest agent nor traffic (nothing sees them).

### 21.21 Disk and shared directory capabilities, and what is next for networking and storage

**Reported by the agent** (additive proto fields, from `virConnectGetDomainCapabilities` and `qemu-img`):

| Field | Meaning |
|---|---|
| `DomainCapabilities.disk_devices` | kinds of disk: `disk`, `cdrom`, `floppy`, `lun` |
| `DomainCapabilities.disk_models`, `disk_bus_types` | controller models (virtio, virtio-transitional, ...) and buses |
| `DomainCapabilities.filesystem` | can the hypervisor share a directory; absent (`nil`) when libvirt does not say |
| `DomainCapabilities.filesystem_drivers` | `path`, `handle`, `virtiofs` |
| `DomainCapabilities.memory_backing_sources` | `file`, `anonymous`, `memfd`: virtiofs needs shared memory (`memfd` or `file`) |
| `HostCapabilities.image_formats` | formats `qemu-img` handles, among raw, qcow2, qed, vdi, vhdx, vmdk, vpc |
| `available_tools` | now finds `virtiofsd` in `/usr/libexec` and `/usr/lib/qemu`, where distributions put it |

The `shared_directories` gate (`Svmm.Capabilities`) uses them when the agent reports `filesystem`: it is `yes` only with virtiofs offered, a shared memory source and `virtiofsd` installed; an agent that does not say keeps the old libvirt version rule. The host page lists disk kinds, controller models, shared directory drivers (with "virtiofsd not found") and image formats.

**What is missing, in the order I would do it** (all in `TODO.md` sections 3 and 4):

1. *Cluster checks* (goal 3 of the wiki, the reason SVMM exists). Both are comparisons of data the server already has:
   - **Network:** the virtual networks and host bridges of every host of a cluster (name, mode, subnet, bridge, link, MTU), and the hosts a VM cannot start or migrate to because its network is missing.
   - **Storage:** a pool that should be shared is defined identically on every host (source, target, mounted, free space).
2. *VM disks and shared directories in the UI*: add, edit and detach a disk, add and remove a virtiofs share. The gates and capabilities are done, so the forms can offer only what the host reports. Needs the XML builder (`<filesystem>`, `<memoryBacking>`) and agent commands, like the NIC ones.
3. *Volumes*: create, resize, clone and convert, plus download from a URL (§21.30) and, not yet, upload.
4. *Network editing and discovery*: NIC source picker from the host's bridges (now reported), DHCP leases, static DHCP entries, a duplicate IP or MAC warning from the discovered addresses, search VMs by IP.
5. *Monitoring*: pool capacity alerts, over-commit warning for thin images, disk I/O in the usage report.
6. *Later*: more pool types (LVM, iSCSI, Ceph, ZFS), snapshots and backups, NIC options (MTU, VLAN, bandwidth, macvtap, Open vSwitch), IPv6 and port forwarding.

**Done** (mocks only, nothing tried against a real libvirt): items 1, 2 and 3 above except upload and download.

* `Svmm.ClusterCheck` compares the networks, host bridges and pools the hosts of a cluster reported (also the free space) and lists what a VM cannot start or move because of it; the page `/clusters/:id` and `GET /clusters/:id/checks` show it.
* Commands `:change_disk` (add: volume, path or new image; edit: cache, discard, io, bus, readonly, shareable; remove with `delete_image`), `:change_filesystem` (virtiofs, saved definition of a shut-off VM; the agent adds a memfd shared memory backing) and `:change_volume` (create with optional backing, resize grow-only, live through `virDomainBlockResize` when a running VM uses it, clone with format conversion). All go through `SvmmScheduler.submit/2`; VM actions are placed on the VM's agent, `:change_volume` needs `agent_id`. Parameters are allow-listed in `Svmm.Agents.Command`.
* The agent answers a volume command with `{"path"}` in the result data, then sends the pool's volumes again and the resources report, so the page updates by itself.
* UI: `SvmmWeb.DeviceComponents` (disk forms, shared directories) on the VM page, gated by `Svmm.Capabilities`; the host page has New volume, Resize or clone. REST: `/vms/:agent_id/:uuid/disks`, `/filesystems`, and `POST` on `/connections/:agent_id/pools/:pool/volumes`, `/resize`, `/clone`.
* **Not done**: streamed upload from the browser (see §21.30; download from a URL is done), controller model and iothread, volume convert in place.

**Tried on a real libvirt host** (lab.local, libvirt 12.4, QEMU 11, system and session agents, TLS; steps in the wiki Installation guide, section 5). What it found, all fixed:

* `image_formats` was always empty: qemu-img 11 prints "Supported image formats:" over several lines.
* Volume `format` was always empty in listings (`target>format>type,attr` is not valid for `encoding/xml`), which also broke backing-file creation.
* A volume `backing` is named by its name in the pool (the server also accepts a path); a new disk image is `pool` + `volume` (the new name) + `size_bytes`, as the proto says.
* Detach with `delete_image` deleted the image of a disk a running VM still had open; it is now refused while the VM runs.
* The system and session connections of one machine reported different host UUIDs (an unprivileged libvirt cannot read the DMI UUID), so they appeared as two hosts. The agent now reports a hash of `/etc/machine-id`, falling back to libvirt's UUID.
* The agent never saw changes made outside SVMM (guest shutdown, `virsh`, crash). It now listens to libvirt's events (lifecycle, device added and removed, metadata change; `internal/libvirt/events.go`, `hypervisor.ChangeNotifier`) and compares the VM list when one arrives (a burst becomes one comparison), so `virsh destroy`, `virsh define` and a description edit show in under a second. A comparison every minute is the safety net, and a connection without events falls back to the 5 s poll (`WatchInterval`). Events were tried through a libvirtd restart: the agent registers again.
* New q35 VMs had no free PCIe root port, so a running VM could not take a disk or NIC (`No more available PCI slots`); they now get 12 root ports. A SCSI disk gets a virtio-scsi controller first (libvirt's default lsilogic has no slot on q35). A running VM only offers hot-pluggable buses in the UI.
* A VM created on a session connection used the system `default` network; it now gets user-mode networking. `POST /vms` takes `agent_id` to choose the connection of the host (system otherwise); virtual networks are refused on a session connection.
* REST disk and share JSON had keys such as `readonly?`; they are `readonly` now.

Still open from that run: the create form has no connection picker (REST only); the Leap minimal image in the ISO pool did not boot with the default hardware, so guest-side DHCP lease discovery was not seen (guest-agent discovery was); the browser forms were only checked by fetching the pages, not clicked.

**Next batch, done without protocol changes** (mocks only): everything the data already reported allowed.

* *NIC source picker*: `Svmm.NicSources` lists the virtual networks and bridges (host interfaces of kind bridge, and the bridges of the networks) of a connection. The add/edit form suggests them (a `datalist`), and `submit_nic` and `InterfaceController` refuse a network or bridge the host reported it lacks. A host that has not reported (or a session connection) is not checked.
* *Duplicate addresses*: `Svmm.ClusterCheck` adds `:duplicate_mac` (from the NICs of the VM XML) and `:duplicate_ip` (the addresses the guests reported, `Svmm.Agents.VmAddresses`; session VMs, loopback and link-local addresses are ignored). They are warnings: whether two VMs share a layer 2 network is not known. `check/3` takes the runtime data as options (`ips:`, `volumes:`). The VM search (`Svmm.Inventory.Query`, UI and `GET /vms?q=`) also matches an IP or a MAC.
* *Capacity*: the cluster checks already flagged pools with little free space. `ClusterCheck.for_host/2` gives the storage findings of one host, shown on its page, and `:pool_overcommit` is a warning when the volumes listed so far (`Svmm.Agents.PoolVolumes`, filled when someone opens a pool) have virtual sizes adding up to more than the pool's capacity.
* *Image formats*: `Svmm.Capabilities.volume_formats/1` and `check_format/2`: the volume and disk forms offer the formats `qemu-img` reported (qcow2 and raw), and the host page, `VolumeController` and `DiskController` refuse another one. Both are offered when the host did not report.
* *Cluster resources*: `Svmm.ClusterResources` is the matrix of networks and pools by host (missing, inactive, type, free space) on the cluster page and in `GET /clusters/:id/resources`.
* *Fencing* (§23.4): `Svmm.Fencing`, see below.

### 21.22 Fencing

The server powers a host off, on or back on through the host's management controller, without the agent: the agent may be what failed. It is the safety step before starting a VM elsewhere that uses a shared disk. SVMM never fences by itself; an operator does, from the host page or `POST /hosts/:uuid/fencing/power` (admin only, audited as `fencing.<action>`).

* `Svmm.Fencing.Redfish` talks to `/redfish/v1/Systems` with Req (basic authentication over HTTPS; the certificate is checked unless the settings say otherwise, since many BMCs have a self-signed one). `Svmm.Fencing.IPMI` runs `ipmitool -I lanplus ... -E chassis power ...` with the password in the environment, only when `ipmitool` is installed; SVMM adds no IPMI library. Actions: `on`, `off` (hard), `reset` (hard), `cycle`, and the power state.
* A Redfish controller may manage several servers. With one computer system, that one is used. With several, the settings must name the host's system by its id (`system`, for example `Blade2`), otherwise the request is refused and nothing is powered. A named system that is not in the list is refused too (only the first page of the list is read). When upgrading from 0.9.2 or older, set `system` on the hosts whose controller lists several: until then their fencing is refused, where it used to act on the first one.
* The address is a host name or an IP with an optional port (`Svmm.Fencing.Address`), an IPv6 address in brackets when a port follows (`[2001:db8::1]:623`). `http://` or `https://` before it is only for Redfish; without one it is HTTPS. For IPMI the port is given to `ipmitool` with `-p`. The audit trail does not keep the text of an address that is not valid: it could have a password in it.
* The settings are in EKV at `fencing/<host_uuid>`, never in the topology. The password is encrypted with AES-256-GCM under a key derived from `secret_key_base` (`Svmm.Fencing.Secret`; `config :svmm, :secret_key_base`), so changing the secret means entering the passwords again. The API never returns it; an empty password on update keeps the stored one, and is refused when the kind or the address changes or the certificate check is turned off, so a password goes only to the controller it was written for.
* A controller accepts a power off before the host is off. So `off` asks for the power state every 2 seconds, up to 30 after the controller accepted, and answers `confirmed: true` only when the controller says off. With `confirmed: false` the host may still run, and its VMs must not be started elsewhere. A failed question does not end the wait. The audit entry of the REST call has the same `confirmed`. The other actions answer as soon as they are accepted.
* BMC calls take seconds, so the page asks in an async task and shows the answer. Errors are told apart: not configured (409), controller refused or unreachable (502).
* **Not done**: fencing as a step of the cluster-managed failover (§23.4) and of host drain, refusing to start a VM elsewhere while its host is not confirmed off, and BMC passwords in an external secret store.

### 21.23 HTTPS of the web UI and the API

The server serves HTTPS itself; a reverse proxy is optional. `WEB_TLS` (read in `config/runtime.exs`, not at compile time) selects:

* `true` (production default): Bandit also listens with TLS on `HTTPS_PORT` (4443), with `WEB_TLS_CERT` and `WEB_TLS_KEY` (defaulting to the agent channel's `GRPC_TLS_CERT` and `GRPC_TLS_KEY`, so one certificate serves both). The plain listener on `PORT` (4000) only redirects, to the same host name the request used and the HTTPS port (`301` for GET and HEAD, `307` otherwise); HTTPS answers send HSTS (one year). The release refuses to start on a primary when the files cannot be read. A replica has no web server and needs none.
* `proxy`: plain HTTP behind a TLS proxy, redirecting unless `X-Forwarded-Proto: https` (what `force_ssl` with `rewrite_on` did before). The proxy must add the address of the client at the end of `X-Forwarded-For`, and only the proxy may reach the port (`LISTEN_IP=127.0.0.1`, or a firewall): whoever reaches it directly can say any address.
* `false`: no redirect, no HSTS. Development and tests are always this way unless configured.

The redirect is `SvmmWeb.Plugs.ForceHTTPS`, the first plug of the endpoint, driven by `config :svmm_web, :web_tls, mode:, https_port:`. It trusts `X-Forwarded-Proto` only in `proxy` mode, so on the plain port of a `true` setup a client cannot claim HTTPS. `localhost` and `127.0.0.1` are exempt in every mode (health checks, local `curl`).

Not done: reload of the certificate without a restart, ACME/Let's Encrypt, and a dedicated `WEB_HSTS` setting. A browser that saw HSTS for a name keeps using HTTPS for it (on any port) for a year, which matters when someone later switches to `WEB_TLS=false`; the wiki says how to clear it. `check_origin` of the sockets compares the page's host with `PHX_HOST` and the names in `PHX_HOST_ALIASES` (comma separated: names, IP addresses, wildcards; `config/runtime.exs`, tested in `runtime_origin_test.exs`), so the live pages need to be opened by one of those names. Without aliases Phoenix's own check against `PHX_HOST` applies.
### 10.4 Who may join, and what a replica holds (current state and plan)

**Today.** A replica joins with the Erlang cookie and, with cluster TLS, a certificate of the cluster CA (below). The primary has no allowlist and no approval step; every write reaches every connected node, and a copy of `EKV_DATA_DIR` is plain SQLite. Stored secrets: user passwords as PBKDF2-SHA256 (`pbkdf2-sha256$210000$salt$hash`), API tokens as a SHA-256 digest, BMC passwords as AES-256-GCM under a key derived from `secret_key_base`; nothing else is encrypted. The cookie also gives code execution on the primary, so it is the root credential of the installation. The runbook is in the wiki ("What a replica can read, and who can become one").

**Planned, in this order** (none is implemented; keep new code from assuming that "any node with the cookie is trusted"):

1. *Fencing key apart from `secret_key_base`* (`FENCING_KEY`, config `:svmm, :fencing_key`). `Svmm.Fencing.Secret` takes the key from there; a replica's `/etc/svmm.conf` does not hold it, the operator adds it to the primary configuration at promotion. Without it the server starts, fencing reports "cannot decrypt" (it must never crash the node or the host page), and an admin can re-enter the passwords. One-time migration: with both keys present, entries are decrypted with the old derived key and written again under the new one.
2. *Allowlist of replicas*: `REPLICA_NODES=replica@10.0.0.2,...` on the primary; the primary disconnects every other node that joins distribution (`:net_kernel.monitor_nodes` plus `Node.disconnect/1`), and logs and audits the attempt. Node names are self-declared, so this stops mistakes, not an attacker with the cookie.
3. *TLS for Erlang distribution with client certificates*: **done** (server 0.6.0), see "The cluster link" below. Left: tying a certificate to a node (the allowlist of step 2 checking the certificate's name against the node name), and revocation.
4. *Approval in the UI*: a pending replica (connected, certificate valid, not on the list) is shown to an admin who approves it, which adds it to the allowlist. Data must not flow before approval, which is only meaningful after step 3.

**The cluster link (done).** The release runs Erlang distribution on one port and without epmd, encrypted with mutual TLS when the node has its certificate:

* *One port.* `rel/env.sh.eex` gives the VM `-start_epmd false -erl_epmd_port $CLUSTER_PORT` (default 9100, validated 1024-65535, refused when `ss` shows it in use): the node listens on that port and reaches every other node on the same port, so the value is cluster-wide. The client commands (`stop`, `rpc`, `remote`, `pid`, `restart`) get `-dist_listen false` as well and open no port. The firewalld service `svmm-cluster` is `9100/tcp`. Running from source (`mix`, `iex`, the dev scripts) keeps epmd and any port, so two nodes fit on one machine.
* *TLS.* `CLUSTER_TLS=auto|on|off` (auto: on when `CLUSTER_TLS_CERT`, default `/etc/svmm/pki/node.crt`, exists). On: `-proto_dist inet_tls` and inline `-ssl_dist_opt` with `server_`/`client_` `certfile`, `keyfile`, `cacertfile` (default `cluster-ca.crt`), `verify_peer` both ways and `server_fail_if_no_peer_cert true`. The release refuses to start, before the VM, when a file is missing or unreadable, with a message naming the file and the fix. The cluster CA is separate from the agents' CA (§21.17): an agent key cannot join. `svmm-pki node <addr>` makes the CA on first use and one certificate per node (EKU serverAuth+clientAuth, SAN: the address, `127.0.0.1`, `localhost`, `FLOATING_IP` from the local configuration, `--additional-node-addr`); `--local` installs it as `node.crt`/`node.key` (`root:svmm 0640`). The connecting side checks the other node's SAN against the host it dialled (OTP's `server_name_indication` in `inet_tls_dist`); the accepting side checks only the CA, so a certificate is not tied to the address it connects from.
* *Diagnosis.* `Svmm.ClusterLink`: `tls/0` and `port/0` read the VM arguments, `summary/2` is the `Cluster link:` line of the startup summary (files, expiry, a warning for `CLUSTER_TLS=on` without TLS in the VM). `diagnose/2` connects the way the VM would (TCP to the port, then `ssl:connect` with the node's files, then a read: TLS 1.3 delivers the server's refusal of the client certificate on the first read; without TLS a ClientHello tells a TLS primary from a plain one) and returns a cause; `explain/3` says what to do. On a replica the same module is a child that checks 15 s after start and after `nodedown`, then every minute while not connected, and logs each new cause once (again after 10 minutes). `reuse_sessions: false` matters: a resumed TLS session skips the certificate checks.
* *Tests.* `cluster_link_test.exs` runs `:peer` nodes on a free port with the release's flags and certificates made by `svmm-pki` itself: a member joins, a node of another CA and a plain node do not, and each cause of the diagnosis is produced for real (including a primary certificate that does not cover the dialled address). The release was tried on one machine (primary over TLS, `svmm rpc` and `pid` through it, the refusals of `env.sh`); two machines were not tried yet.

Design constraints: promotion stays manual (§10.1); a replica must still be promotable with the data it has, so nothing in steps 1 to 4 may put data a promoted primary needs only on the old primary; a 3-node primary cluster (§10.2) will make every voting member a full member, so the allowlist must be a list of nodes, not "one primary and N observers".


### 21.24 Error codes and progress of long operations

**Error codes.** `CommandResult.error_code` has, besides the first seven values, `ALREADY_EXISTS`, `IN_USE`, `BUSY`, `NO_SPACE`, `PERMISSION_DENIED` and `CANCELLED` (8-13, additive; an old server reads an unknown number as unspecified). The agent classifies in one place: `hypervisor.Classifier` maps libvirt error numbers (and, for the cases libvirt reports as a generic failure, a few text patterns) to sentinel errors, and the command handler's `fromError` turns a sentinel into the proto code. Code that fails with a plain error stays `HYPERVISOR_ERROR`. The server keeps the code as an atom in `result.error_code`; the REST API returns it as a string in `result`, and the UI shows the message.

**Progress.** `CommandProgress` (`io.svmm.command.progress.v1`, `correlationid` = command id) is sent by the agent while a command runs: `step`, `message`, `percent` (optional, so unknown differs from 0), `bytes_done`, `bytes_total`, `step_index`, `step_count`. It is at-most-once and the newest replaces the older; the agent sends at most one every 500 ms (`internal/progress`, carried in the context of the command). Volume copies have no libvirt progress, so the agent estimates it by polling the allocation of the destination volume every 2 s. `Ingress` stores it in `Svmm.Agents.Commands` (`progress/4`; only while the command is pending, from the agent that owns it) and broadcasts `{:command_updated, record}` on the `"commands"` topic; it is deliberately **not** broadcast on `"agents"`, so progress does not reload every inventory page. Consumers: `GET /api/v1/commands[/id]` (`progress`), the VM page (recent actions), the Create VM page and the host page (`Running now`), all through `SvmmWeb.CommandComponents`.

**API coverage.** Everything of the web UI except consoles is in the REST API. The Server page is `GET /api/v1/server` (admin), and the host carries its `capabilities`.

### 21.25 Homogeneous clusters

A cluster is the set of hosts a VM can be created on and, later, migrated to, so its hosts must be alike; only a VM with a device of one host (PCI or USB passthrough) is tied to a host. `Svmm.ClusterCompat` (pure) compares what the hosts reported: **errors** for what a VM made with the feature could not do elsewhere (guest architectures, hypervisor, hardware virtualization, CPU vendor, default machine type, UEFI, TPM, VNC, SPICE, disk buses, snapshots, virtiofs, image formats, helper tools), **warnings** for what only risks a migration (CPU model and generation, hypervisor and libvirt versions). Hosts without reported capabilities are skipped, never guessed. `Svmm.ClusterCheck.check/3` includes the findings (kind `:host_incompatible`), so the cluster page and `GET /clusters/:id/checks` show them.

**Enforcement.** `Svmm.Inventory.assign_host/2` refuses a host that would add an error the cluster did not have (`{:error, {:incompatible, findings}}`: UI flash, REST 409 `incompatible_host` with `differences`); warnings never block and leaving a cluster is always allowed. The Default cluster is a waiting room and has no cluster features: no findings (`ClusterCheck.for_cluster/1` is `[]`), no compatibility check on joining, and `SvmmWeb`/`Placement.choose_host/4` never picks its hosts automatically, so a VM is created there only by naming the host. Migration and cluster scheduling will follow the same rule.

**Not done.** VMs are built with `host-passthrough` (migratable), so a live migration needs equal CPUs: a cluster-wide baseline CPU model (`virConnectBaselineCPU`) would let different generations mix. A host that drifts (a package removed) is only reported.

### 21.26 Adopting the VMs of an imported host

`Svmm.Inventory.import_host/3` (UI host page, `PUT /hosts/:uuid/cluster`) is `assign_host/2` plus `Svmm.Adoption.import_host/2`: the external VMs of the host are adopted (`Workloads` record `source: :adopted, via: :import, by`), except those that are **held** with reasons: `host_not_reported`, `unsettled` (state unknown or crashed), `passthrough` (`<hostdev>`), `local_storage` and `missing_network` (only when the cluster has other hosts that reported; `ClusterCheck.vm_blockers/3`), `duplicate_identity` (UUID or MAC on a VM of another host). The Default cluster adopts nothing. `unadopt_vm/2` releases an adopted VM (REST `DELETE /vms/:agent/:uuid/adopt`). The VM list is unchanged otherwise: a held VM stays `external`, and *Adopt* / *Adopt all* still adopt it by hand.

**Not detectable**: a VM that another tool also manages; a transient domain (the agent lists defined domains only). **Not done**: adopted VMs have no policy yet (step 2), so they start in observe mode by definition; a retry of the held list after the host reports (today: *Adopt all*).

### 21.27 What the agent reports about VMs and hosts (settings, snapshots, goodbye, topology)

**Per VM** (`Vm` event, additive fields): `autostart` and `persistent` (optional: unset is *unknown*, shown as such, never false), `inactive_xml` (the saved definition, sent only for a running or paused VM whose saved definition differs from the live `xml`), `max_memory_bytes`, `current_memory_bytes`, `online_vcpus`, `max_vcpus` and `snapshot_count`. They are stored in the topology record of the VM (an older record without them reads as unknown). The `VmSnapshots` event (subject: the VM UUID) lists every snapshot of one VM, the whole list each time, and is kept in memory (`Svmm.Agents.VmSnapshots`, like addresses: libvirt owns snapshots, the agent sends them again after a refresh); an empty list, a removed VM and a full refresh without the VM forget them.

**VM settings** need no wire message of their own: `Svmm.VmSettings.parse/1` reads memory (max, now), vCPUs and topology, CPU mode/model/features, machine type, firmware (BIOS/UEFI, secure boot, NVRAM), boot order and menu, TPM, watchdog, vsock, balloon, huge pages, IO threads, `cputune`, `numatune`, clock, features and the on_* actions from the live XML (`:xmerl`, DTD and entities refused, like `VmDevices`). `rows/1` gives the flat text rows the VM page shows; `pending/2` compares the live and the saved XML and lists what a restart will change (page notice, REST `pending_changes`). Editing settings is not done (a later command).

**Goodbye.** The `Goodbye` event (reason reboot, poweroff, maintenance or agent restart, a message and an expected number of seconds) is kept on the agent in `Svmm.Agents.Registry` and survives the disconnect; the next heartbeat or registration clears it. `Inventory` gives each connection and host `goodbye`, which the badge shows instead of "offline" ("rebooting", "powering off", "maintenance", "agent restarting"). With an expected duration it stops explaining the absence 300 s after that duration; without one it stays until the agent is back. A missing goodbye says nothing: a crash and a network failure have none.

**Per host** (`HostResources`, kept in memory with the rest of the connection's resources): `topology` (sockets, cores, threads, MHz, memory, NUMA cells with CPUs, free memory, huge pages and distances), PCI `assignable` (optional) with `assignable_reason`, and per network the DHCP range, domain, IPv6 address, static hosts and leases. The host page has a Topology card, an *Assignable* column and the network details; the REST API returns them in the host's connections' `resources`.

**Not done**: commands to change settings, take, revert and delete snapshots, set autostart or undefine a VM; the topology is not used by the scheduler yet.

### 21.28 Snapshots, autostart, undefine and the CPU vendor

**Commands** (proto v0.2.0, `Svmm.Agents.Command` validates, `Svmm.Grpc.CommandEncoder` encodes, `SvmmScheduler.Placement` sends them to the VM's own agent): `:create_snapshot` (`name`, `description`, `kind` internal or external, `memory`, `quiesce`), `:revert_snapshot` (`name`, `start`, `force`), `:delete_snapshot` (`name`, `with_children`, `children_only`, `metadata_only`), `:set_autostart` (`autostart`) and `:undefine_vm` (`require_shutoff` default true, `remove_nvram`, `remove_snapshot_metadata`, `remove_managed_save`). Names follow `[A-Za-z0-9][A-Za-z0-9._ -]{0,63}`; an empty snapshot name lets libvirt choose. **Tried on the real lab host** (2026-12-10, session connection, libvirt 12.4): the agent had not detected snapshot support because the domain capabilities say `default='on'` where the parser expected `yes` (fixed); an external and an internal snapshot were taken on a created VM. libvirt refuses an internal snapshot of a running VM without memory; the server now refuses it too (`internal_running_needs_memory`). Revert, delete, autostart and the system connection were not tried there.

**Early checks** (`Svmm.VmActions`, shared by the UI and REST so both fail before sending, with `{:error, {:conflict | :invalid, message}}`: 409 `invalid_state` or 422): the host must be online; `Svmm.Capabilities` gates `:snapshots` (and `:external_snapshots` for the external kind) with the existing reason texts, an unknown capability does not block; a memory snapshot needs a running VM; an internal snapshot is refused when the saved XML has a disk that is not qcow2 (a disk without `<driver type>` is raw); revert and delete need a snapshot that `Svmm.Agents.VmSnapshots` lists, and an external one needs a shut-off VM (the agent merges or discards overlay files), except deleting only its metadata (`metadata_only`); autostart is refused for a transient VM; undefine with `require_shutoff` needs a shut-off VM. Deleting a VM with snapshots is no longer refused: libvirt's undefine removes their metadata, and `DeleteVmCommand.remove_snapshot_files` (proto v0.8.0) makes the agent delete the files they left too (overlays, base images of deleted disks, memory files; never a file another VM or a staying disk needs, and never a file outside a pool; what it cannot delete goes in `kept`). The delete dialog says so and offers the checkbox (checked); REST takes `remove_snapshot_files`, true by default when the VM has snapshots. Cloning a VM with snapshots is refused (§21.31).

**REST** (`SnapshotController`, power_user, audited as `vm.snapshot_create`, `vm.snapshot_revert`, `vm.snapshot_delete`, `vm.autostart`, `vm.undefine`): `GET/POST /vms/:agent/:uuid/snapshots`, `POST .../snapshots/:name/revert`, `DELETE .../snapshots/:name`, `PUT .../autostart`, `POST .../undefine`; each answers 202 with the command. **UI**: the VM page has a *Take snapshot* form (external only when the host reports it, memory only for a running VM), *Revert* and *Delete* per internal snapshot (confirmation; *with children* when it has children; disabled with the capability reason), an autostart toggle, and *Remove definition (undefine)* in a collapsed *Advanced* section that asks for the VM name. Results show in the command list and a flash. **Undefine removes the definition only**: the disks stay on the host and SVMM forgets the VM; to delete a VM with its disks use Delete.

**Adoption**: a VM with snapshots is held with `:has_snapshots` when the cluster has other hosts (its snapshots live in its disk images and libvirt metadata on this host, so they cannot move with it).

**CPU vendor**: `HostHardware.cpu_vendor` (registration) is stored in the host record, shown on the host page (`#hw-cpu-vendor`) and in REST (`cpu_vendor`). `Svmm.ClusterCompat` uses it for the *CPU vendor* check (`GenuineIntel` and `Intel` are the same vendor) and only when it is empty falls back to the model's brand name (Intel, AMD, ARM); an architecture string such as `x86_64` is `:unknown`, never a vendor.

**External snapshot revert and delete** (agent, shut-off VM only; **tried on the lab on 2026-12-17** with a scratch clone: two external snapshots, revert to the first, delete (merge) of a snapshot, delete of a VM with two snapshots and `remove_storage`, all files gone; the first runs found that libvirt does not know the overlay files its own snapshot call makes until the pool is refreshed, and that the saved definition of a VM that was off when snapshotted has no `<backingStore>`, so the agent refreshes the pools on a lookup miss and reads chains with `qemu-img`. also on the NFS pool `nas-nfs` (Synology) with a VM that had the vhostmd channel: an external snapshot of the *running* VM, revert and delete refused while it runs, revert and merge-delete once shut off, delete with files; the server refuses to clone a VM that is running or has snapshots. Not tried: memory snapshots, a running VM that has two or more snapshot overlays being merged): libvirt can do neither. *Revert* to snapshot S discards S's overlay and the newer overlays, makes a fresh overlay on S's base (built under a temporary `.revert` name and repointed in two steps, so a failure leaves the VM defined on a working chain), and forgets the newer snapshots' metadata. It refuses a running VM, a memory snapshot, images in another pool or not pool volumes, a snapshot on another branch and an interrupted earlier revert. *Delete* merges the snapshot's overlay into its base (`qemu-img commit -d`), repoints the disk at the base, forgets the snapshot and deletes the overlay and memory file; with children it merges newest first and plans every merge before running any. The UI shows Revert and Delete for external snapshots and refuses them while the VM runs.

**Not done**: a snapshot tree view; scheduled snapshots; external revert and delete of a *memory* snapshot.

### 21.29 Shared storage safety and VM tuning (SAP)

**Shared storage** (`Svmm.Storage`): the agent only knows the VMs of its own host, so on a shared pool (NFS, iSCSI, rbd, gluster; `zfs` and `logical` are local) the server answers who else uses a volume. Two pools are the same storage when their type and source are (host name case and a trailing slash ignored); a volume's path on a host is the pool's target path plus the volume name, so hosts may call and mount the pool differently. `SvmmScheduler.submit/2` refuses `delete_volume` while a VM of another host has the volume as a disk, and `change_disk` (add) for a writable disk next to any other user or next to a writer; read-only and shareable disks (an install ISO) may be used by many. The UI and REST show the conflict as a sentence (`{:error, {:conflict, message}}`). Not done: a path-based attach (only `pool` plus `volume` is resolved), iSCSI pool creation and block disks, upload to a pool (design in TODO §4).

**VM tuning** (proto `VmSpec.Tuning`, agent `internal/domainxml/tuning.go`): vCPU topology, `vcpupin`, `emulatorpin`, I/O threads and their pins, guest NUMA cells (optionally bound strictly to a host node), huge pages (2 MiB or 1 GiB, memory a whole number of pages, `nosharepages`), locked memory (with a `hard_limit` of the guest plus 1 GiB), no balloon, cache passthrough and the vhostmd channel. `ValidateTuning` checks it against the spec (vCPU count, memory) and against the host topology when the capabilities give one (`libvirt.tuningTopology`: CPUs, NUMA nodes, huge page sizes), before the disk is made; a host that did not say what it has is only checked for well-formed lists. A session connection refuses pinning, huge pages, locked memory and bound NUMA cells (they need a system connection). A spec without tuning builds exactly the XML it did before. The XML of a SAP-style guest was checked by hand against libvirt's `domain.rng` (`virt-xml-validate`); the host setup of vhostmd and the operating systems that have it are in the wiki page *SAP-workloads*.

**Through the server** (2026-12-15): `Svmm.Agents.VmTuning` normalizes and checks the request as far as the spec allows (topology product, cpuset syntax, NUMA cells covering every vCPU and all memory once, huge page size and memory multiple); `Svmm.Agents.VmSpec` carries `tuning` and `uuid`; `Svmm.Grpc.CommandEncoder` encodes them; REST `POST /vms` takes `vm.tuning` and `vm.uuid`, the create form has a *Tuning* section (no NUMA cells there). `SvmmScheduler.Placement.choose_host/4` gets `:needs_system` (tuning that pins or reserves host resources: only system connections, else `:system_connection_required`) and `:needs_vhostmd` (hosts known not to be ready are skipped or refused, `{:vhostmd_unavailable, text}`). When `host_uuid` and `cluster_id` are both given, REST requires the host to be in that cluster.

**vhostmd report** (proto v0.4.0, `HostCapabilities.vhostmd`, agent `internal/libvirt/vhostmd.go`): installed, service active, virtio transport on, `channel_path` and libvirt's channel directory; `Svmm.Vhostmd.status/1` turns it into `:ready`, `{:not_ready, reason, text}` or `:unknown` (agent does not report: allowed). Shown on the host page, in REST (`vhostmd`), and as a warning when the hosts of a cluster differ. **The requirement is a setting of the cluster** (`Cluster.require_vhostmd`, on by default; a cluster stored before the field has no key and counts as on, `Svmm.Topology.require_vhostmd?/1`): with it on, a host that is `:not_ready` cannot join and a member that becomes so is an `:error` finding (`ClusterCompat.requirement_findings/2`, `join/3`, `ClusterCheck.for_cluster/2`); with it off, neither (a cluster of hosts that do not run SAP workloads, for example not SLES). It is chosen when the cluster is made (REST `require_vhostmd`, the checkbox of the Clusters page) and can be changed (`PATCH /clusters/:id`, the button of the cluster page, admin): turning it **off** is always allowed; turning it **on** needs vhostmd working on every host of the cluster (`Svmm.Inventory.set_cluster_vhostmd/2`; 409 `requirement_not_met` naming the hosts that lack it, nothing changes), and then the usual rules apply again. A host whose agent does not report vhostmd is not counted against the cluster, on or off. With the requirement off, the hosts of a cluster that differ on vhostmd are the existing `:warning` of `ClusterCompat.check/2` (the "vhostmd" difference), as soon as one host has it. The web page asks for confirmation before turning it off (`data-confirm`: hosts with it keep working, hosts without it can join, a conflict with workloads that need it is possible); REST does not ask. A VM with the vhostmd channel is placed only on hosts where `Svmm.Vhostmd.usable?/1` (`Placement`, `needs_vhostmd`), and the Create VM page greys out the other hosts when the channel is chosen. The Default cluster has no checks and no setting. Tried on the lab against the real package, service and configuration; no guest read the metrics yet. **`VmSpec.uuid`** (v0.4.0): the VM identity; the agent writes it on the domain and refuses to define a VM when a domain with it exists.

**Not done**: the VM page does not show that the channel is attached, raw XML is not checked for it, the SAP profile, exclusive CPU accounting and pinned placement (TODO §6).

### 21.31 Cloning a VM

**What it does.** `clone_vm` (proto v0.7.0, `CloneVmCommand`: `source_uuid`, `name`, `uuid`, `pool`) makes a **full copy** of a **shut-off** VM on **its own host**. Decided 2026-12-17: full copies only (no linked clones: the source could never change or go), shut-off sources only, no cross-host copy (that needs the streamed transfer tunnel of §21.30), the clone stays shut off with autostart off.

**Agent** (`internal/libvirt/clone.go`). Everything that can be refused is refused before the first byte is copied: a VM that is not shut off (`invalid_state`), a name or UUID that exists (`already_exists`), a shareable disk, a disk that is not a plain image file (block, network, pool reference, such as an iSCSI LUN), a disk whose image is not a volume of a storage pool libvirt knows, a format other than qcow2 or raw, a host device (`hostdev`), a pool without room (`no_space`), and a qcow2 that fails the `imagecheck` gate (backing file or external data file; this is the clone half of the gap listed in §21.30). Then, in order: each file disk is copied with the volume clone (`<clone>-<target>.qcow2` or `.img`, in the pool of its source or in the chosen `pool`), the UEFI variable store is copied beside the original as `<clone>_VARS.fd` (a VM that never started has none; the clone then gets one from the template at its first start), and the definition is built from the **saved** XML of the source with `libvirtxml` and defined. If a step fails, the volumes and the variable store made so far are deleted. Progress goes out as `CommandProgress`.

**The new definition.** New name and UUID (the server chooses the UUID, so it knows the identity before the answer); every interface loses its MAC (libvirt makes a new one); an existing `<genid>` is emptied (libvirt makes a new one); the SMBIOS system UUID is replaced when it was the old UUID; the unix socket path of a virtio channel is dropped (libvirt makes one per VM, so the vhostmd channel is kept and works); a fixed VNC or SPICE port and a fixed vsock address become automatic. CD-ROMs keep pointing at their image (shared, read-only). Shared directories (virtiofs) are left out. The TPM device is kept but its state is not copied: the clone has an empty TPM, so a disk encrypted against the TPM does not unlock. CPU pinning is copied as it is, so a clone of a pinned VM uses the same host CPUs as the source (a note says so). The `svmm:origin` metadata is kept. What was changed or left out is returned in the result data as `notes`, with `vm_uuid`, `name` and `volumes`.

**Server.** `:clone_vm` is a VM action placed on the VM's own agent by `SvmmScheduler.submit/2` (`vm_uuid` is the source). `Svmm.VmActions.check_clone/2` refuses early: a bad name (422), an offline host, a VM that is not shut off, a name another VM of the host has (409). When the result arrives, `Svmm.Agents.Ingress` records the clone as `created` in `Svmm.Workloads` like any VM SVMM makes, so it is managed from its first minute; it is in the cluster of the host. REST: `POST /vms/:agent_id/:uuid/clone` (`name`, optional `pool`; answers 202 with the command and the new `uuid`; power_user). UI: a *Clone* button on the VM page (a shut-off VM only) opens a dialog with a suggested name and the warnings above; on success the page goes to the copy. The UI does not offer the pool choice yet (REST does).

**What was tested.** With mocks (a fake libvirt connection and file copier, the fake agent, LiveView and API tests). On 2026-12-17 the rewrite of the definition was also run, offline, on the real inactive XML of eight VMs of the lab (Leap 16.1, libvirt 12.x: UEFI with a TPM, an external-snapshot chain, an iSCSI block disk, NFS disks, libosinfo and Cockpit metadata); nothing was changed on the lab. That found a bug, now fixed and covered by a test: libvirt declares the namespaces of `<metadata>` (`xmlns:libosinfo`, `xmlns:cockpit_machines`) on that element, `libvirtxml` drops the declarations when it writes the XML back, and the result is invalid XML that libvirt would refuse. The agent therefore keeps the `<metadata>` block of the source as it was. After the fix every output is well-formed and differs from its source only by the MACs and, on disks, the `backingStore` records (the `nvram` template and format, the TPM, the channels and the graphics are kept). **Tried on the lab (2026-12-17):** a clone into the NFS pool `nas-nfs` and a clone of a VM with the vhostmd channel (kept, with a new UUID and MAC; libvirt made the socket on start), and a clone of `new-vm` into the `default` pool was defined, left shut off, with a new UUID and MAC; a clone of `sles16-2026-3-20` (UEFI, TPM, 50 GiB image, 10 GiB used) copied the variable store, booted (libvirt relabelled the store to `qemu`) and started with an empty TPM, and deleting it removed its disk, store and TPM state. **Not run on a real libvirt yet:** the copy of the variable store (the lab's `/var/lib/libvirt/qemu/nvram` belongs to `qemu`; the system agent runs as root and can write it, a session agent cannot and the clone then fails with `permission_denied` and cleans up), `genid` and MAC regeneration, a clone of a guest with a TPM, and a VM with an external-snapshot chain (its top image has a backing file, so the image check refuses it, which is intended). A source that has snapshots is refused up front by the server (`check_clone`) and by the agent, with the sentence "delete them first, then clone it".

**Not done:** clone of a running VM, linked clones, cloning to another host or to a pool type other than a file pool, choosing which disks to copy, the pool choice in the UI, cloud-init or sysprep style identity changes inside the guest (hostname, machine-id and SSH host keys are the guest's business), copying the TPM state, and a progress bar on the VM page for the clone (the command history shows the progress events).

### 21.32 Changing the settings of a VM

**What it does.** `change_vm_settings` (proto v0.9.0, `ChangeVmSettingsCommand`) edits the **saved definition** of a VM: `name`, `memory_bytes` (maximum and current), `vcpus` (maximum and current), `firmware` (BIOS or UEFI), `secure_boot` and `boot_order` (`hd`, `cdrom`, `network`, `fd`). Fields use proto3 `optional`, so only what is set changes. A running VM keeps what it runs until its next start (the VM page already lists the pending changes); `name` and `firmware` need a shut-off VM.

**Agent** (`internal/libvirt/settings.go`). The agent reads the inactive XML, edits it with `libvirtxml` (the `<metadata>` block is kept as it was, see §21.31), and defines it again. It refuses, with nothing changed: a transient VM; a name that is invalid or taken; memory under 64 MiB or not whole MiB, a VM with memory hot-plug slots, NUMA cells whose memory does not add up to the new size, or huge pages the size is not a multiple of; zero vCPUs, a CPU topology whose product is not the new count, a vCPU that is pinned and would no longer exist, per-vCPU settings made by hand; secure boot without firmware picked by libvirt (`firmware="efi"`) or without q35; an unknown or repeated boot device, and a boot order that is set on the devices (libvirt does not allow both). Moving to BIOS drops the loader and variable store entries (the file stays on the host); moving to UEFI lets libvirt pick the image and make a store at the next start. A rename is done last with `virDomainRename`, after the definition is saved; if it fails, the error says the other changes were saved.

**Server.** `:change_vm_settings` is a VM action placed on the VM's own agent. `Svmm.VmActions.check_settings/2` is shared by the UI and REST: host online, VM persistent, a new name or firmware only when shut off, name free on the host. REST is `PATCH /vms/:agent/:uuid/settings` (power_user; `memory_mib` is converted to bytes); the VM page has an *Edit* form under *Settings* that sends only the fields that differ from the saved definition. The result is told once in a flash.

**What was tested.** With mocks (fake libvirt connection, handler, LiveView and API tests). On the real lab (libvirt, scratch clone, through the REST API): memory, vCPUs, boot order, rename, BIOS to UEFI and back, and the refusals (zero vCPUs, unknown boot device, secure boot on BIOS firmware). Also tried: the browser form (Playwright) and a pinned VM refusing fewer vCPUs. Not yet tried for real: a running VM.

**Tuning (proto v0.10.0).** `ChangeVmSettingsCommand.tuning` (a `VmSpec.Tuning`) **replaces all** of a VM's tuning: vCPU topology, vCPU, emulator and I/O thread pins, NUMA cells (optionally bound to a host node), huge pages, locked memory, no balloon, cache passthrough and the vhostmd channel. What the message leaves out is removed; an empty message removes the tuning; unset leaves it. The agent (`domainxml.ReplaceTuning`) checks it as `create_vm` does, against the memory and vCPUs the VM will have after the same command and against the host's topology (a session connection refuses pinning, huge pages and locked memory), clears what `applyTuning` adds, applies the new tuning, and keeps what is not tuning (shares and quota of `<cputune>`, other backing options, an existing vhostmd channel with its socket settings). In a command that carries a tuning, the memory and vCPU steps do not refuse over the old topology, pins, NUMA cells or huge pages: the new tuning is checked instead. A locked guest's `<hard_limit>` follows a change of memory. Saved for the next start, in any power state. The server reads the current tuning from the XML (`Svmm.VmSettings.tuning/1`), the VM page form (`#settings-tuning`) sends it only when it differs from that, and REST takes a `tuning` object like the one of a new VM (`{}` removes it). Pins are `vcpu=cpus; ...` in the form and NUMA cells `cell=vcpus/MiB[/node]; ...` (`SvmmWeb.TuningText`). What was tried for real is in the TODO (item 00). Hand-written things a tuning map cannot say (huge pages bound to some nodes) are not carried: the form only sends a tuning when it was edited.

**Not done:** live (hot-plug) memory and vCPU changes of a running VM, CPU model and mode, per-device boot order, machine type.

### 21.17 Mutual TLS of the agent channel


The agent channel (`Connect` and `ConsoleTunnel`) uses mTLS, as decided in §22.6. **Server**: `Svmm.Grpc.TLS` builds the listener credential from `GRPC_TLS_CERT`, `GRPC_TLS_KEY` and `GRPC_TLS_CA` (default `/etc/svmm/pki/{server.crt,server.key,ca.crt}`): TLS 1.3 only, a client certificate signed by that CA is required. TLS is on unless `GRPC_TLS=false`; the dev and test environments default it to off (`config :svmm, grpc_tls_default: false`), production refuses to start the listener without the files. **Identity**: the common name of the client certificate is the agent id. `Svmm.Grpc.AgentServer` takes it from the peer certificate and closes the stream (`PERMISSION_DENIED`) when an event's CloudEvent `source` names anyone else, so an agent cannot speak for another one; a certificate without a common name is `UNAUTHENTICATED`. **Agent**: `internal/transport` loads `-tls-cert`, `-tls-key` and `-tls-ca` (defaults `/etc/svmm-agent/pki/{agent.crt,agent.key,ca.crt}`), trusts only that CA (not the system roots), requires TLS 1.3 and refuses to start when the certificate's common name differs from the agent id. `-insecure` / `GRPC_TLS=false` are explicit opt-outs on both ends, with a warning at server start and on every agent connection attempt.

Certificates are made by hand for now (`scripts/dev-pki.sh`, openssl only). **Not done**: the agent identity by approval that replaces an enrollment tool, renewal and revocation (designed in §21.17.1), and binding `ConsoleTunnel` to the certificate identity (its session key is single use and was only sent to the agent that should open it, which covers impersonation for now).

#### 21.17.1 Agent identity by approval (design, decided 2027-01-02, for 1.0; not built)

Hypervisor hosts sit in a trusted network, and whoever can reach a host can already do worse than register
an agent. So the agent does not need a certificate from the operator's CA. It is recognised by a key of its
own and approved once by an administrator, as SSH does with `known_hosts` and Tailscale does with devices.
The operator's CA (`svmm-pki`) stays for the server's certificate and the cluster link, and it is optional for
the agents that already have a certificate from it.

* **Server to agent (man in the middle).** The agent verifies the server's certificate with normal TLS:
  against the system trust store (a Let's Encrypt or company certificate needs nothing copied), or against one
  public `ca.crt` (`-tls-ca`) for a private CA. The agent is configured with the server's address on purpose,
  and the TLS check proves that it reached the right server. There is **no trust on first use**; a fingerprint
  pin of the server's public key is an optional extra. Today the agent trusts only the CA file it is given and
  never the system roots (`internal/transport/transport.go`): the system store is a new mode.
* **Agent to server (identity).** On its first start the agent makes a key pair and a self-signed certificate
  in its state directory (`/var/lib/svmm-agent`, mode 0600) and prints the fingerprint of the public key
  (`svmm-agent fingerprint`). It connects with mutual TLS. The server accepts any client certificate at the TLS
  layer and identifies the agent by the fingerprint of its **public key**; the certificate's dates and names
  are ignored, so the agent's certificate never needs renewing. The CloudEvent `source` must still match the
  agent id that the fingerprint was approved for.
* **Pending.** An unknown fingerprint is *pending*: the server keeps the connection, reads the registration
  (host name, address, libvirt and hardware, so that the administrator can decide) and the heartbeat, sends no
  command, and drops everything else it says (as it already does for a connection whose host is not settled,
  §21.17). The number of pending agents is capped and their arrival is rate limited and audited.
* **Approval.** On the Security log page (which already lists agents that wait for an administrator), in REST
  and in `svmmctl`: approve or reject, with the host, address and fingerprint shown. Approval binds the agent
  id to the fingerprint and is stored in the topology (EKV), so it reaches the replicas. **After a manual
  failover the new primary already knows every approved agent.** A known agent id with another key is shown as
  "same agent, different key" and needs an explicit approval to replace the old one (a reinstall or a key
  rotation). Revoking is rejecting or deleting the approval: the server closes the connection. A bulk "approve
  all pending" with a confirmation serves a first rollout, and `AGENT_AUTO_APPROVE=<cidr>` (off by default)
  serves labs.
* **Modes.** `AGENT_AUTH=approval|ca|both`. `ca`: as today (client certificate signed by `GRPC_TLS_CA`).
  `both`, the default for an upgraded installation: a certificate that chains to the CA is approved already, so
  nothing breaks; anything else goes through approval. Public CAs do not issue client certificates (Let's
  Encrypt has dropped client authentication), so with a public CA only `approval` can identify agents.
* **The agent tells the operator.** The server sends the agent its state (pending, approved, rejected), and the
  agent logs "connected, waiting for approval by an administrator": the agent only gets that message after the
  TLS check passed, so it also confirms that it reached the right server. This needs one additive message in
  `svmm-proto`, in the same release as `proto_version` (§24.2). An old agent shows nothing; for 1.0 "no command
  arrives" is the only sign it has.
* **Renewal.** The certificate that is renewed is the **server's**: by an ACME client or the company CA,
  outside SVMM. Today the listeners read the files when they start, so a renewal needs a restart of the
  service (agents reconnect by themselves within seconds); `svmm reload-certs`, which re-reads the files and
  keeps the streams, is built for 1.0 if time allows and otherwise right after. The server page and the log
  warn when a certificate of the server, the web UI or the cluster has fewer than 30 days left. An agent key
  rotation (the new key signed by the old one, no new approval) is for 1.1.
* **Later.** FDO fits as another way of approving a fingerprint: a voucher or a token pre-approves it; the
  approved-fingerprints table does not change (§22.6, "Later options").
* **Not covered.** The cluster link between the primary and the replicas keeps its own certificates
  (`svmm-pki node`) and the Erlang cookie. `ConsoleTunnel` must be bound to the approved identity too.

### 21.33 The topology tree and the Networks and Storage pages

Every signed-in LiveView is rendered inside `SvmmWeb.Layouts.shell/1` (the `layout:` of the `:authenticated` live session), which puts `SvmmWeb.TreeComponents.hierarchy_tree/1` (clusters, hosts, VMs) beside the page. The pages keep their own `Layouts.app` header and content, so nothing in them changed. `SvmmWeb.LiveRefresh` (already on every such page) builds the tree with `SvmmWeb.TreeData.build_tree/2` for the signed-in principal (`Scope` limits it to the clusters the user may see), rebuilds it on the same debounced `:reload` that refreshes the page, and marks the current cluster, host or VM from the URL (`handle_params` hook). The console window (`VmLive.Console`) has no tree. Folds and the hidden state live in `localStorage` (`svmm:tree`, colocated hook `.TreeState`). `/networks` (`NetworkLive.Index`, `Svmm.NetworkVisibility`) and `/storage` (`StorageLive.Index`, `Svmm.StorageVisibility`) are read-only pages. **What was tested:** LiveView tests (every page has the tree, selection, refresh on an agent event, a limited user's scope, no tree in the console) and, in a real browser against a local server with two fake agents, the clicks, the folds and their persistence, and the hide toggle; not on the lab yet. Miller columns (cluster, host, VM) are not built.

**Cluster scope, streams and per-agent topics (0.9.3).** The signed-in pages carry `:current_scope`, a `%SvmmWeb.Scope{user, principal, cluster_id}` set by the `:authorize` hook (`SvmmWeb.UserAuth`) from the session. `cluster_id` is the cluster picked in the header (`SvmmWeb.Layouts.scope_bar/1`, in `shell/1`): `PUT /scope/cluster` (`SvmmWeb.ScopeController`) keeps it in the session under `"cluster"` and `DELETE` removes it, both only for a path of this server as `return_to`. `Scope.new/2` drops a cluster that does not exist or that the principal may not see, so the pick only narrows. Every `Scope` function (`clusters/2`, `hosts/2`, `vms/2`, `connections/3`, `snapshot/2`) takes a scope or a principal; code that filters by `principal.clusters` itself (`Svmm.StorageVisibility`, `Svmm.NetworkVisibility`) gets `Scope.view_principal/1`, which has the picked cluster as its only cluster (for that, those modules no longer let `role: "admin"` bypass the list; an administrator's principal has `clusters: :all`). The banner is coloured while a cluster is picked and the bar is hidden for a user who may see one cluster at most. The scope is looked at again on every full reload (a deleted cluster is no pick any more), `return_to` may not hold a control character anywhere (browsers drop a tab, so `/<tab>/host` would become `//host`), the Create VM page's "Automatic" uses `Scope.view_principal/1` so it stays in the picked cluster, and the Networks page lists only the VMs of the scope. A host or VM page opened by its URL that is in another cluster than the picked one drops the pick: `SvmmWeb.Plugs.ScopeFromUrl` runs before the page renders (only a plug can write the session) and deletes `"cluster"`, as if `All clusters` had been chosen. A host or VM of the picked cluster, one that does not exist, and the other pages keep it.

The VM and host lists are streams kept in step with `SvmmWeb.StreamSync.sync/4`: the same rows send nothing, the same ids in the same order send only the rows that changed (`stream_insert` of an existing id updates it in place), anything else resets the stream. A streamed row is drawn once, so what depends on time is part of the row (`seen_ago` of the host list), never `@now`. The tree is not a stream: it is nested and small, and LiveView sends an assign that is equal to the old one as nothing. The routine kinds (heartbeat, `vm_usage`, `vm_addresses`, `host_resources`) go to `"agent:<id>"` only; `LiveRefresh` subscribes a host or VM page to the topics of its own agents (`follow_agents/2`, from the URL) and no other page to any, so a page costs nothing for the other agents. **What was tested:** unit tests for `Scope`, the controller (a hostile `return_to`, a cluster the user may not see), `StreamSync` and the topics; on two real libvirt hosts and fake agents over HTTP, the pick narrowing the lists and the tree, the `return_to` check and the CSRF check; and an `svmm` release (Elixir 1.20.1, OTP 29, TLS on both ports, systemd) with three fake hosts. **Not tested:** the bar and the live updates in a browser.

## 24. Running SVMM over time: upgrades, versions, backup, monitoring, metrics (design, not built)

What a real installation needs after day one. Nothing here is built unless it says so; `TODO.md` section 11
tracks it, and upgrades are the first item of its "Up next" list.

### 24.1 Upgrades between versions (high priority)

The packages (`zypper update`) make upgrades easy to start, so they must be safe:

* **Data version.** EKV holds `topology/meta/data_version`, an integer. Each release that changes how
  something is stored adds a migration: a numbered, idempotent function that rewrites the old keys. Only a
  primary runs migrations, at boot, in order, as soon as EKV is up (`Svmm.Topology.Migrations`, in
  `svmm_topology`; the list is `migrations/0`), and it writes the new version when each one is done.
  `Svmm.Topology.migrate_default_cluster/0` is migration 1. The supervision tree (endpoint and gRPC
  listener included) is already started at that point; if the data is refused, the tree is stopped again.
* **Refuse what cannot work.** A node whose code is older than the data version refuses to start and says
  so ("the data was written by a newer SVMM, data version 4; this node understands up to 3"). That stops a
  replica on old code from being promoted onto new data. A downgrade is a restore of the backup taken before
  the upgrade, never a reverse migration.
* **Replicas do not migrate.** They store what the primary writes, so a migration reaches them as ordinary
  writes. They need code at least as new as the data before they are promoted.
* **Order.** Back up (24.3), upgrade and restart the primary (it migrates), then the replicas, then the agents
  host by host (24.2). The package's `%post` restarts the service; it must not run migrations itself.
* **Tested.** Each migration gets a test that loads the previous version's data and boots; CI keeps one data
  snapshot per released version.

### 24.2 Agent version strategy

The agent and the server are versioned and released separately (`VERSION` in each repository), each when it
changed, and an older agent line can get a patch release of its own. Hosts are still upgraded one at a time, and an agent may
lag behind for a while, so the server must always know what a connected agent can do:

* **The contract is `svmm-proto`.** While it is `v0`, every change is additive: new fields, messages and
  command types only, never a removed or renumbered field. An agent ignores fields it does not know, and
  answers a command type it does not know with `UNSUPPORTED` (`internal/commands/handler.go`), so an old agent
  fails safely.
* **The agent says what it speaks.** Registration carries `agent_version`, and since svmm-proto v0.14.0
  `proto_version` (the svmm-proto release the agent was built with, no "v") and `supported_commands` (the
  event types of the commands it carries out). Both are stored on the connection in EKV. The server answers
  with a `ConnectionState` message (proto v0.14.0; used by the agent approval, §21.17.1).
* **No proto version, no commands (decided 2027-01-02).** An agent that sends no `proto_version` (built
  before v0.14.0) or one older than `Svmm.AgentCompat.minimum_proto/0` is *read-only*: everything it
  reports is still read and shown, but `SvmmScheduler.submit/2` refuses every command for it with
  "<agent> is read-only. This agent is too old ...", and the host page and host list show the same
  warning. Agents are upgraded together with the server, and the same happens to an agent that was
  forgotten in an upgrade. An agent newer than the server (`proto_version` above
  `Svmm.AgentCompat.server_proto/0`) is commanded normally, with a note to upgrade the server, which ignores what it does not know.
* **The server checks before it sends.** `Svmm.AgentCompat.first_proto/1` gives each command (and each new
  field, when there is one that is not safe to ignore) the first proto version that has it, and a test
  fails for a command without a line. The agent's own `supported_commands` is checked as well. The first
  proto version of each:  `clone_vm` v0.7.0, `remove_snapshot_files` v0.8.0, `change_vm_settings`
  v0.9.0, its `tuning` v0.10.0, and so on. `SvmmScheduler` refuses an action for an agent that is too old with
  a clear reason ("svma-kvm1 runs agent 0.4.0; changing VM settings needs 0.9.0 or newer"), and the UI hides
  the action, instead of sending it and getting `UNSUPPORTED` (or, worse, silently losing a field the old
  agent does not know, such as `tuning` on a v0.9.0 agent).
* **Supported skew: n, n-1 and n-2** (decided 2027-01-02, from the release after 0.10.0; 0.10.0 itself was
  announced as n and n-1). A server of minor version n supports agents of n, n-1 and n-2, tested in CI
  (24.6). That covers a rolling upgrade, where hosts move one at a time, and hosts that stay up to two
  releases behind. What happens outside that window:
  * *Older than n-2:* nothing in the wire contract breaks, because it only grows. The agent connects, its
    events are read, and the actions it knows work; the actions it does not know are refused by the table above.
    It is not tested, and the server may stop accepting it once the server needs something the agent never
    sent (a field a later rule depends on). Shown as "agent too old, unsupported".
  * *Newer than the server* (agents upgraded first, or a patch of a newer line): allowed with a warning. The
    server ignores event types it does not know and keeps the stream open (`Svmm.Grpc.AgentServer`, "Ignoring
    unsupported event type"), and ignores fields it does not know.
  * *Not covered by the proto version:* a change in meaning without a change in the contract (the same field
    read differently), the TLS settings of the channel, and the host's libvirt version. These go in the release
    notes.
* **Patch releases of an older line.** An agent (or server) line can get a patch from a branch (`release-0.4`)
  for hosts that cannot move yet. The release workflow points the one OBS package at the newest release it
  is given, so an older line needs an OBS package or subproject of its own (`home:socon:svmm:0.4`) before its
  first patch release; otherwise the patch replaces the current version in the repository.
* **Upgrade order.** Any order works, because the contract only grows: an agent ahead of the server is
  commanded normally and what the server does not know is ignored (new events are dropped until the server
  is upgraded). The server first is the tidy way, since it shows everything a new agent sends. Restarting an
  agent does not touch the VMs; it says `goodbye` with `agent_restart`.
* **Release notes** of each repository list the supported pairs (24.6).

### 24.3 Backup and restore of the control plane

* **Today:** `scripts/BACKUP.sh` copies `EKV_DATA_DIR` with the node stopped.
* **Online backup.** `EKV.backup/2` uses SQLite's online backup API and works in member and observer mode,
  so a backup does not need a stopped node. `svmm backup DIR` (a release command calling it through `rpc`)
  writes one copy of every shard plus a small manifest (SVMM version, data version, node, time).
* **Take it on a replica** when there is one: the primary keeps serving and the replica does the I/O. Before
  copying, the replica waits until it is synced (24.4), so the backup holds everything the primary had when
  the backup started.
* **Scheduled** by a systemd timer in the package (off by default), with a retention count.
* **Restore** is documented and tested: put the copy at `EKV_DATA_DIR` of a stopped node and start it as the
  primary (`EKV_STALE_STARTUP`, §10.3, when needed). CI restores a backup and boots it.
* **A replica is not a backup.** A mistake on the primary reaches it within seconds.

### 24.4 Is a replica fully synced?

Yes, this can be told, but not through a public EKV function today:

* Every EKV shard numbers the writes of each origin node (`origin_seq`, contiguous per origin). The primary's
  shard knows the last number it gave (`local_origin_seq`); the replica's shard knows up to which number it
  has applied every write of that origin without a gap (`local_progress`). Both are in the shard process
  state, which `EKV.info/1` itself reads with `:sys.get_state/1`.
* **Synced** means: for every shard, the replica's progress for the primary's origin is at least the number
  the primary had when asked. Writes keep coming, so the answer is "has everything the primary had at time T".
* `svmm replica-status` on a replica: per shard, how many writes behind, and "synced as of T" when none.
  `svmm backup --wait-sync` uses it before copying. The primary's Server page shows each replica's lag.
* Reading another library's process state is fragile; the accessor should be proposed upstream to EKV
  (a public `EKV.sync_status/1` or similar) and pinned by a test until then.
* **Stop, copy, restart** also works: a replica that is stopped and started again catches up by delta sync.
  If it was away longer than `tombstone_ttl` (7 days) EKV quarantines it and it has to be rebuilt.

### 24.5 Monitoring SVMM itself

* `GET /healthz` on the primary (no token, no data): `ok` when EKV, the gRPC listener and the endpoint are up.
* Prometheus metrics on the primary (`telemetry_metrics_prometheus`): connected agents, commands by status,
  command latency, placement refusals by reason, EKV write latency, replica lag (24.4), audit failures.
* A replica stays minimal: no HTTP. The primary reports its replicas, and `svmm replica-status` runs on the
  replica itself.
* Alerts are the monitoring system's job; the docs give example rules (an agent away for more than
  5 minutes, a replica behind for more than a minute, a command timeout rate).

### 24.6 Testing on real libvirt, scale, and releases

* **Real libvirt in CI.** A scheduled job runs the agent against a real libvirt (nested KVM on a runner, or a
  lab VM) through the same flows the mocks cover: create, start, settings, tuning, snapshots, clone, delete.
  Today these runs are done by hand on the lab and recorded in `TODO.md`.
* **Scale.** The fake agent simulates many hosts and VMs (for example 50 hosts and 2000 VMs) to find where the
  inventory, PubSub and the LiveViews slow down.
* **Releases across the four repositories.** A changelog per repository, release notes that list the
  supported server, agent and proto versions together, and a support policy (which versions get fixes).
* **SBOM generation.** An SBOM (CycloneDX `bom.cdx.json`) is generated during release builds using external tools (`syft dir:. -o cyclonedx-json=bom.cdx.json` or a global `mix_sbom` escript) rather than embedding in-tree Mix dependencies (`sbom`/`hex_core`), keeping the dependency tree minimal and free of unmaintained transitive CVE advisories.

### 24.7 Limits per cluster and user

Quotas for VMs, memory and vCPUs per cluster and per user. Today a `power_user` limited to a cluster can fill
it. Placement (`SvmmScheduler.Placement`) is the place to enforce them, as one more hard filter.

### 24.8 Metrics of VMs, hosts and clusters (design, mostly not built)

**Built:** the CPU and the memory a whole host uses, VMs of other users and other programs included
(`HostUsage`, every 10 s with the VM report; `Svmm.Agents.HostUsage`, in memory only): the host page and
`usage` in `GET /hosts`. Placement does not look at it yet. The rest of the host part below is not built.

What an operator needs to see, at three levels, for CPU, memory, storage, network I/O and storage I/O.

* **VM**: CPU, memory used and total, network bytes, packets, errors and drops per interface, disk read and
  write bytes, operations and latency per disk, and capacity and allocation per volume. Source: libvirt
  `virDomainListGetStats` on the agent, sent as counters in an extended `VmUsage.Sample` (additive fields); the
  server derives rates, and treats a counter that goes back as a restart.
* **Host**: CPU (user, system, iowait, steal), memory (used, cache, swap), load, I/O per NIC and per disk, and
  the free space of every pool. Source: more fields in the `HostUsage` event of the agent (`/proc`, `virNodeGetCPUStats`,
  `virNodeGetMemoryStats`, pool info).
* **Cluster**: computed on the server from its hosts and VMs, never reported: vCPUs allocated against CPUs,
  memory allocated against installed, storage by pool (a shared pool counted once), I/O sums and the top VMs.
* **Prometheus is the way out (decided).** The primary serves `/metrics` with the VM, host and cluster series and
  the labels `cluster`, `host` and `vm` (name and uuid). Counters are exposed as counters and Prometheus computes
  the rates, so SVMM keeps no rate history for it. The scrape uses a token that can read metrics only (a
  role below `viewer`, never an admin token), the cluster scope applies to it, and a replica serves none. The
  endpoint is separate from the health metrics of 24.5 (agents, commands, EKV, replica lag), so an operator can
  scrape one without the other. Per-disk and per-interface series are optional and off by default to bound the
  cardinality (2000 VMs with 2 disks and 2 NICs and ten series each is already about 80,000 series). The docs
  ship an example scrape configuration, recording rules and a Grafana dashboard for each level. The long term,
  alerting and dashboards are Prometheus and Grafana's job, as for §24.5.
* **History for the UI**: a small bounded series in memory on the primary (for example 10 s for 1 hour, 1 minute
  for 24 hours), only so the pages can draw a graph without a Prometheus. Not in EKV: it is replicated and a
  write per sample per VM would dominate its traffic. Lost on a restart. Later, the UI may read a configured
  Prometheus (`PROMETHEUS_URL`) instead and drop the in-memory series.
* **REST**: `GET /vms/:agent/:uuid/metrics`, `/hosts/:uuid/metrics` and `/clusters/:id/metrics` with `range` and
  `step`, served from the in-memory series, for `svmmctl` and scripts.
* **Access**: a user sees the metrics of their clusters only (the same scope as the inventory).
* **Scale**: with the fake agent at 50 hosts and 2000 VMs, measure samples per second, series memory and the
  cost to the LiveViews before choosing the sample rate (the §25 numbers are the baseline).

### 24.9 VM backup and disaster recovery (design, not built)

What breaks, and what gets it back. A replica (24.4) and the failover of §10 cover the loss of the primary; they are
not a backup (a mistake on the primary reaches the replica in seconds), and they do nothing for the VMs.

| Failure | What is lost | What brings it back |
|---|---|---|
| A VM is deleted or damaged | the VM's disks | a VM backup or a snapshot (a snapshot on the same storage is not a backup) |
| A host dies | the VMs on its local disks; none on shared storage | cluster-managed restart (§23) for VMs on shared storage; a VM backup for the rest |
| A pool or its array dies | every disk on it | the VM backups, restored to another pool |
| The primary dies | nothing, if a replica is synced | manual promotion (§10) |
| The primary and its replicas die | the topology, users, tokens, workloads, fencing settings | the control-plane backup (24.3) restored on new hardware; the agents reconnect and report the VMs again |
| The whole site is lost | everything on it | the copies kept outside the site: control-plane backup, `/etc/svmm`, VM backups |

* **VM backup** uses libvirt's backup API (`virDomainBackupBegin`: a full copy, then incremental ones from qcow2
  dirty bitmaps; a push to a pool, or a pull over NBD), run by the agent as a command with progress. A running VM
  is made consistent with the guest agent's filesystem freeze when it is there; without it the copy is
  crash-consistent and the result says so. A schedule and a retention count per VM or per cluster; the target is a
  pool (NFS is the first), later an object store. A VM with external snapshots has its chain handled first (as for
  clone). Backups are checked: a restore of a sample is part of the job, because an untested backup is not one.
* **Restore** of a VM creates it on a chosen host of the cluster, from a backup, as a new VM or over the old one,
  with the XML it had and a new identity unless the operator asks for the same (the generation of §23.9 is bumped
  so the reconciler does not see two incarnations).
* **What leaves the site.** The control-plane backup, a copy of `/etc/svmm` (the CA and its key, the certificates,
  `secret_key_base` and the fencing key: without them the stored passwords and tokens cannot be read) and the VM
  backups. The docs say which of these are secrets and must be encrypted at the destination.
* **RPO and RTO** are stated per failure in the docs from what was measured, not promised: the schedule gives the
  recovery point; a restore drill gives the time.
* **The drill.** CI restores a control-plane backup on a clean node with the fake agent and checks that the hosts
  and VMs come back; by hand, on the lab, a VM is restored from its backup onto another host. The duration of each
  is recorded in `TODO.md`.

## 25. Resource usage, capacity planning, and scale estimation

### 25.1 Observed in the Lab (Real Measurements)

Measurements taken on a live compute and control node (`lab.local`, Intel Core i7-9750H @ 2.60GHz, 12 logical cores, 31 GiB RAM, openSUSE / SLES with 7 active running VMs).

#### Control plane & Agent baseline

| Component | Process | Resident Memory (RSS) | Idle CPU | Function / Notes |
| :--- | :--- | :--- | :--- | :--- |
| **SVMM Server** | `beam.smp` (Elixir 1.20 / OTP 28) | **~316 MB** | **0.5% – 3%** | Control plane (Phoenix LiveView, Bandit, EKV SQLite store, gRPC server). OS monitors (`memsup`, `cpusup`) add ~15 MB. |
| **SVMM Agent** | `svmm-agent` (Go) | **~61 MB** | **0.0%** | Event-driven compute node daemon. Sleep/wait on epoll; wakes on libvirt events or server heartbeats. |

#### Hypervisor & Helper daemons (per compute node)

| Daemon | Process | Resident Memory (RSS) | Idle CPU | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `libvirtd` | `/usr/sbin/libvirtd` | **~51 MB** | ~0.3% | Core libvirt daemon managing domain lifecycle. |
| `libvirt-dbus` | `/usr/sbin/libvirt-dbus` | **~15 MB** | 0.0% | D-Bus adapter for libvirt. |
| `swtpm` | `/usr/bin/swtpm` | **~7 MB – 22 MB** per TPM | 0.0% | Emulated TPM 2.0 (only for VMs with Secure Boot / TPM enabled). |
| `dnsmasq` | `/usr/sbin/dnsmasq` | **~2 MB** per net | 0.0% | DHCP / DNS for isolated and NAT virtual network bridges. |
| **Total libvirt stack** | Combined | **~70 MB – 90 MB** | **< 0.5% of 1 core** | Baseline daemon overhead per physical host. |

#### QEMU Virtualization Overhead (measured across 7 running lab VMs)

Beyond the memory allocated to guest RAM (`-m size=...`), each `qemu-system-x86_64` process incurs an overhead for hardware emulation, vhost/virtio queues, VNC framebuffer, dirty page logging, and KVM page tables:
* **Per-VM memory overhead beyond guest RAM:** **~70 MB to 150 MB** RSS per running VM (e.g. a 2 GB VM consumes ~2.08 GB to 2.14 GB host memory).
* **Per-VM idle CPU overhead:** **~0.1% to 0.5% of 1 vCPU** per running guest at idle (handling timer ticks, polling, guest-agent pings).

---

### 25.2 Capacity Planning: Calculations and Projections

The following figures are **calculated estimations** based on the observed lab baselines, Erlang BEAM scaling characteristics, and QEMU hypervisor overhead models.

#### Host-Level Reservation Rule (Per Physical Node)

On any compute node running libvirt and `svmm-agent`, memory must be reserved for the host OS and hypervisor before allocating RAM to VMs:

$$\text{Reserved RAM} = \text{Host OS (1.0 GB)} + \text{Agent \& libvirt (0.2 GB)} + (N_{\text{VMs}} \times 0.1\text{ GB})$$

| VMs per Host | Agent + libvirt | QEMU Overhead ($N \times 100\text{ MB}$) | Host OS Baseline | Total Reserved RAM | Dedicated CPU Reserve |
| :---: | :---: | :---: | :---: | :---: | :---: |
| **10 VMs** | ~0.2 GB | ~1.0 GB | ~1.2 GB | **~2.5 GB RAM** | 1 CPU core |
| **25 VMs** | ~0.2 GB | ~2.5 GB | ~1.5 GB | **~4.2 GB RAM** | 1 to 2 CPU cores |

Everything beyond this reservation can be safely dedicated to guest VM allocations.

#### Central Control Plane Sizing (Calculated Models)

The central SVMM server terminates agent gRPC TLS streams, stores persistent topology in EKV (SQLite), and maintains live inventory in memory:

| Scenario | Total Hosts | VMs / Host | Total Active VMs | Control Plane CPU | Control Plane RAM | EKV Database Disk | Recommended EKV Shards |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Small / Lab** | 1 – 10 | 1 – 10 | 10 – 100 | 2 vCPUs | 2 GB – 4 GB | 10 GB SSD | 2 shards (default) |
| **Cluster Medium** | 100 | 25 | 2,500 | 4 vCPUs | 4 GB – 8 GB | 20 GB NVMe | 4 – 8 shards |
| **Large Fleet** | 500 | 10 | 5,000 | 8 vCPUs | 16 GB | 50 GB NVMe | 8 shards |
| **Enterprise Fleet** | 1,000 | 25 | 25,000 | 16 vCPUs | 32 GB – 64 GB | 100 GB – 200 GB NVMe | 16 shards |

#### Notes on the Control Plane Calculations
1. **BEAM Concurrency:** Each connected agent stream is an Erlang lightweight process (~2.6 KB baseline). 1,000 agent streams require under 600 MB of connection and TLS state.
2. **EKV Sharding:** At 500+ nodes and 5,000+ VMs, set `EKV_SHARDS=8` or `16` in `/etc/svmm/svmm.conf` to distribute SQLite writes across multiple WAL files and CPU threads.
3. **High Availability:** In multi-node production clusters, configure 1 Primary and 1–2 Replicas (`NODE_ROLE=replica`) for zero-loss failover using `svmm-promote`.


