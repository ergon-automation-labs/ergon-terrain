defmodule BotArmyTerrain.Repo.Migrations.BackfillMissingLessonChunks do
  @moduledoc """
  Give every lesson the chunk it says it teaches from.

  `LessonDirectoryImporter` — the YAML door, `terrain.tracks.import` — derived a chunk id
  from the lesson's file path, stored the lesson with that id, and never inserted the
  chunk. Six rows landed that way on 2026-06-24 (track "agent operable outreach"): the
  lessons read fine and pointed at nothing, so every read that joins lesson to chunk came
  back empty. The importer writes the chunk now; this is the debt it left behind.

  The lesson row already holds the text the chunk should have (`explanation` is the YAML's
  `content` verbatim) and the id the chunk must carry, so nothing has to be re-read from
  disk — and the original path is unknowable now anyway: the id is a hash of a path that was
  used once, on one host, at one moment.

  `source_path` is set to `lesson-backfill://<lesson id>` rather than a guess at the old file:
  a path that is nearly right is worse than one that admits where it came from. Re-running is
  a no-op — the insert is keyed on the id and skips rows that exist.
  """

  use Ecto.Migration

  def up do
    execute("""
    INSERT INTO terrain.content_chunks
      (id, tenant_id, track_id, source_type, source_path, content, content_hash, metadata,
       inserted_at, updated_at)
    SELECT
      l.id,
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

  # The chunks this wrote are indistinguishable from imported ones once they exist, and a
  # rollback that deleted every `lesson-backfill://` chunk would take the source out from
  # under lessons that are still pointed at it. Leaving them is the safe direction: a chunk
  # with no lesson is harmless, a lesson with no chunk is the defect being repaired.
  def down do
    :ok
  end
end
