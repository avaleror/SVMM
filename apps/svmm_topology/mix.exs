defmodule SvmmTopology.MixProject do
  use Mix.Project

  def project do
    [
      app: :svmm_topology,
      # The version of every app is SVMM/VERSION (the packages set SVMM_VERSION to the tag).
      version:
        System.get_env("SVMM_VERSION") ||
          String.trim(File.read!(Path.expand("../../VERSION", __DIR__))),
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      mod: {Svmm.Topology.Application, []},
      extra_applications: [:logger]
    ]
  end

  # Persistent topology layer. It depends on no other umbrella app: it knows
  # nothing about agents, liveness, transports or the web UI.
  defp deps do
    [
      {:ekv, "~> 0.4.0"},
      {:phoenix_pubsub, "~> 2.1"}
    ]
  end
end
