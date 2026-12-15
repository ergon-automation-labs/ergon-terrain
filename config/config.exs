import Config

# Load .env for local development — **never under `:test`**. A gitignored `.env` is how
# a bot's own shell came to hold `NATS_PORT=4222`, and `config/runtime.exs` reads that
# variable: a test suite would then publish real outcome events onto the production bus
# and look hermetic while doing it. Its two siblings (fitness, chore) grew this guard on
# 2026-10-13 after exactly that; terrain was the third and never got it.
if config_env() != :test and (File.exists?("config/.env") or File.exists?(".env")) do
  path = if File.exists?("config/.env"), do: "config/.env", else: ".env"

  File.stream!(path)
  |> Stream.map(&String.trim_trailing/1)
  |> Stream.reject(&String.starts_with?(&1, "#"))
  |> Stream.reject(&(&1 == ""))
  |> Enum.each(fn line ->
    case String.split(line, "=", parts: 2) do
      [key, value] -> System.put_env(key, value)
      _ -> nil
    end
  end)
end

# Where this bot's test suite is allowed to publish.
#
# `Connection.pick_servers/2` resolves opts -> app config -> `NATS_PORT`/`NATS_HOST` in
# the environment -> 4223. App config is checked *before* the environment, which is the
# only reason this line can be trusted: an exported `NATS_PORT=4222` is overridden here
# instead of being obeyed.
#
# On 2026-12-15 a `make test-all` ran from a shell that exported `NATS_PORT=4222`. Every
# bot suite connected to the *production* broker, and the handler tests published real
# `outcomes.*` events — 22 `workout_log_invalid`, 6 `chore_create_invalid`, 4+4 terrain
# session failures — which the fleet's new activity axis recorded as a day of work. A
# test that publishes a fabricated outcome is worse than a test that fails: it writes a
# false memory, and nothing downstream can tell it from the truth.
#
# So a test run cannot choose production, whatever the shell says.
if config_env() == :test do
  config :bot_army_library_runtime, :nats, servers: [{"localhost", 4223}]
end

config :bot_army_terrain, :deployment_status, "experimental"

config :bot_army_terrain, ecto_repos: [BotArmyTerrain.Repo, BotArmyTerrain.GraphRepo]

# Configure library graph functions to use this bot's repo
config :bot_army_library_core, :graph_repo, BotArmyTerrain.GraphRepo

# Terrain uses its own Postgres schema "terrain" (shared instance).
# Defaults: local dev DB; override with BOT_ARMY_TERRAIN_DB_* or DATABASE_*.
config :bot_army_terrain, BotArmyTerrain.Repo,
  types: BotArmyTerrain.PostgrexTypes,
  database:
    System.get_env("BOT_ARMY_TERRAIN_DB_NAME") ||
      System.get_env("DATABASE_NAME", "ergon_terrain_dev"),
  hostname:
    System.get_env("BOT_ARMY_TERRAIN_DB_HOST") || System.get_env("DATABASE_HOST", "localhost"),
  port:
    String.to_integer(
      System.get_env("BOT_ARMY_TERRAIN_DB_PORT") || System.get_env("DATABASE_PORT", "5432")
    ),
  username:
    System.get_env("BOT_ARMY_TERRAIN_DB_USER") || System.get_env("DATABASE_USER", "postgres"),
  password:
    System.get_env("BOT_ARMY_TERRAIN_DB_PASSWORD") ||
      System.get_env("DATABASE_PASSWORD", "postgres"),
  pool_size: 15

config :logger,
  level: :info,
  backends: [:console]

config :logger, :console,
  format: "[$time] [$level] $message\n",
  metadata: [:correlation_id]

# config/{env}.exs (test.exs, dev.exs, etc.) was never imported, so any
# override it defined (most commonly a *_test database name) was dead code —
# every mix invocation used the settings above unmodified, regardless of
# MIX_ENV. Guarded by File.exists? since not every env has its own file here.
env_config = "#{config_env()}.exs"

if File.exists?(Path.join(__DIR__, env_config)) do
  import_config env_config
end
