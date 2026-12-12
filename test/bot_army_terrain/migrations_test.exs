defmodule BotArmyTerrain.MigrationsTest do
  @moduledoc """
  A backfill that inserts a chunk keys it on the pointer, not on the row.

  `20261212000001_backfill_missing_lesson_chunks` selected `l.id` where it needed
  `l.chunk_id`. The insert succeeded, the count went up, and the six lessons it was written
  for stayed orphaned — the worst shape a repair can fail in, because nothing complains. No
  database can catch it either: `lessons.chunk_id` has no foreign key, so a chunk written
  under the wrong key is a row nobody reads rather than an error.

  So the guard is on the SQL: any migration that inserts into `content_chunks` from
  `terrain.lessons` must select `l.chunk_id` as the id. The first migration is named below
  because it ran that way and a migration is a record of what ran; the repair follows it.
  """

  use ExUnit.Case, async: true

  @migrations "priv/repo/migrations"
  @superseded "20261212000001_backfill_missing_lesson_chunks.exs"

  defp chunk_backfills do
    @migrations
    |> Path.join("*.exs")
    |> Path.wildcard()
    |> Enum.filter(&(File.read!(&1) =~ "INSERT INTO terrain.content_chunks"))
    |> Enum.reject(&(Path.basename(&1) == @superseded))
  end

  test "a lesson backfill selects the chunk it points at, not the lesson" do
    backfills = chunk_backfills()
    assert backfills != [], "expected at least one content_chunks backfill to guard"

    for file <- backfills do
      sql = File.read!(file) |> String.replace(~r/\s+/, " ")

      assert sql =~ ~r/SELECT l\.chunk_id,/, "#{file} does not key the chunk on l.chunk_id"

      refute sql =~ ~r/SELECT l\.id,/,
             "#{file} keys the chunk on the lesson's own id — the lesson points at l.chunk_id"
    end
  end

  test "the backfill only fills a chunk that is actually missing" do
    for file <- chunk_backfills() do
      sql = File.read!(file) |> String.replace(~r/\s+/, " ")

      assert sql =~
               ~r/WHERE NOT EXISTS \( SELECT 1 FROM terrain\.content_chunks c WHERE c\.id = l\.chunk_id \)/,
             "#{file} would rewrite a chunk a lesson already has"

      assert sql =~ "ON CONFLICT (id) DO NOTHING",
             "#{file} is not re-runnable"
    end
  end
end
