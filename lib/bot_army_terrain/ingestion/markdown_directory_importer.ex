defmodule BotArmyTerrain.Ingestion.MarkdownDirectoryImporter do
  @moduledoc """
  Imports a `projects/terrain_lessons`-shaped directory into tracks, chunks and lessons.

  The existing `LessonDirectoryImporter` reads YAML: one folder per track, one
  `.yaml` per lesson with `title`, `content`, `quiz_question`. PARA's lessons are
  markdown, so pointing Salt's importer at them would have found zero lessons and
  reported success — the same shape of lie as `Migrations already up`.

  This importer keeps three things apart on purpose:

    * `plan/1` walks the directory and decides what each file is. Pure: filesystem
      and strings, no database, no clock, so it is testable without a Postgres.
    * `import/1` writes the plan: a track per subject, one content chunk per lesson
      and one lesson pointed at that chunk.
    * the chunk id is derived from the lesson's PARA path, so re-importing an edited
      file updates the same two rows instead of growing a second copy.

  What it deliberately does not do: generate cards. A lesson arriving is not a card
  being scheduled, and the SRS state belongs to review, not to import.
  """

  require Logger

  alias BotArmyTerrain.{ChunkStore, LessonStore, TrackStore}
  alias BotArmyTerrain.Ingestion.MarkdownLessonParser

  @doc """
  Walk `base_path` and return the lessons it holds, in track order.

  Each subject folder is one track. Files directly under `base_path` are not lessons
  (`README.md`, `SESSION.md`, `PINNED.md` are documents about the whole set), and a
  README inside a subject folder is a document about that folder.
  """
  def plan(base_path) do
    case File.ls(base_path) do
      {:error, reason} ->
        {:error, reason}

      {:ok, entries} ->
        lessons =
          entries
          |> Enum.sort()
          |> Enum.filter(&File.dir?(Path.join(base_path, &1)))
          |> Enum.flat_map(&plan_track(base_path, &1))
          |> sort_plan()

        {:ok, lessons}
    end
  end

  defp plan_track(base_path, subject_dir) do
    dir = Path.join(base_path, subject_dir)

    case File.ls(dir) do
      {:error, reason} ->
        Logger.warning("Markdown import: cannot list #{dir}: #{inspect(reason)}")
        []

      {:ok, files} ->
        files
        |> Enum.sort()
        |> Enum.filter(&String.ends_with?(&1, ".md"))
        |> Enum.map(&Path.join(subject_dir, &1))
        |> Enum.flat_map(fn relative ->
          parse_one(Path.join(base_path, relative), relative)
        end)
    end
  end

  defp parse_one(full_path, relative) do
    case File.read(full_path) do
      {:ok, content} ->
        parse_content(content, relative)

      {:error, reason} ->
        Logger.warning("Markdown import: skipping #{relative}: #{inspect(reason)}")
        []
    end
  end

  defp parse_content(content, relative) do
    case MarkdownLessonParser.parse(content, relative) do
      {:ok, lesson} ->
        [lesson]

      {:error, :not_a_lesson} ->
        []

      {:error, reason} ->
        Logger.warning("Markdown import: skipping #{relative}: #{inspect(reason)}")
        []
    end
  end

  # Track name first so the tracks keep the order the page lists them in, then the
  # lesson's own number. A lesson with no number sorts last within its track rather
  # than jumping to the front, which is where `nil < 1` would put it.
  defp sort_plan(lessons) do
    Enum.sort_by(lessons, fn lesson ->
      {lesson.track, lesson.order || 1_000_000, lesson.source_path}
    end)
  end

  @doc """
  Import everything `plan/1` found under `base_path`.

  Returns `{:ok, %{tracks: n, lessons: n}}`. Re-running it is safe: same file, same
  ids, it updates in place.
  """
  def import(base_path) do
    with {:ok, plan} <- plan(base_path) do
      {:ok, write(plan)}
    end
  end

  @doc "Import one file, by full path and PARA-relative path."
  def import_file(full_path, relative_path) do
    with {:ok, lesson} <- MarkdownLessonParser.parse_file(full_path) do
      write([
        %{
          lesson
          | source_path: relative_path,
            id: MarkdownLessonParser.id_from_path(relative_path)
        }
      ])
    end
  end

  defp write(lessons) do
    tenant_id = BotArmyLibraryCore.Tenant.default_tenant_id()

    results = Enum.map(lessons, &import_one(&1, tenant_id))
    imported = for {:ok, track} <- results, do: track
    tracks = Enum.uniq_by(imported, & &1.id)

    # The number under a track's name has to agree with the rows behind it.
    Enum.each(tracks, &TrackStore.update_chunk_count_from_store(&1.id))

    %{tracks: length(tracks), lessons: length(imported)}
  end

  defp import_one(lesson, tenant_id) do
    with {:ok, track} <- TrackStore.get_or_create_track_by_name(lesson.track),
         {:ok, chunk} <- put_chunk(lesson, track),
         {:ok, _lesson} <- put_lesson(lesson, track, chunk, tenant_id) do
      {:ok, track}
    else
      {:error, reason} ->
        Logger.warning("Markdown import: failed on #{lesson.source_path}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # A lesson's chunk is keyed by its own id, not by content hash: the lesson row
  # points at this chunk, and an edit has to land on the row that pointer names.
  # `ChunkStore.put_chunk/1` owns that decision, including clearing a stale embedding.
  #
  # The chunk holds the file as written, frontmatter and heading included. A reader of
  # a lesson needs the deck's own `---` and its `<!-- duration -->` markers, and the
  # page that used to read these files over `para.fs.read` must not have to be taught a
  # second, lossier dialect.
  defp put_chunk(lesson, track) do
    # A chunk that already carries an embedding is not queued again; one that is new,
    # or whose text moved, has an embedding that no longer describes it.
    with {:ok, chunk} <-
           ChunkStore.put_chunk(%{
             id: lesson.id,
             tenant_id: BotArmyLibraryCore.Tenant.default_tenant_id(),
             track_id: track.id,
             source_type: "markdown",
             source_path: lesson.source_path,
             content: lesson.raw,
             content_hash:
               "sha256:" <> Base.encode16(:crypto.hash(:sha256, lesson.raw), case: :lower),
             metadata: metadata(lesson)
           }) do
      if is_nil(chunk.embedded_at) do
        BotArmyTerrain.EmbedWorker.queue_chunk(
          BotArmyLibraryCore.Tenant.default_tenant_id(),
          chunk.id
        )
      end

      {:ok, chunk}
    end
  end

  defp put_lesson(lesson, track, chunk, tenant_id) do
    LessonStore.store_lesson(tenant_id, %{
      track_id: track.id,
      chunk_id: chunk.id,
      title: lesson.title,
      explanation: lesson.body,
      difficulty: 2,
      generated_at: DateTime.utc_now(:microsecond)
    })
  end

  defp metadata(lesson) do
    %{
      "subject" =>
        lesson.frontmatter["subject"] ||
          lesson.source_path |> Path.dirname() |> Path.basename(),
      "order" => lesson.order,
      "minutes" => lesson.minutes,
      "title" => lesson.title,
      "language" => lesson.frontmatter["language"],
      "manual" => lesson.frontmatter["manual"],
      "imported_from" => "projects/terrain_lessons"
    }
  end
end
