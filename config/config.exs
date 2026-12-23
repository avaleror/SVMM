# This file is responsible for configuring your umbrella
# and **all applications** and their dependencies with the
# help of the Config module.
#
# Note that all applications in your umbrella share the
# same configuration and dependencies, which is why they
# all use the same configuration file. If you want different
# configurations or dependencies per app, it is best to
# move said applications out of the umbrella.
import Config

config :svmm_web,
  generators: [context_app: :svmm]

# Configures the endpoint
config :svmm_web, SvmmWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: SvmmWeb.ErrorHTML, json: SvmmWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Svmm.PubSub,
  live_view: [signing_salt: "BOWJAUmD8lJXggG52ulMQLeTloitcfqI"]

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  svmm_web: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../apps/svmm_web/assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.0",
  svmm_web: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("../apps/svmm_web", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
# Agent transport adapter (lives in the independent :svmm_grpc app). The core
# defaults to Svmm.Agents.Transport.Noop when this is unset.
config :svmm, :agent_transport, Svmm.Grpc.Transport

# One gRPC message (an event or a console frame) may be at most 16 MiB. The default is 2 GiB, which
# lets one agent with a valid certificate make the server allocate that much. A stream as a whole
# is bounded separately (`max_body_size` in SvmmGrpc.Application).
config :grpc, max_message_length: 16 * 1024 * 1024

import_config "#{config_env()}.exs"

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"
