# The grpc library does not define these types in its specs (GRPC.Server.Stream.t/0 and
# GRPC.Credential.t/0 are structs), so dialyzer cannot find them. Nothing to fix on our side.
[
  {"lib/svmm/grpc/agent_server.ex", :unknown_type},
  {"lib/svmm/grpc/console_tunnel.ex", :unknown_type},
  {"lib/svmm/grpc/tls.ex", :unknown_type}
]
