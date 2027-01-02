defmodule Svmm.Topology.Migrations do
  @moduledoc """
  The data version of the topology store, and the migrations that move older data forward.

  EKV holds `topology/meta/data_version`, an integer (missing means 0: data written before
  versions existed). Each release that changes how something is stored adds a migration at the end
  of `migrations/0`: a numbered function that rewrites the old keys and must be idempotent, because
  a crash between the rewrite and the new version makes it run again.

    * `run/0` is for the primary, at boot: it refuses data newer than this code, then runs every
      migration above the stored version in order and stores the version after each one.
    * `check/0` is for replicas: they never migrate (a migration reaches them as ordinary writes),
      but a replica on code older than the data must not start, or it could be promoted onto it.
    * A downgrade is a restore of the backup taken before the upgrade; there are no reverse
      migrations.
  """

  require Logger

  @key "topology/meta/data_version"

  @typedoc "Why the store cannot be used by this code."
  @type refusal :: {:data_too_new, stored :: non_neg_integer(), supported :: non_neg_integer()}

  @doc "The migrations, oldest first, as `{version, function}`. Versions are 1, 2, 3 without gaps."
  @spec migrations() :: [{pos_integer(), (-> any())}]
  def migrations do
    [
      # Hosts that registered before the Default cluster existed move into it.
      {1, &Svmm.Topology.migrate_default_cluster/0}
    ]
  end

  @doc "The data version this code writes: the number of its last migration."
  @spec latest(list()) :: non_neg_integer()
  def latest(migrations \\ migrations()),
    do: migrations |> Enum.map(&elem(&1, 0)) |> Enum.max(fn -> 0 end)

  @doc "The data version stored in EKV (0 when none was ever written)."
  @spec stored() :: non_neg_integer()
  def stored, do: EKV.get(ekv(), @key) || 0

  @doc "Refuses data written by a newer release. For every role."
  @spec check(list()) :: :ok | {:error, refusal()}
  def check(migrations \\ migrations()) do
    stored = stored()
    supported = latest(migrations)
    if stored > supported, do: {:error, {:data_too_new, stored, supported}}, else: :ok
  end

  @doc "Runs the pending migrations, in order. Only on the primary."
  @spec run(list()) :: :ok | {:error, refusal()}
  def run(migrations \\ migrations()) do
    with :ok <- check(migrations) do
      stored = stored()

      for {version, fun} <- Enum.sort_by(migrations, &elem(&1, 0)), version > stored do
        Logger.info("Migrating the topology data to version #{version}")
        fun.()
        :ok = EKV.put(ekv(), @key, version)
      end

      :ok
    end
  end

  @doc "The operator message for a refusal."
  @spec message(refusal()) :: String.t()
  def message({:data_too_new, stored, supported}) do
    "SVMM cannot start: the data was written by a newer SVMM (data version #{stored}); this " <>
      "release understands up to #{supported}. Install the release that wrote it, or restore " <>
      "the backup taken before the upgrade. Data is never migrated backwards."
  end

  defp ekv, do: Application.get_env(:svmm_topology, :ekv, :svmm_cluster)
end
