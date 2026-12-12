defmodule BotArmyTerrain.Release do
  @moduledoc """
  Release tasks for the Terrain bot.

  Used for running database migrations from a compiled OTP release:

      /path/to/terrain_bot/bin/terrain_bot eval 'BotArmyTerrain.Release.migrate()'

  ## Why `create/1` retries

  `storage_up/1` opens the maintenance database through the same pool the running app
  uses, and it gives up after a four-second queue wait. On mini that wait expires while
  the node is loaded — three terrain deploys in a row failed the whole salt state on it,
  with a database that already existed and a `create` whose only job was to say so.

  Creating a database is idempotent; a queue timeout is not a fact about the schema. So the
  attempt is retried with a backoff, and only a failure that survives every attempt raises.
  The retry is a public function (`create_with/3`) taking the `storage_up` call, so the loop
  can be tested without a database, a release, or a broker.
  """

  require Logger

  alias BotArmyLibraryRuntime.Ecto.MigrationRunner

  @app :bot_army_terrain
  @attempts 3
  @retry_wait_ms 4_000

  def create(opts \\ []) do
    load_app()

    for repo <- repos() do
      up = fn config -> repo.__adapter__().storage_up(config) end

      # One connection is all a create needs. Asking for the runtime pool's fifteen buys
      # nothing and lengthens the queue the attempt is waiting in.
      config = Keyword.put(repo.config(), :pool_size, 1)

      create_with(up, config, Keyword.put(opts, :label, inspect(repo)))
    end
  end

  @doc """
  Create every repo's database, retrying a refusal up to `:attempts` times.

  `up` is the `storage_up/1` call, `config` the repo's connection config. Both are passed
  in rather than reached for, which is the whole seam: a test hands over a function that
  fails twice and succeeds on the third call, and asserts on the call count.
  """
  def create_with(up, config, opts \\ []) do
    attempts = Keyword.get(opts, :attempts, @attempts)
    wait = Keyword.get(opts, :retry_wait_ms, @retry_wait_ms)
    label = Keyword.get(opts, :label, "the database")

    attempt(up, config, attempts, wait, label, 1)
  end

  def migrate do
    MigrationRunner.run(
      repo_module: BotArmyTerrain.Repo,
      app_module: @app
    )
  end

  def migrate_graph do
    load_app()
    BotArmyTerrain.GraphMigrator.run()
  end

  defp attempt(up, config, attempts, wait, label, n) do
    case up.(config) do
      :ok ->
        :ok

      {:error, :already_up} ->
        :ok

      {:error, term} when n < attempts ->
        Logger.warning(
          "create attempt #{n}/#{attempts} was refused (#{inspect(term)}); retrying in #{wait} ms"
        )

        Process.sleep(wait)
        attempt(up, config, attempts, wait, label, n + 1)

      {:error, term} ->
        raise "Could not create database for #{label}: #{inspect(term)}"
    end
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    Application.load(@app)
  end
end
