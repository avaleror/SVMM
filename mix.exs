defmodule Svmm.Umbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      # One version for the release and every app: VERSION, or SVMM_VERSION (the packages set it
      # to the release tag).
      version:
        System.get_env("SVMM_VERSION") || String.trim(File.read!(Path.expand("VERSION", __DIR__))),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      listeners: [Phoenix.CodeReloader],
      releases: releases(),
      dialyzer: [plt_add_apps: [:ex_unit], ignore_warnings: ".dialyzer_ignore.exs"]
    ]
  end

  # One release with every app. The role (primary or replica) is a runtime setting.
  defp releases do
    [
      svmm: [
        include_executables_for: [:unix],
        applications: [
          svmm_topology: :permanent,
          svmm: :permanent,
          svmm_scheduler: :permanent,
          svmm_grpc: :permanent,
          svmm_web: :permanent,
          runtime_tools: :permanent
        ]
      ]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  # Dependencies can be Hex packages:
  #
  #   {:mydep, "~> 0.3.0"}
  #
  # Or git/path repositories:
  #
  #   {:mydep, git: "https://github.com/elixir-lang/mydep.git", tag: "0.1.0"}
  #
  # Type "mix help deps" for more examples and options.
  #
  # Dependencies listed here are available only for this project
  # and cannot be accessed from applications inside the apps/ folder.
  defp deps do
    [
      # Required to run "mix format" on ~H/.heex files from the umbrella root
      {:phoenix_live_view, ">= 0.0.0"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:sbom, "~> 0.7", only: :dev, runtime: false}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  #
  # Aliases listed here are available only for this project
  # and cannot be accessed from applications inside the apps/ folder.
  defp aliases do
    [
      # Dependencies of every app first (the apps cannot load without them), then the web assets.
      # `cmd mix setup` in every app failed on a fresh clone: three apps have no setup alias.
      setup: ["deps.get", "cmd --app svmm_web mix do assets.setup + assets.build"],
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
end
