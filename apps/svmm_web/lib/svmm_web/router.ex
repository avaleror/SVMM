defmodule SvmmWeb.Router do
  use SvmmWeb, :router

  import SvmmWeb.UserAuth,
    only: [fetch_current_user: 2, require_authenticated_user: 2, redirect_if_authenticated: 2]

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {SvmmWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_user
  end

  pipeline :scope_from_url do
    plug SvmmWeb.Plugs.ScopeFromUrl
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug SvmmWeb.API.AuditPlug
  end

  pipeline :api_auth do
    plug SvmmWeb.API.Auth
  end

  scope "/", SvmmWeb do
    pipe_through [:browser, :redirect_if_authenticated]

    get "/login", SessionController, :new
    post "/login", SessionController, :create
  end

  scope "/", SvmmWeb do
    pipe_through :browser

    delete "/logout", SessionController, :delete
  end

  scope "/", SvmmWeb do
    pipe_through [:browser, :require_authenticated_user]

    # The cluster picked in the header: kept in the session, so every page narrows to it.
    put "/scope/cluster", ScopeController, :update
    delete "/scope/cluster", ScopeController, :delete
  end

  scope "/", SvmmWeb do
    pipe_through [:browser, :require_authenticated_user]

    # A host or VM opened by its URL drops a pick of another cluster (see the plug).
    pipe_through :scope_from_url

    live_session :authenticated,
      layout: {SvmmWeb.Layouts, :shell},
      on_mount: [
        {SvmmWeb.UserAuth, :require_authenticated},
        {SvmmWeb.UserAuth, :authorize},
        SvmmWeb.LiveRefresh
      ] do
      live "/", OverviewLive
      live "/server", ServerLive
      live "/admin/security", SecurityLive
      live "/about", AboutLive
      live "/account/tokens", AccountLive.Tokens
      live "/account/password", AccountLive.Password
      live "/admin/users", UserLive.Index
      live "/clusters", ClusterLive.Index
      live "/clusters/:id", ClusterLive.Show
      live "/hosts", HostLive.Index
      live "/hosts/:uuid", HostLive.Show
      live "/networks", NetworkLive.Index
      live "/storage", StorageLive.Index
      live "/vms", VmLive.Index
      live "/vms/new", VmLive.New
      live "/vms/:agent_id/:uuid", VmLive.Show
      live "/vms/:agent_id/:uuid/console", VmLive.Console
    end
  end

  # The REST API: bearer tokens, JSON, every request audited (see docs/rest_api.yaml).
  scope "/api/v1", SvmmWeb.API do
    pipe_through [:api, :api_auth]

    get "/me", MeController, :show

    get "/clusters", ClusterController, :index
    post "/clusters", ClusterController, :create
    get "/clusters/:id", ClusterController, :show
    get "/clusters/:id/checks", ClusterController, :checks
    get "/clusters/:id/resources", ClusterController, :resources
    post "/clusters/:id/adopt", ClusterController, :adopt
    patch "/clusters/:id", ClusterController, :update
    delete "/clusters/:id", ClusterController, :delete

    get "/hosts", HostController, :index
    get "/hosts/:uuid", HostController, :show
    put "/hosts/:uuid/cluster", HostController, :assign
    post "/connections/:agent_id/bind", HostController, :bind
    get "/hosts/:uuid/fencing", FencingController, :show
    put "/hosts/:uuid/fencing", FencingController, :update
    delete "/hosts/:uuid/fencing", FencingController, :delete
    get "/hosts/:uuid/fencing/power", FencingController, :power_status
    post "/hosts/:uuid/fencing/power", FencingController, :power

    get "/connections/:agent_id/pools/:pool/volumes", VolumeController, :index
    post "/connections/:agent_id/pools/:pool/volumes/refresh", VolumeController, :refresh
    post "/connections/:agent_id/pools/:pool/volumes", VolumeController, :create
    post "/connections/:agent_id/pools/:pool/volumes/:name/resize", VolumeController, :resize
    post "/connections/:agent_id/pools/:pool/volumes/:name/clone", VolumeController, :clone
    post "/connections/:agent_id/pools/:pool/volumes/:name/download", VolumeController, :download
    delete "/connections/:agent_id/pools/:pool/volumes/:name", VolumeController, :delete

    post "/connections/:agent_id/networks", NetworkController, :create
    post "/connections/:agent_id/networks/:network/actions/:op", NetworkController, :run
    post "/connections/:agent_id/pools", PoolController, :create
    post "/connections/:agent_id/pools/:pool/actions/:op", PoolController, :run

    get "/vms", VmController, :index
    post "/vms", VmController, :create
    get "/vms/:agent_id/:uuid", VmController, :show
    post "/vms/:agent_id/:uuid/adopt", VmController, :adopt
    delete "/vms/:agent_id/:uuid/adopt", VmController, :unadopt
    delete "/vms/:agent_id/:uuid", VmController, :delete
    post "/vms/:agent_id/:uuid/clone", VmController, :clone
    get "/vms/:agent_id/:uuid/snapshots", SnapshotController, :index
    post "/vms/:agent_id/:uuid/snapshots", SnapshotController, :create
    post "/vms/:agent_id/:uuid/snapshots/:name/revert", SnapshotController, :revert
    delete "/vms/:agent_id/:uuid/snapshots/:name", SnapshotController, :delete
    put "/vms/:agent_id/:uuid/autostart", SnapshotController, :autostart
    patch "/vms/:agent_id/:uuid/settings", VmController, :settings
    post "/vms/:agent_id/:uuid/undefine", SnapshotController, :undefine
    put "/vms/:agent_id/:uuid/xml", VmController, :update_xml
    post "/vms/:agent_id/:uuid/actions/:action", VmController, :power
    put "/vms/:agent_id/:uuid/cdroms/:target", VmController, :media

    get "/vms/:agent_id/:uuid/interfaces", InterfaceController, :index
    post "/vms/:agent_id/:uuid/interfaces", InterfaceController, :create
    patch "/vms/:agent_id/:uuid/interfaces/:mac", InterfaceController, :update
    delete "/vms/:agent_id/:uuid/interfaces/:mac", InterfaceController, :delete
    get "/vms/:agent_id/:uuid/disks", DiskController, :index
    post "/vms/:agent_id/:uuid/disks", DiskController, :create
    patch "/vms/:agent_id/:uuid/disks/:target", DiskController, :update
    delete "/vms/:agent_id/:uuid/disks/:target", DiskController, :delete
    get "/vms/:agent_id/:uuid/filesystems", FilesystemController, :index
    post "/vms/:agent_id/:uuid/filesystems", FilesystemController, :create
    delete "/vms/:agent_id/:uuid/filesystems/:target", FilesystemController, :delete
    put "/vms/:agent_id/:uuid/interfaces/:mac/link", InterfaceController, :link

    get "/workloads", WorkloadController, :index
    get "/workloads/:id", WorkloadController, :show
    put "/workloads/:id", WorkloadController, :put
    delete "/workloads/:id", WorkloadController, :delete

    get "/commands", CommandController, :index
    get "/commands/:id", CommandController, :show

    get "/tokens", TokenController, :index
    post "/tokens", TokenController, :create
    delete "/tokens/:id", TokenController, :delete

    get "/users", UserController, :index
    post "/users", UserController, :create
    get "/users/:username", UserController, :show
    patch "/users/:username", UserController, :update
    delete "/users/:username", UserController, :delete

    get "/server", ServerController, :show
    get "/audit", AuditController, :index
  end

  # Enable LiveDashboard in development
  if Application.compile_env(:svmm_web, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: SvmmWeb.Telemetry
    end
  end
end
