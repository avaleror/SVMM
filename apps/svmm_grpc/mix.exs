defmodule SvmmGrpc.MixProject do
  use Mix.Project

  def project do
    [
      app: :svmm_grpc,
      # The version of every app is SVMM/VERSION (the packages set SVMM_VERSION to the tag).
      version:
        System.get_env("SVMM_VERSION") ||
          String.trim(File.read!(Path.expand("../../VERSION", __DIR__))),
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      mod: {SvmmGrpc.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # gRPC transport adapter for the agent protocol. The core (`:svmm`) must never
  # depend on this app: it talks to agents only through the
  # `Svmm.Agents.Transport` behaviour and the `Svmm.Agents.Ingress` funnel.
  defp deps do
    [
      {:svmm, in_umbrella: true},
      # Wire contract shared with the Go agent, pinned to a release tag (never main). For local
      # work on the contract, temporarily use:
      {:svmm_proto, path: "../../../svmm-proto/elixir"},
      # {:svmm_proto, github: "virtmm/svmm-proto", sparse: "elixir", tag: "v0.10.0"},
      {:grpc_server, "~> 1.1"}
    ]
  end
end
