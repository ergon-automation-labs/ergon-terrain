defmodule BotArmyTerrain.Ingestion.LessonDirectoryImporterTest do
  @moduledoc """
  The YAML door writes the chunk, not just the lesson.

  `LessonDirectoryImporter` derives a lesson's `chunk_id` from its file path and used to store
  the lesson with that id while never inserting the chunk. Six rows from 2026-06-24 in the track
  "agent operable outreach" point at nothing, and every read that joins lesson to chunk answers
  empty for them. Nothing in the database can catch it: `lessons.chunk_id` is NOT NULL and
  carries no foreign key, so the pointer is only as good as the writer is honest.

  The writes are injected (`:put_chunk`, `:store_lesson`, `:queue_embedding`) because the test
  suite runs without a database — and because "the chunk was written *before* the lesson" is a
  fact about the order of two calls, not about what ends up in a table.
  """
  use ExUnit.Case, async: true

  alias BotArmyTerrain.Ingestion.LessonDirectoryImporter

  @path "/opt/bot_army/salt/common/files/terrain_lessons/agent_operable_outreach/06_call_structure.yaml"

  @yaml %{
    "title" => "The 20-Minute Call",
    "difficulty" => "intermediate",
    "content" => "Minute-by-minute. 20 min is brutally tight; every minute is allocated.",
    "quiz_questions" => [
      %{
        "question" => "First 3 minutes — what's the job?",
        "options" => ["Discovery", "Demo"],
        "correct_index" => 0
      }
    ]
  }

  defp track, do: %{id: "11111111-1111-1111-1111-111111111111", name: "agent operable outreach"}

  # Records what was written, in the order it was written, so "chunk first" is observable.
  defp writes(opts \\ []) do
    parent = self()

    chunk = Keyword.get(opts, :chunk, fn attrs -> {:ok, Map.put(attrs, :embedded_at, nil)} end)

    lesson = Keyword.get(opts, :lesson, fn attrs -> {:ok, attrs} end)

    put_chunk = fn attrs ->
      send(parent, {:wrote_chunk, attrs})
      chunk.(attrs)
    end

    store_lesson = fn attrs ->
      send(parent, {:wrote_lesson, attrs})
      lesson.(attrs)
    end

    [put_chunk: put_chunk, store_lesson: store_lesson, queue_embedding: fn _, _ -> :ok end]
  end

  test "the chunk is written before the lesson that points at it" do
    assert :ok = LessonDirectoryImporter.write_lesson(track(), @path, @yaml, writes())

    assert_received {:wrote_chunk, chunk}
    assert_received {:wrote_lesson, lesson}

    assert lesson.chunk_id == chunk.id
    assert chunk.id == LessonDirectoryImporter.generate_chunk_id(@path)
  end

  test "the chunk carries the lesson's own text, under the id the lesson uses" do
    assert :ok = LessonDirectoryImporter.write_lesson(track(), @path, @yaml, writes())

    assert_received {:wrote_chunk, chunk}

    assert chunk.track_id == track().id
    assert chunk.source_type == "yaml"
    assert chunk.source_path == @path
    assert chunk.content == @yaml["content"]
    assert chunk.content_hash == "sha256:" <> sha(@yaml["content"])
    assert chunk.metadata["imported_from"] == "terrain_lessons/yaml"
    assert chunk.metadata["title"] == "The 20-Minute Call"
  end

  test "a chunk that cannot be written means no lesson is written" do
    parent = self()

    opts =
      writes(
        chunk: fn _ -> {:error, :chunk_store_down} end,
        lesson: fn attrs ->
          send(parent, :lesson_written)
          {:ok, attrs}
        end
      )

    assert {:error, :chunk_store_down} =
             LessonDirectoryImporter.write_lesson(track(), @path, @yaml, opts)

    refute_received :lesson_written
  end

  test "a chunk that needs an embedding is queued once; one that has its vector is not" do
    parent = self()

    queue = fn tenant_id, chunk_id -> send(parent, {:queued, tenant_id, chunk_id}) end

    fresh = Keyword.put(writes(), :queue_embedding, queue)
    assert :ok = LessonDirectoryImporter.write_lesson(track(), @path, @yaml, fresh)
    assert_received {:queued, _tenant, _chunk_id}

    embedded =
      Keyword.put(
        writes(
          chunk: fn attrs -> {:ok, Map.merge(attrs, %{embedded_at: ~U[2026-12-12 00:00:00Z]})} end
        ),
        :queue_embedding,
        queue
      )

    assert :ok = LessonDirectoryImporter.write_lesson(track(), @path, @yaml, embedded)
    refute_received {:queued, _, _}
  end

  test "a lesson and its chunk cannot disagree about the id, because one function makes it" do
    assert LessonDirectoryImporter.generate_chunk_id(@path) ==
             LessonDirectoryImporter.chunk_attrs(
               track(),
               LessonDirectoryImporter.generate_chunk_id(@path),
               @path,
               @yaml["content"],
               @yaml
             ).id
  end

  defp sha(content), do: Base.encode16(:crypto.hash(:sha256, content), case: :lower)
end
