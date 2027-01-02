defmodule Svmm.Audit do
  @moduledoc """
  The audit trail: who did what, through which door. The REST API records every request that
  changes something and every refused request (no or bad token, role too low, cluster not
  allowed). Entries live in EKV (`audit/<time>-<n>`), so they replicate with the rest, and
  are dropped after `config :svmm, :audit_retention_days` (default 180).

  An entry: `at`, `actor` (username, or `nil` when nobody was identified), `via` (`:token`,
  `:session` or `:none`), `token_id`, `action` (for example `"vm.delete"`), `target`,
  `outcome` (`:ok`, `:error` or `:denied`), `status` (HTTP), `remote_ip` and `detail` (a map
  of safe values: never secrets, never whole XML documents).

  Anybody can send a request without a token, so those do not get an entry each
  (`record_anonymous/3`): how much is stored must not depend on people without an account.
  """

  @ekv :svmm_cluster
  @prefix "audit/"
  @default_retention_days 180
  @hour 3600
  @max_groups 20

  @type entry :: %{
          at: DateTime.t(),
          actor: String.t() | nil,
          via: :token | :session | :none,
          token_id: String.t() | nil,
          action: String.t(),
          target: String.t() | nil,
          outcome: :ok | :error | :denied,
          status: non_neg_integer() | nil,
          remote_ip: String.t() | nil,
          detail: map()
        }

  @doc "Records an entry (missing fields get defaults)."
  @spec record(map()) :: :ok
  def record(attrs) do
    now = Map.get(attrs, :at, DateTime.utc_now())

    entry =
      Map.merge(
        %{
          at: now,
          actor: nil,
          via: :none,
          token_id: nil,
          action: "unknown",
          target: nil,
          outcome: :ok,
          status: nil,
          remote_ip: nil,
          detail: %{}
        },
        Map.put(attrs, :at, now)
      )

    key =
      "#{@prefix}#{pad(DateTime.to_unix(now, :microsecond))}-#{System.unique_integer([:positive])}"

    :ok = EKV.put(@ekv, key, entry)
    if :rand.uniform(200) == 1, do: prune(now)
    :ok
  end

  @doc """
  Records something refused to somebody who is not identified. Requests are counted for each
  `group` (a kind of request and where it comes from, such as `{:api, address}`) and hour. Only the
  1st, 10th, 100th, 1000th... get an entry, with that number in `detail.times`. After
  #{@max_groups} groups of a kind in an hour, the rest of them are counted together.
  """
  @spec record_anonymous({atom(), term()}, map(), DateTime.t()) :: :ok
  def record_anonymous({_kind, _source} = group, attrs, now \\ DateTime.utc_now()) do
    hour = div(DateTime.to_unix(now), @hour)
    {_kind, source} = group = admit(hour, group)
    times = count({hour, group})

    if power_of_ten?(times) do
      attrs = if source == :others, do: several(attrs), else: attrs
      detail = Map.get(attrs, :detail, %{})
      detail = if times > 1, do: Map.put(detail, :times, times), else: detail
      record(Map.merge(attrs, %{at: now, detail: detail}))
    else
      :ok
    end
  end

  # One request of many people says nothing about the others.
  defp several(attrs), do: Map.merge(attrs, %{target: "several", remote_ip: "several"})

  # A new group takes one of the places of the hour, or is counted with the others.
  defp admit(hour, {kind, _source} = group) do
    if :ets.member(__MODULE__, {hour, group}) do
      group
    else
      place = count({hour, {:places, kind}})
      if place == 1, do: forget_before(hour)
      if place <= @max_groups, do: group, else: {kind, :others}
    end
  end

  defp count(key), do: :ets.update_counter(__MODULE__, key, 1, {key, 0})

  defp forget_before(hour),
    do: :ets.select_delete(__MODULE__, [{{{:"$1", :_}, :_}, [{:<, :"$1", hour}], [true]}])

  defp power_of_ten?(1), do: true
  defp power_of_ten?(n) when rem(n, 10) == 0, do: power_of_ten?(div(n, 10))
  defp power_of_ten?(_n), do: false

  @doc """
  Entries, newest first. Options: `:limit` (default 100), `:actor`, `:action` (a prefix such as
  `"vm."`) and `:outcome`.
  """
  @spec list(keyword()) :: [entry()]
  def list(opts \\ []) do
    @ekv
    |> EKV.scan(@prefix)
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Stream.map(&elem(&1, 1))
    |> Stream.filter(&field_is?(&1, :actor, opts[:actor]))
    |> Stream.filter(&field_is?(&1, :outcome, opts[:outcome]))
    |> Stream.filter(&prefixed?(&1, opts[:action]))
    |> Enum.take(Keyword.get(opts, :limit, 100))
  end

  @doc "Deletes the entries older than the retention period."
  @spec prune(DateTime.t()) :: :ok
  def prune(now \\ DateTime.utc_now()) do
    days = Application.get_env(:svmm, :audit_retention_days, @default_retention_days)
    limit = "#{@prefix}#{pad(DateTime.to_unix(DateTime.add(now, -days * 86_400), :microsecond))}"

    for {key, _entry, _vsn} <- EKV.scan(@ekv, @prefix), key < limit, do: EKV.delete(@ekv, key)
    :ok
  end

  defp field_is?(_entry, _field, nil), do: true
  defp field_is?(entry, field, wanted), do: Map.get(entry, field) == wanted

  defp prefixed?(_entry, nil), do: true
  defp prefixed?(entry, prefix), do: String.starts_with?(entry.action, prefix)

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(20, "0")
end
