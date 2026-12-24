import Config

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :svmm_web, SvmmWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "XJyXHW/Ei2tHKpHYIW36tSyLlpvL68wWjbwKGnqkriI1xYflpnDpcMtWeNZF3lzJ",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

config :svmm_topology, default_cluster: false

config :svmm,
  secret_key_base: "XJyXHW/Ei2tHKpHYIW36tSyLlpvL68wWjbwKGnqkriI1xYflpnDpcMtWeNZF3lzJ",
  ekv_data_dir: Path.join(System.tmp_dir!(), "svmm_test_ekv"),
  grpc_enabled: false,
  default_node_name: false

# A host that never goes off must not hold the tests for 30 seconds.
config :svmm, fencing_confirm: [timeout: 400, interval: 20]

# Cheap password hashing in tests, and a known admin for bootstrap tests.
config :svmm, password_iterations: 1_000

# The tests talk to the gRPC listener without certificates.
config :svmm, grpc_tls_default: false
