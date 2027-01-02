defmodule SvmmWeb.API.WorkloadsContractTest do
  use SvmmWeb.ConnCase, async: false

  alias Svmm.Agents.{Event, Ingress}
  alias Svmm.Auth.{EKVBackend, Tokens}
  alias Svmm.{Audit, Inventory}

  setup do
    clean_inventory_on_exit()
    n = System.unique_integer([:positive])
    {:ok, a} = Inventory.create_cluster("wa-#{n}")
    {:ok, b} = Inventory.create_cluster("wb-#{n}")
    host_a = host("ha#{n}", a)
    host_b = host("hb#{n}", b)

    users = [
      {:admin, "wadm#{n}", ["admin"], []},
      {:op, "wop#{n}", ["power_user"], [a.id]},
      {:viewer, "wview#{n}", ["viewer"], [a.id]}
    ]

    tokens =
      for {key, name, roles, clusters} <- users, into: %{} do
        :ok = EKVBackend.put_user(name, "password123", roles, clusters: clusters)
        {:ok, secret, _} = Tokens.create(name, %{name: "t", role: hd(roles)})
        {key, secret}
      end

    before = MapSet.new(everything(), &elem(&1, 0))

    on_exit(fn ->
      for {_, name, _, _} <- users do
        Tokens.revoke_all(name)
        EKV.delete(:svmm_cluster, "auth/users/" <> name)
      end

      # A key written with a version is only deleted with one.
      for {key, _v, vsn} <- everything(), key not in before do
        with {:error, _} <- EKV.delete(:svmm_cluster, key),
             do: EKV.delete(:svmm_cluster, key, if_vsn: vsn)
      end
    end)

    {:ok, a: a, b: b, host_a: host_a, host_b: host_b, tokens: tokens, id: uuid()}
  end

  # EKV does not scan an empty prefix.
  defp everything, do: Enum.flat_map(?!..?~, &Enum.to_list(EKV.scan(:svmm_cluster, <<&1>>)))

  defp uuid do
    hex = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> = hex
    Enum.join([a, b, c, d, e], "-")
  end

  defp host(tag, cluster) do
    Ingress.handle(%Event{
      kind: :registration,
      agent_id: "agent-#{tag}",
      received_at: DateTime.utc_now(),
      payload: %{
        connection_type: :system,
        user: "",
        agent_version: "0.9.0",
        proto_version: "0.14.0",
        host: %{uuid: "host-#{tag}", hostname: tag, os: %{}, cpu_model: "x", cpu_count: 1}
      }
    })

    :ok = Inventory.assign_host("host-#{tag}", cluster.id)
    "host-#{tag}"
  end

  defp call(ctx, who, method, path, body \\ nil, headers \\ []) do
    conn =
      Enum.reduce(
        [
          {"authorization", "Bearer " <> ctx.tokens[who]},
          {"accept", "application/json"},
          {"content-type", "application/json"} | headers
        ],
        build_conn(),
        fn {k, v}, conn -> put_req_header(conn, k, v) end
      )

    Phoenix.ConnTest.dispatch(
      conn,
      @endpoint,
      method,
      "/api/v1/workloads" <> path,
      body && Jason.encode!(body)
    )
  end

  defp spec(ctx, extra \\ %{}) do
    Map.merge(
      %{
        "name" => "web",
        "memory_mib" => 2048,
        "vcpus" => 2,
        "disk_kind" => "new_qcow2",
        "disk_size_gib" => 10,
        "source_kind" => "none",
        "network" => "default",
        "placement" => %{"pinned" => ctx.host_a},
        "lifecycle" => "libvirt-autostart",
        "power" => "running"
      },
      extra
    )
  end

  defp body(spec, by \\ "svmmctl"), do: %{"spec" => spec, "managed_by" => by}
  @create [{"if-none-match", "*"}]
  defp match(n), do: [{"if-match", "\"#{n}\""}]

  defp create(ctx, who \\ :op, spec \\ nil, by \\ "svmmctl"),
    do: call(ctx, who, :put, "/" <> ctx.id, body(spec || spec(ctx), by), @create)

  test "create, read, replace, delete", ctx do
    conn = create(ctx)
    assert %{"workload" => wl} = json_response(conn, 201)
    assert get_resp_header(conn, "etag") == [~s("1")]
    assert wl["id"] == ctx.id
    assert wl["spec"] == spec(ctx)
    assert wl["managed_by"] == "svmmctl"
    assert wl["generation"] == 1
    # There is no reconciler yet, so nothing is placed.
    assert %{"phase" => "pending", "host_uuid" => nil} = wl["status"]

    conn = call(ctx, :viewer, :get, "/" <> ctx.id)
    assert json_response(conn, 200) == %{"workload" => wl}
    assert get_resp_header(conn, "etag") == [~s("1")]

    # What was sent comes back as it was: nothing added, nothing normalised.
    changed = Map.delete(spec(ctx, %{"memory_mib" => 4096}), "power")
    conn = call(ctx, :op, :put, "/" <> ctx.id, body(changed), match(1))
    assert %{"workload" => %{"generation" => 2, "spec" => ^changed}} = json_response(conn, 200)
    assert get_resp_header(conn, "etag") == [~s("2")]

    assert %{"id" => id} =
             json_response(call(ctx, :op, :delete, "/" <> ctx.id, nil, match(2)), 202)

    assert id == ctx.id
    assert json_response(call(ctx, :op, :get, "/" <> ctx.id), 404)
    assert json_response(call(ctx, :op, :delete, "/" <> ctx.id), 404)
  end

  test "nobody overwrites a change they have not seen", ctx do
    put = &call(ctx, :op, :put, "/" <> ctx.id, body(spec(ctx)), &1)
    assert %{"error" => %{"code" => "precondition_required"}} = json_response(put.([]), 428)

    # Nothing to replace.
    assert %{"error" => %{"code" => "generation_mismatch"}} = json_response(put.(match(1)), 412)
    assert json_response(put.(@create), 201)
    assert %{"error" => %{"code" => "generation_mismatch"}} = json_response(put.(@create), 412)
    assert json_response(put.(match(1)), 200)
    assert json_response(put.(match(1)), 412)
    assert json_response(put.([{"if-match", "x"}]), 412)
    assert json_response(call(ctx, :op, :delete, "/" <> ctx.id, nil, match(1)), 412)
    assert json_response(call(ctx, :op, :get, "/" <> ctx.id), 200)

    # A generation is never used twice for an id, also after a delete.
    assert json_response(call(ctx, :op, :delete, "/" <> ctx.id), 202)
    assert %{"workload" => %{"generation" => 3}} = json_response(put.(@create), 201)
  end

  test "of many writers at once, one wins", ctx do
    assert json_response(create(ctx), 201)

    statuses =
      1..8
      |> Task.async_stream(
        fn i ->
          call(ctx, :op, :put, "/" <> ctx.id, body(spec(ctx, %{"vcpus" => i})), match(1)).status
        end,
        max_concurrency: 8,
        timeout: 30_000
      )
      |> Enum.map(&elem(&1, 1))

    assert Enum.sort(statuses) == [200 | List.duplicate(412, 7)]

    assert %{"workload" => %{"generation" => 2}} =
             json_response(call(ctx, :op, :get, "/" <> ctx.id), 200)
  end

  test "a workload of another manager is only taken over on purpose", ctx do
    assert json_response(create(ctx, :op, spec(ctx), "gitops:lab"), 201)
    conn = call(ctx, :op, :put, "/" <> ctx.id, body(spec(ctx)), match(1))
    assert %{"error" => %{"code" => "managed_elsewhere"}} = json_response(conn, 409)

    conn = call(ctx, :op, :put, "/#{ctx.id}?force=true", body(spec(ctx)), match(1))

    assert %{"workload" => %{"managed_by" => "svmmctl", "generation" => 2}} =
             json_response(conn, 200)

    # Force is about the manager, never about the generation.
    conn = call(ctx, :op, :put, "/#{ctx.id}?force=true", body(spec(ctx)), match(1))
    assert json_response(conn, 412)
  end

  test "the list has filters", ctx do
    assert json_response(create(ctx, :op, spec(ctx), "gitops:#{ctx.a.id}"), 201)

    ids = fn q ->
      for w <- json_response(call(ctx, :op, :get, q), 200)["workloads"], do: w["id"]
    end

    assert ctx.id in ids.("")
    assert ids.("?managed_by=gitops:#{ctx.a.id}") == [ctx.id]
    assert ids.("?managed_by=nobody") == []
    assert ids.("?cluster_id=#{ctx.a.id}") == [ctx.id]
    assert ctx.id in ids.("?phase=pending")
    assert ids.("?phase=running") == []
  end

  test "a bad workload is refused with the fields, and nothing is stored", ctx do
    bad = [
      {spec(ctx, %{"memmory_mib" => 1}), "memmory_mib"},
      {spec(ctx, %{"placement" => %{"pined" => "x"}}), "placement"},
      {spec(ctx, %{"placement" => %{"pinned" => ctx.host_a, "cluster" => ctx.a.id}}),
       "placement"},
      {spec(ctx, %{"placement" => %{"pinned" => "no-such-host"}}), "placement"},
      {spec(ctx, %{"placement" => "x"}), "placement"},
      {spec(ctx, %{"lifecycle" => "forever"}), "lifecycle"},
      # Autostart needs to know the host.
      {spec(ctx, %{"placement" => %{"cluster" => ctx.a.id}}), "lifecycle"},
      {spec(ctx, %{"power" => "on"}), "power"},
      {spec(ctx, %{"failover" => "always"}), "failover"},
      {spec(ctx, %{"orphan" => "maybe"}), "orphan"},
      {spec(ctx, %{"restart_grace" => -1}), "restart_grace"},
      {spec(ctx, %{"restart_grace" => "-1"}), "restart_grace"},
      {spec(ctx, %{"restart_grace" => "soon"}), "restart_grace"},
      {spec(ctx, %{"name" => "no spaces please"}), "name"},
      {Map.delete(spec(ctx), "name"), "name"},
      {spec(ctx, %{"vcpus" => 0}), "vcpus"},
      # It may hold passwords and everybody who sees the workload would read them.
      {spec(ctx, %{"cloud_init" => %{"user_data" => "x"}}), "cloud_init"}
    ]

    for {spec, field} <- bad do
      conn = create(ctx, :op, spec)
      assert %{"error" => %{"fields" => fields}} = json_response(conn, 422)
      assert Map.has_key?(fields, field), "#{field} is not in #{inspect(fields)}"
    end

    assert json_response(call(ctx, :op, :put, "/" <> ctx.id, %{"spec" => 1}, @create), 422)
    assert json_response(call(ctx, :op, :put, "/" <> ctx.id, %{}, @create), 422)
    extra = Map.put(body(spec(ctx)), "status", %{"phase" => "running"})
    assert json_response(call(ctx, :op, :put, "/" <> ctx.id, extra, @create), 422)
    assert json_response(call(ctx, :op, :put, "/NOT-A-UUID", body(spec(ctx)), @create), 422)
    assert json_response(call(ctx, :op, :get, "/" <> ctx.id), 404)
  end

  test "the other values of the contract are taken", ctx do
    full =
      spec(ctx, %{
        "placement" => %{"cluster" => ctx.a.id},
        "lifecycle" => "cluster",
        "failover" => "on_goodbye",
        "restart_grace" => 60,
        "orphan" => "strict",
        "power" => "stopped"
      })

    assert %{"workload" => %{"spec" => ^full}} = json_response(create(ctx, :op, full), 201)
    # A number as text, given back as it was sent.
    text = %{full | "restart_grace" => "60"}
    conn = call(ctx, :op, :put, "/" <> ctx.id, body(text), match(1))
    assert %{"workload" => %{"spec" => ^text}} = json_response(conn, 200)
  end

  test "roles and clusters", ctx do
    assert json_response(create(ctx, :viewer), 403)
    there = spec(ctx, %{"placement" => %{"pinned" => ctx.host_b}})

    assert %{"error" => %{"fields" => %{"placement" => _}}} =
             json_response(create(ctx, :op, there), 422)

    assert json_response(create(ctx, :admin, there), 201)
    assert json_response(call(ctx, :viewer, :get, "/" <> ctx.id), 404)
    assert json_response(call(ctx, :op, :get, "/" <> ctx.id), 404)
    assert json_response(call(ctx, :op, :delete, "/" <> ctx.id), 404)
    # Not by pulling it into a cluster of theirs either.
    assert json_response(call(ctx, :op, :put, "/" <> ctx.id, body(spec(ctx)), match(1)), 404)

    refute ctx.id in Enum.map(
             json_response(call(ctx, :op, :get, ""), 200)["workloads"],
             & &1["id"]
           )

    assert json_response(call(ctx, :viewer, :delete, "/" <> ctx.id), 403)
    assert json_response(call(ctx, :admin, :get, "/" <> ctx.id), 200)
  end

  test "changes are audited, and the record of managed VMs is not touched", ctx do
    assert json_response(create(ctx), 201)
    assert json_response(call(ctx, :op, :delete, "/" <> ctx.id), 202)
    assert [_ | _] = Audit.list(action: "workload.put", target: ctx.id)
    assert [_ | _] = Audit.list(action: "workload.delete", target: ctx.id)
    assert Svmm.Workloads.get(ctx.id) == nil
    refute Map.has_key?(Svmm.Workloads.all(), ctx.id)
  end

  test "what is stored has a limit, and the right types", ctx do
    junk = String.duplicate("x", 100_000)
    assert create(ctx, :op, spec(ctx, %{"tuning" => %{"junk" => junk}})).status in [413, 422]
    assert json_response(call(ctx, :op, :get, "/" <> ctx.id), 404)

    for {field, value} <- [
          {"network", %{}},
          {"pool", 5},
          {"vnc", "maybe"},
          {"name", ["web"]},
          {"vcpus", [2]}
        ] do
      assert %{"error" => %{"fields" => fields}} =
               json_response(create(ctx, :op, spec(ctx, %{field => value})), 422)

      assert Map.has_key?(fields, field)
    end
  end

  test "the audit trail does not keep a text of any size", ctx do
    long = String.duplicate("n", 50_000)
    create(ctx, :viewer, spec(ctx, %{"name" => long}), long)
    create(ctx, :op, spec(ctx, %{"name" => long}), long)
    # Nor a number where a text belongs.
    number = Integer.pow(10, 900)
    create(ctx, :viewer, spec(ctx, %{"name" => number}), number)
    assert [_, _ | _] = entries = Audit.list(action: "workload.put", target: ctx.id)

    for entry <- entries,
        do: assert(byte_size(inspect(entry, printable_limit: :infinity)) < 1_500)
  end

  test "a replace without placement stays in its cluster", ctx do
    free = Map.drop(spec(ctx, %{"lifecycle" => "create"}), ["placement"])
    assert %{"workload" => %{"cluster_id" => a}} = json_response(create(ctx, :op, free), 201)
    assert a == ctx.a.id
    conn = call(ctx, :admin, :put, "/" <> ctx.id, body(%{free | "vcpus" => 4}), match(1))
    assert %{"workload" => %{"cluster_id" => ^a}} = json_response(conn, 200)
    assert json_response(call(ctx, :op, :get, "/" <> ctx.id), 200)
  end
end
