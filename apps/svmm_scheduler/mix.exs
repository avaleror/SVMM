defmodule SvmmScheduler.MixProject do
  use Mix.Project

  def project do
    [
      app: :svmm_scheduler,
      # The version of every app is SVMM/VERSION (the packages set SVMM_VERSION to the tag).
      version:
        System.get_env("SVMM_VERSION") ||
          String.trim(File.read!(Path.expand("../../VERSION", __DIR__))),
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      mod: {SvmmScheduler.Application, []},
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # {:dep_from_hexpm, "~> 0.3.0"},
      # {:dep_from_git, git: "https://github.com/elixir-lang/my_dep.git", tag: "0.1.0"},
      {:svmm, in_umbrella: true}
    ]
  end
end
