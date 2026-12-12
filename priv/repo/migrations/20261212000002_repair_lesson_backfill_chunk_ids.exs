defmodule BotArmyTerrain.Repo.Migrations.RepairLessonBackfillChunkIds do
  @moduledoc """
  The backfill wrote the chunk under the lesson's id; a lesson points at its `chunk_id`.

  `20261212000001_backfill_missing_lesson_chunks` selected `l.id` where it needed
  `l.chunk_id`: six chunks exist in `terrain.content_chunks` whose id is the id of the
  lesson that needed one, and the six lessons are exactly as orphaned as they were — 110
  chunks, 110 lessons, 6 still joining to nothing. A repair that produces a row the read
  never asks for is not a repair, and `ON CONFLICT (id) DO NOTHING` made it look clean:
  the insert succeeded, it just succeeded under the wrong key.

  The mistake is legible in hindsight — the two ids sit beside each other in the same
  `INSERT ... SELECT`, and one of them is the pointer while the other is the row. So this
  migration does both halves in one transaction: remove the chunks whose id is a lesson's
  id (they were never anything else), then insert keyed on `l.chunk_id`, which is what the
  lessons actually point at.

  Both statements are guarded by what they match, so this is a no-op on a database where
  the first migration already did the right thing, and re-running it cannot delete a chunk
  a lesson points at: the delete requires `id = l.id`, the insert fills rows where
  `id = l.chunk_id` is missing. `down` leaves the chunks — see the note on the first
  migration: a chunk with no lesson is harmless, a lesson with no chunk is the defect.
  """

  use Ecto.Migration

  def up do
    # The six rows the first pass wrote under the wrong key. `source_path` is what makes
    # this provably the backfill's own output and not an imported chunk that happens to
    # share an id with a lesson.
    execute("""
    DELETE FROM terrain.content_chunks c
    USING terrain.lessons l
    WHERE c.id = l.id
      AND c.source_path = 'lesson-backfill://' || l.id::text
    """)

    execute("""
    INSERT INTO terrain.content_chunks
      (id, tenant_id, track_id, source_type, source_path, content, content_hash, metadata,
       inserted_at, updated_at)
    SELECT
      l.chunk_id,
      l.tenant_id,
      l.track_id,
      'manual',
      'lesson-backfill://' || l.id::text,
      l.explanation,
      'sha256:' || encode(sha256(convert_to(l.explanation, 'UTF8')), 'hex'),
      jsonb_build_object(
        'title', l.title,
        'subject', t.name,
        'imported_from', 'lesson_backfill',
        'repaired_at', now()
      ),
      now(),
      now()
    FROM terrain.lessons l
    LEFT JOIN terrain.tracks t ON t.id = l.track_id
    WHERE NOT EXISTS (
      SELECT 1 FROM terrain.content_chunks c WHERE c.id = l.chunk_id
    )
    ON CONFLICT (id) DO NOTHING
    """)
  end

  def down do
    :ok
  end
end
