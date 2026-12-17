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
      all_migrations = Ecto.Migrator.migrations(BotArmyTerrain.Repo)
      applied_migrations =
        Ecto.Adapters.SQL.query!(BotArmyTerrain.Repo, "SELECT version FROM schema_migrations", [])
        |> case do
          %{rows: rows} -> Enum.map(rows, fn {v, _} -> v end)
          _ -> []
        end

      pending = all_migrations -- applied_migrations

      case pending do
        [] -> :ok
        _ ->
          Logger.warning("[Health] Terrain has pending migrations: #{length(pending)}")
          {:degraded, "pending migrations: #{length(pending)}"}
      end
    rescue
      e ->
        Logger.error("[Health] Migration check raised: #{inspect(e)}")
        :unhealthy
    end
  end

  defp check_system_state do
    # Placeholder for other deep checks (e.g. checking if essential caches are primed)
    :ok
  end
end
