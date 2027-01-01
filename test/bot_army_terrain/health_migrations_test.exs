defmodule BotArmyTerrain.HealthMigrationsTest do
  @moduledoc """
  The deep health check must not report a sick database it cannot actually see.

  On mini 2027-01-01, `bot.terrain.health` answered `"database":"ok","custom":"unhealthy"` while
  the bot happily served `terrain.tracks.list` and `terrain.cards.due`. The bot was fine; the
  check was wrong, and it had been wrong since it was written.

  It asked the database twice. `Ecto.Migrator.migrations/1` answers `[{:up | :down, version,
  name}]` and already knows what has run. The second question, `SELECT version FROM
  schema_migrations`, comes back one column per row and was read with `fn {v, _} -> v end`, a
  clause no row matches: `FunctionClauseError`, rescued into `:unhealthy`, on every probe. The
  subtraction underneath compared those 3-tuples against the integers it meant to compare, so
  even without the raise it would have called every migration pending.

  `bot_army_gtd` fixed the identical defect on 2026-12-17 — same clause, same copy. This holds
  the shape so a third copy does not land.
  """
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyTerrain.Health

  describe "pending_migrations/1" do
    test "counts the migrations that have not run" do
      statuses = [
        {:up, 20_260_101_000_000, "create tracks"},
        {:up, 20_260_102_000_000, "add cards"},
        {:down, 20_260_103_000_000, "add review log"}
      ]

      assert Health.pending_migrations(statuses) == 1
    end

    test "is zero when everything on disk has run" do
      assert Health.pending_migrations([{:up, 1, "one"}, {:up, 2, "two"}]) == 0
    end

    test "is zero for an empty migration set" do
      # A release that ships no `priv/repo/migrations` must not look degraded.
      assert Health.pending_migrations([]) == 0
    end

    test "ignores whatever is not a migration 3-tuple" do
      # `[[1], [2]]` is one-element rows — the shape `SELECT version FROM schema_migrations`
      # returns, and the shape the old code tried to read as pairs. Nothing that is not
      # `{:up | :down, version, name}` is counted, and nothing raises.
      assert Health.pending_migrations([[1], [2]]) == 0
      assert Health.pending_migrations([{1, "pair"}, {2, "not a status"}]) == 0
    end
  end
end
