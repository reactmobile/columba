defmodule Columba.MixProject do
  use Mix.Project

  def project do
    [
      app: :columba,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      dialyzer: dialyzer(),
      docs: docs()
    ]
  end

  def application do
    [extra_applications: [:logger, :ssl, :public_key, :crypto]]
  end

  def cli do
    [preferred_envs: [verify: :test]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:mint, "~> 1.7"},
      {:hpax, "~> 1.0"},
      {:telemetry, "~> 1.3"},
      {:nimble_options, "~> 1.1"},
      {:comment_review,
       github: "oberernst/comment_review", tag: "v0.1.2", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false}
    ]
  end

  defp dialyzer do
    [
      plt_local_path: "priv/plts",
      plt_core_path: "priv/plts",
      plt_add_apps: [:mix, :ex_unit],
      flags: [:error_handling, :extra_return, :missing_return]
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md"],
      groups_for_modules: [
        Services: [Columba.APNS, Columba.FCM],
        Notifications: [Columba.APNS.Notification, Columba.FCM.Notification],
        Results: [Columba.Receipt, Columba.Error],
        Observability: [Columba.Telemetry]
      ]
    ]
  end

  defp aliases do
    [
      verify: [
        "format --check-formatted",
        "compile --warnings-as-errors",
        "comments",
        "credo --strict",
        "dialyzer --format short",
        "test --warnings-as-errors"
      ]
    ]
  end
end
