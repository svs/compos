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

# The Scheme compiler backend: :off, :packages or :always (Compos.Scheme.Native).
# :packages, the default, compiles every loaded file (bootstrap, load, hot
# reload) and leaves ad-hoc evals interpreted. COMPOS_NATIVE=off|always overrides;
# always runs a test suite with every lexical lambda native.
config :compos_scheme, native: String.to_atom(System.get_env("COMPOS_NATIVE", "packages"))

config :compos_ui, Compos.Ui.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  # every interface, so a browser on a private network reaches the editor;
  # Compos.Ui.Reach admits loopback and the trusted networks only
  http: [ip: {0, 0, 0, 0}, port: 4004],
  server: true,
  check_origin: false,
  secret_key_base: "compos-dev-secret-key-base-0123456789-0123456789-0123456789-0123456789",
  render_errors: [formats: [html: Compos.Ui.ErrorHTML], layout: false],
  pubsub_server: Compos.Ui.PubSub,
  live_view: [signing_salt: "compos-lv-salt"]

# the networks besides loopback that Compos.Ui.Reach admits, as CIDRs.
# The default is Tailscale; COMPOS_TRUSTED_NETWORKS replaces it.
config :compos_ui, trusted_networks: ["100.64.0.0/10", "fd7a:115c:a1e0::/48"]

# the origin previewed apps run in — a different port is a different origin,
# which is the whole point: an app's JavaScript can never read the editor
config :compos_ui, app_port: 4005

# Dormant buffers remain durable and in history; only their live processes
# are released. Zero disables idle eviction.
config :compos_core, buffer_idle_timeout_ms: 24 * 60 * 60 * 1_000
# daemon_registry_path defaults at runtime to Compos.Core.machine_state_dir()/daemons.json.
# Never expand ~ here: config.exs is evaluated at build time, so a release
# would carry the build machine's home (/home/runner on CI).

# One HTTP/2 connection carries every round of a turn. Under HTTP/1 the
# editor opened a new connection for each round and paid the TLS handshake
# again: measured at 450-600 ms a round to openrouter.ai, which is 8 s on a
# turn of 18 rounds. Finch multiplexes an HTTP/2 connection, so the rounds
# after the first cost no handshake. M-x chat-perf shows the http connect
# rows, and a working pool shows one of them per turn, not one per round.
config :req_llm, stream_pool_protocols: [:http2]

# A Scheme execution runs on its own process. The bound kills that process
# when its heap passes the limit, so one runaway loop cannot take the memory
# of the machine. Zero disables the bound.
config :compos_core, scheme_heap_limit_mb: 1024

# cron times are local times; Quantum and Crontab need a zone database
config :elixir, :time_zone_database, Tz.TimeZoneDatabase

# The nesting one Scheme program may reach. The evaluator reads the process
# stack, which a tail call does not grow, so this bounds real recursion and
# never an iteration count. It stops a function that calls itself with no
# base case in about 100 ms, before the heap bound above can see it. Zero
# disables the bound.
config :compos_scheme, max_recursion_depth: 100_000

config :phoenix, :json_library, Jason

if config_env() == :dev do
  # A saved file reaches the running daemon with no restart: Scheme reloads
  # its changed forms, Elixir recompiles in a child process and the VM swaps
  # the changed modules in. Compos.Core.Hotload owns the watcher; the
  # compiler is named here so a test can name a stub.
  config :compos_core,
    hotload: true,
    hotload_recompile: {Compos.Core.Hotload.Compile, :compile, []},
    # the modules that hold a page's stylesheet and script: a swap of one
    # bumps the boot id, so every open page reloads itself
    hotload_page_modules: [Compos.Ui.Layouts, Compos.Ui.MobileLayouts],
    # the directories that hold a page's static stylesheet and script: a
    # saved .css or .js there bumps the boot id the same way
    hotload_page_assets: ["apps/compos_ui/priv/static"]

  # code_reloader runs `mix compile` inside this VM on a browser request, and
  # purges the modules an outside compile changed before it starts. Both steps
  # leave a module missing for as long as the compile runs. Hotload above does
  # the same work in a child process and swaps the beams in without a gap, so
  # the endpoint must not reload code itself. live_reload stays: it only tells
  # the browser to reload the page.
  config :compos_ui, Compos.Ui.Endpoint,
    code_reloader: false,
    debug_errors: true,
    live_reload: [
      patterns: [
        ~r"apps/compos_ui/priv/static/.*(js|css|png|jpeg|jpg|gif|svg)$",
        ~r"apps/compos_ui/(lib|priv)/.*(ex|heex)$"
      ]
    ]
end

# COMPOS_VERIFY=1 mix run --no-halt: an isolated daemon (own port, home,
# socket) for verifying changes from a worktree while the real one runs
if config_env() == :dev and System.get_env("COMPOS_VERIFY") do
  config :compos_ui, Compos.Ui.Endpoint, http: [ip: {127, 0, 0, 1}, port: 4104]
  config :compos_ui, app_port: 4105

  config :compos_core,
    home: "/tmp/compos-verify-home",
    desktop_path: "/tmp/compos-verify-home/state/desktop.etf"

  config :compos_rpc, socket_path: "/tmp/compos-verify.sock"
end

if config_env() == :test do
  # The suffix has three parts, so two test runs never share a home, a
  # socket or a desktop file; if they do, evals land in the other VM and
  # SQLite answers :busy.
  #
  # - the checkout: runs from different worktrees differ.
  # - MIX_TEST_PARTITION: each partition of `mix test --partitions N`
  #   differs.
  # - the run: the OS pid of the VM that first read this file, so two runs
  #   started at once from one checkout differ. COMPOS_TEST_RUN carries it
  #   to a second read in the same VM and to a child process, which then
  #   share the run's home. The test helpers remove the run's files on exit.
  run =
    System.get_env("COMPOS_TEST_RUN") ||
      (fn ->
         pid = System.pid()
         System.put_env("COMPOS_TEST_RUN", pid)
         pid
       end).()

  suffix =
    Integer.to_string(:erlang.phash2(Path.expand(".")), 36) <>
      (System.get_env("MIX_TEST_PARTITION") || "") <> "-r" <> run

  # Share the content-addressed native Scheme cache across test runs so boot
  # does not recompile ~150 Scheme files to Core Erlang from scratch (~20s).
  # Native.cache!/2 writes to a unique temp file and renames atomically.
  config :compos_scheme, native_cache: Path.expand("../_build/test/scheme-native", __DIR__)

  config :compos_rpc, socket_path: "/tmp/compos-rpc-test-#{suffix}.sock"

  config :compos_core,
    home: "/tmp/compos-test-home-#{suffix}",
    # each partition owns its socket already; the guard would only add a
    # probe with a timeout to every test VM's boot
    single_daemon_guard: false,
    provenance_path: ":memory:",
    desktop_path: "/tmp/compos-desktop-test-#{suffix}.etf",
    daemon_registry_path: "/tmp/compos-daemons-test-#{suffix}.json",
    # never the Rex server of the person running the tests
    rex_socket: "/tmp/compos-test-home-#{suffix}/rex/server.sock",
    # grammars and the model catalog are machine-wide; a run keeps its own
    machine_cache_dir: "/tmp/compos-test-home-#{suffix}/machine-cache",
    desktop_autorestore: false,
    # a visit of a file in a worktree checkout must not boot a daemon for it
    workspace_daemons: false,
    # never run the profile of the person running the tests
    login_shell_path: false,
    # never spawn a real ACP adapter subprocess in tests unless a test overrides
    default_acp_transport: Compos.Core.Agent.Transport.Null

  config :logger, level: :warning

  config :compos_ui, Compos.Ui.Endpoint,
    http: [ip: {127, 0, 0, 1}, port: 4046],
    server: false

  # no listening socket in tests: concurrent worktrees would fight for the
  # port, and the router answers a Plug.Test conn without one
  config :compos_ui, app_port: nil

  # no oembed fetches from tests: a cache miss stays :pending
  config :compos_ui, oembed_fetch: false
end

# The installed compos: LiveView narrates every keystroke at debug, and the
# release's log is the file people read when something goes wrong.
if config_env() == :prod do
  config :logger, level: :info
end

# Sample configuration:
#
#     config :logger, :default_handler,
#       level: :info
#
#     config :logger, :default_formatter,
#       format: "$date $time [$level] $metadata$message\n",
#       metadata: [:user_id]
#

# A Linux release runs on Burrito's musl runtime, so its Rust NIFs must be
# built for musl too. The release workflow sets COMPOS_NIF_TARGET and
# COMPOS_CARGO; without them Rustler builds for the machine it runs on.
if nif_target = System.get_env("COMPOS_NIF_TARGET") do
  for nif <- [Compos.Core.TS, Compos.Core.RopeNif, Compos.Core.BufferHistoryNif] do
    config :compos_core, nif,
      target: nif_target,
      cargo: {:bin, System.get_env("COMPOS_CARGO", "cargo")}
  end
end
