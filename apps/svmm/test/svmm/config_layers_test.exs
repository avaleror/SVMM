defmodule Svmm.ConfigLayersTest do
  # Changes the application environment (the file locations) and OS variables: not async.
  use ExUnit.Case, async: false

  alias Svmm.Config

  @keys ~w(SERVER_IP FLOATING_IP DNS_CLUSTER_QUERY)

  setup do
    dir = Path.join(System.tmp_dir!(), "svmm-conf-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    saved_env = Map.new(@keys, &{&1, System.get_env(&1)})
    saved_paths = Application.get_env(:svmm, :config_paths)
    Enum.each(@keys, &System.delete_env/1)

    on_exit(fn ->
      File.rm_rf!(dir)

      Enum.each(saved_env, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      if saved_paths,
        do: Application.put_env(:svmm, :config_paths, saved_paths),
        else: Application.delete_env(:svmm, :config_paths)
    end)

    {:ok, dir: dir}
  end

  defp write(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  defp use_files(paths), do: Application.put_env(:svmm, :config_paths, paths)

  test "the shipped defaults are read, and the administrator's file overrides key by key", %{
    dir: dir
  } do
    shipped = write(dir, "usr-etc.conf", "SERVER_IP=192.0.2.1\nFLOATING_IP=192.0.2.9\n")
    admin = write(dir, "etc.conf", "SERVER_IP=10.0.0.5\n")
    use_files([shipped, admin])

    config = Config.load()
    assert config["SERVER_IP"] == "10.0.0.5"
    # A key the later file does not have keeps the shipped value.
    assert config["FLOATING_IP"] == "192.0.2.9"
    assert {:ok, [^shipped, ^admin]} = Config.config_source()
  end

  test "drop-ins (svmm.conf.d/*.conf) follow their file, in alphabetical order", %{dir: dir} do
    shipped = write(dir, "usr-etc.conf", "SERVER_IP=192.0.2.1\nFLOATING_IP=192.0.2.9\n")
    admin = write(dir, "etc.conf", "SERVER_IP=10.0.0.5\n")
    File.mkdir_p!(Path.join(dir, "etc.conf.d"))
    late = write(dir, "etc.conf.d/50-late.conf", "SERVER_IP=10.0.0.50\n")

    early =
      write(dir, "etc.conf.d/10-early.conf", "SERVER_IP=10.0.0.10\nFLOATING_IP=192.0.2.77\n")

    # Not a *.conf file: ignored.
    write(dir, "etc.conf.d/README", "SERVER_IP=6.6.6.6\n")
    use_files([shipped, admin])

    config = Config.load()
    assert config["SERVER_IP"] == "10.0.0.50"
    assert config["FLOATING_IP"] == "192.0.2.77"
    assert {:ok, [^shipped, ^admin, ^early, ^late]} = Config.config_source()
  end

  test "a file that is not there is skipped, and the others still count", %{dir: dir} do
    shipped = write(dir, "usr-etc.conf", "SERVER_IP=192.0.2.1\n")
    use_files([shipped, Path.join(dir, "missing.conf")])

    assert Config.load()["SERVER_IP"] == "192.0.2.1"
    assert {:ok, [^shipped]} = Config.config_source()
  end

  test "the order given is the priority: the last file wins", %{dir: dir} do
    a = write(dir, "a.conf", "SERVER_IP=1.1.1.1\n")
    b = write(dir, "b.conf", "SERVER_IP=2.2.2.2\n")
    use_files([a, b])
    assert Config.load()["SERVER_IP"] == "2.2.2.2"
    use_files([b, a])
    assert Config.load()["SERVER_IP"] == "1.1.1.1"
  end

  test "environment variables beat every file", %{dir: dir} do
    use_files([write(dir, "a.conf", "SERVER_IP=1.1.1.1\n")])
    System.put_env("SERVER_IP", "9.9.9.9")
    assert Config.load()["SERVER_IP"] == "9.9.9.9"
  end

  test "no file at all", %{dir: dir} do
    use_files([Path.join(dir, "nothing.conf")])
    assert Config.config_source() == :none
    assert Config.load()["SERVER_IP"] == nil
  end

  test "the default search order is UsrEtc first, then the administrator's files" do
    Application.delete_env(:svmm, :config_paths)
    [first | rest] = Config.search_paths()
    assert first == "/usr/etc/svmm/svmm.conf"
    assert "/etc/svmm/svmm.conf" in rest
    assert Enum.find_index(rest, &(&1 == "/etc/svmm/svmm.conf")) < length(rest) - 1
    assert List.last(rest) |> Path.basename() == "svmm.conf"
  end
end
