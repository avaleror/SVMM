defmodule SvmmWeb.API.WorkloadController do
  @moduledoc """
  Workloads (`Svmm.WorkloadSpecs`, design §23.10). A PUT only stores: no VM is created, changed or
  removed, and the status stays `pending` until there is a reconciler.
  """
  use SvmmWeb.API.Controller

  alias Svmm.Auth.Policy
  alias Svmm.{Inventory, WorkloadSpecs}
  alias Svmm.Agents.VmSpec

  # Characters of `managed_by`, and of each text in the audit detail.
  @max_text 255

  @status %{
    phase: "pending",
    host_uuid: nil,
    agent_id: nil,
    reasons: [],
    observed_generation: 0
  }

  def index(conn, params) do
    with :ok <- authorize(conn, :view) do
      workloads =
        WorkloadSpecs.list()
        |> visible(conn, & &1.cluster_id)
        |> filter(params["cluster_id"], & &1.cluster_id)
        |> filter(params["managed_by"], & &1.managed_by)
        |> filter(params["phase"], fn _ -> @status.phase end)

      json(conn, %{workloads: Enum.map(workloads, &workload/1)})
    end
  end

  def show(conn, %{"id" => id}) do
    with :ok <- authorize(conn, :view),
         {:ok, found, _version} <- fetch(conn, id) do
      reply(conn, 200, found)
    end
  end

  @doc """
  Creates (`If-None-Match: *`) or replaces (`If-Match: "<generation>"`) a workload:
  `{"spec": {...}, "managed_by": "svmmctl"}`. `?force=true` takes it over from another manager.
  """
  def put(conn, %{"id" => id}) do
    body = conn.body_params
    conn = audit(conn, "workload.put", id, audit_detail(body))

    with :ok <- authorize(conn, :manage),
         :ok <- check_id(id),
         {:ok, spec, managed_by} <- check_body(body),
         {:ok, wanted} <- precondition(conn),
         {:ok, current, version} <- fetch_or_new(conn, id),
         :ok <- check_generation(wanted, current),
         :ok <- check_manager(conn, current, managed_by),
         {:ok, cluster_id} <- check_spec(conn, id, spec, current),
         {:ok, stored} <- WorkloadSpecs.put(id, spec, managed_by, cluster_id, version) do
      conn
      |> audit("workload.put", id, audit_detail(body, stored.generation))
      |> reply(if(current, do: 200, else: 201), stored)
    else
      error -> refuse(conn, error)
    end
  end

  @doc """
  Removes a workload; `If-Match` is honoured. No VM is touched, so `remove_storage` is accepted and
  does nothing yet.
  """
  def delete(conn, %{"id" => id}) do
    conn = audit(conn, "workload.delete", id)

    with :ok <- authorize(conn, :manage),
         {:ok, current, version} <- fetch(conn, id),
         conn = audit(conn, "workload.delete", id, audit_detail(current)),
         :ok <- check_generation(if_match(conn), current),
         :ok <- WorkloadSpecs.delete(id, version) do
      conn |> put_status(202) |> json(%{id: id})
    else
      error -> refuse(conn, error)
    end
  end

  # --- helpers ---

  defp workload(w) do
    w
    |> Map.take([:id, :spec, :managed_by, :cluster_id, :generation])
    |> Map.put(:status, @status)
  end

  defp reply(conn, status, found) do
    conn
    |> put_resp_header("etag", ~s("#{found.generation}"))
    |> put_status(status)
    |> json(%{workload: workload(found)})
  end

  defp filter(workloads, nil, _fun), do: workloads
  defp filter(workloads, value, fun), do: Enum.filter(workloads, &(fun.(&1) == value))

  # Never the spec, only its name. Cut, because a refused request can hold a text of any size.
  defp audit_detail(%{spec: spec} = w),
    do: audit_detail(%{"spec" => spec, "managed_by" => w.managed_by}, w.generation)

  defp audit_detail(body, generation \\ nil) do
    name = if is_map(body["spec"]), do: body["spec"]["name"]

    texts =
      for {key, value} <- [name: name, managed_by: body["managed_by"]],
          is_binary(value),
          into: %{},
          do: {key, cut(value)}

    if generation, do: Map.put(texts, :generation, generation), else: texts
  end

  # Codepoints, not `String.slice/3`: one grapheme can be of any size.
  defp cut(text),
    do: text |> Stream.unfold(&String.next_codepoint/1) |> Enum.take(@max_text) |> Enum.join()

  defp fetch(conn, id) do
    case fetch_or_new(conn, id) do
      {:ok, nil, _version} -> {:error, :not_found}
      other -> other
    end
  end

  # `{:ok, nil, version}` when there is none; one the caller may not see is not found.
  defp fetch_or_new(conn, id) do
    {current, version} = WorkloadSpecs.read(id)

    if current == nil or Policy.sees_cluster?(principal(conn), current.cluster_id),
      do: {:ok, current, version},
      else: {:error, :not_found}
  end

  defp check_id(id) do
    if VmSpec.uuid?(id),
      do: :ok,
      else: {:error, {:invalid, %{id: "must be a lowercase UUID"}}}
  end

  defp check_body(body) do
    managed_by = Map.get(body, "managed_by", "")
    unknown = Map.keys(body) -- ["spec", "managed_by"]

    cond do
      unknown != [] ->
        {:error, {:invalid, Map.new(unknown, &{&1, "unknown field"})}}

      not is_map(body["spec"]) ->
        {:error, {:invalid, %{spec: "is required and must be an object"}}}

      not is_binary(managed_by) or cut(managed_by) != managed_by ->
        {:error, {:invalid, %{managed_by: "must be a text of at most #{@max_text} characters"}}}

      true ->
        {:ok, body["spec"], managed_by}
    end
  end

  defp precondition(conn) do
    case {if_match(conn), get_req_header(conn, "if-none-match")} do
      {nil, []} -> {:error, :precondition_required}
      {nil, ["*"]} -> {:ok, :none}
      {wanted, []} -> {:ok, wanted}
      _ -> {:error, {:invalid, "Send either If-None-Match: * or If-Match, not both."}}
    end
  end

  # The generation as the client wrote it: only what we gave in the ETag can match.
  defp if_match(conn) do
    case get_req_header(conn, "if-match") do
      [] -> nil
      values -> Enum.join(values, ", ")
    end
  end

  defp check_generation(nil, _current), do: :ok
  defp check_generation(:none, nil), do: :ok

  defp check_generation(wanted, %{generation: n}) when is_binary(wanted),
    do: if(wanted == ~s("#{n}"), do: :ok, else: {:error, :generation_mismatch})

  defp check_generation(_wanted, _current), do: {:error, :generation_mismatch}

  defp check_manager(_conn, nil, _managed_by), do: :ok
  defp check_manager(_conn, %{managed_by: same}, same), do: :ok

  defp check_manager(conn, current, _managed_by) do
    if conn.query_params["force"] == "true",
      do: :ok,
      else: {:error, {:managed_elsewhere, current.managed_by}}
  end

  defp check_spec(conn, id, spec, current) do
    case {WorkloadSpecs.check(id, spec), placement(conn, spec, current)} do
      {:ok, {:ok, cluster_id}} -> {:ok, cluster_id}
      {:ok, {:error, message}} -> {:error, {:invalid, %{"placement" => message}}}
      {{:error, errors}, {:ok, _}} -> {:error, {:invalid, errors}}
      {{:error, errors}, {:error, m}} -> {:error, {:invalid, Map.put(errors, "placement", m)}}
    end
  end

  # The cluster the workload goes to, with the rules of `POST /vms`. A replace that does not say it
  # leaves the workload where it is.
  defp placement(conn, %{"placement" => place}, _current) when is_map(place) do
    unknown = Map.keys(place) -- ["pinned", "cluster", "host_selector"]

    case place do
      _ when unknown != [] -> {:error, "unknown field: #{Enum.join(unknown, ", ")}"}
      %{"host_selector" => _} -> {:error, "host_selector is not supported yet"}
      %{"pinned" => _, "cluster" => _} -> {:error, "takes pinned or cluster, not both"}
      %{"pinned" => host} -> pinned(conn, host)
      %{"cluster" => cluster} -> in_cluster(conn, cluster)
      _ -> {:error, "needs pinned or cluster"}
    end
  end

  defp placement(_conn, %{"placement" => _}, _current), do: {:error, "must be an object"}

  defp placement(_conn, _spec, %{cluster_id: cluster_id}), do: {:ok, cluster_id}

  defp placement(conn, _spec, nil) do
    case principal(conn).clusters do
      :all -> {:ok, nil}
      [only] -> {:ok, only}
      _ -> {:error, "is required: you do not have exactly one cluster"}
    end
  end

  defp pinned(conn, host) do
    with true <- is_binary(host), {:ok, found} <- fetch_host(conn, host) do
      {:ok, found.cluster_id}
    else
      _ -> {:error, "unknown host"}
    end
  end

  defp in_cluster(conn, cluster) do
    if is_binary(cluster) and Policy.sees_cluster?(principal(conn), cluster) and
         Inventory.get_cluster(cluster) != nil,
       do: {:ok, cluster},
       else: {:error, "unknown cluster"}
  end

  defp refuse(conn, {:error, :precondition_required}) do
    message = "Send If-None-Match: * to create, or If-Match with the generation to replace."
    SvmmWeb.API.error(conn, 428, "precondition_required", message)
  end

  defp refuse(conn, {:error, :generation_mismatch}) do
    message = "The workload is not at the generation the request expects: read it again."
    SvmmWeb.API.error(conn, 412, "generation_mismatch", message)
  end

  defp refuse(conn, {:error, {:managed_elsewhere, by}}) do
    message = "The workload is managed by #{inspect(by)}; force=true takes it over."
    SvmmWeb.API.error(conn, 409, "managed_elsewhere", message)
  end

  defp refuse(conn, {:error, :unconfirmed}) do
    message = "It is not known whether the change was stored: read the workload again."
    SvmmWeb.API.error(conn, 503, "unconfirmed", message)
  end

  defp refuse(_conn, error), do: error
end
