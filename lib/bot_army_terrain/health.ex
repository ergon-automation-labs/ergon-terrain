defmodule BotArmyTerrain.Health do
  @moduledoc """
  Deep health checks for the Terrain bot.

  Used by BotArmyLibraryRuntime.Health.Responder to prevent "hollow" healthy
  signals when the bot is alive but fundamentally broken.
  """
  require Logger

  @doc """
  Performs deep health checks.
  Returns :ok, {:degraded, reason}, or :unhealthy.
  """
  def check do
    with :ok <- check_migrations(),
         :ok <- check_system_state() do
      :ok
    else
      {:degraded, reason} -> {:degraded, reason}
      :unhealthy -> :unhealthy
      error -> error
    end
  end

  defp check_migrations do
    try do
      # `Ecto.Migrator.migrations/1` answers `[{:up | :down, version, name}]` and reads the
      # applied versions itself: `:down` is a migration on disk that has not run. Asking a
      # second time with `SELECT version FROM schema_migrations` was redundant and wrong —
      # that query returns one column per row (`[[version]]`), so `fn {v, _} -> v end` matched
      # nothing and raised, and the raise reached every health probe as `:unhealthy`. Measured
      # on mini 2027-01-01: `bot.terrain.health` said `custom: unhealthy` while the bot served
      # `terrain.tracks.list` and `terrain.cards.due` from a database whose check said `ok`.
      #
      # `bot_army_gtd` fixed this same defect on 2026-12-17; this module was written from the
      # same copy and carried the same clause.
      case pending_migrations(Ecto.Migrator.migrations(BotArmyTerrain.Repo)) do
        0 ->
          :ok

        pending ->
          Logger.warning("[Health] Terrain has pending migrations: #{pending}")
          {:degraded, "pending migrations: #{pending}"}
      end
    rescue
      e ->
        Logger.error("[Health] Migration check raised: #{inspect(e)}")
        :unhealthy
    end
  end

  @doc """
  How many migrations `Ecto.Migrator.migrations/1` reports as not yet run.

  Takes its `[{:up | :down, version, name}]` unchanged and counts the `:down` ones. Public
  only so a test can hold the shape without a database: the previous version compared a list
  of version integers against these 3-tuples, which is how it came to raise on every probe.
  """
  def pending_migrations(migrations) do
    Enum.count(migrations, fn
      {:down, _version, _name} -> true
      _ -> false
    end)
  end

  defp check_system_state do
    # Placeholder for other deep checks (e.g. checking if essential caches are primed)
    :ok
  end
end
