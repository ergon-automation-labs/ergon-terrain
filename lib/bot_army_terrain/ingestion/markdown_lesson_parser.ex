defmodule BotArmyTerrain.Ingestion.MarkdownLessonParser do
  @moduledoc """
  Reads one lesson out of a `projects/terrain_lessons` markdown file.

  That directory is where `/learn` gets its lessons from: a folder per subject and
  `NNNN-slug.md` per lesson, each with a YAML frontmatter block

      ---
      subject: basics
      lesson: 2
      title: The five git moves
      minutes: 7
      ---

  followed by the body the page renders verbatim. Measured on mini 2026-12-11: 105
  lesson files in subject folders, 103 with frontmatter, and the two without are still
  lessons (one has a `# ` heading, one is a README that is not a lesson at all).
  Frontmatter beyond `subject`, `lesson`, `title` and `minutes` is rare — `language`
  on the 11 python lessons, `manual` on 2 — so it is carried through rather than
  dropped.

  Pure on purpose: no database, no network, no clock. Everything that decides what a
  lesson *is* is a question about a string, so it is assertable from a string.
  """

  defstruct [
    :source_path,
    :track,
    :order,
    :title,
    :minutes,
    :body,
    :raw,
    :frontmatter,
    :id
  ]

  @type t :: %__MODULE__{}

  @doc """
  Parse one lesson file's contents.

  `source_path` is the PARA-relative path (`projects/terrain_lessons/basics/0002-the-five-git-moves.md`),
  used for provenance and as the seed of the lesson's stable id — so re-importing the
  same file updates the same rows.

  Returns `{:error, :not_a_lesson}` for a README, which is a document about the folder
  rather than a lesson in it.
  """
  def parse(content, source_path) when is_binary(content) and is_binary(source_path) do
    {frontmatter, body} = split_frontmatter(content)

    with {:ok, basename} <- basename(source_path),
         :ok <- reject(readme?(basename)),
         {:ok, title, body} <- title(frontmatter, basename, body) do
      subject = frontmatter["subject"] || parent_dir(source_path)

      {:ok,
       %__MODULE__{
         source_path: source_path,
         track: humanize_subject(subject),
         order: order(frontmatter, basename),
         title: title,
         minutes: integer(frontmatter["minutes"]),
         body: body |> String.trim_leading("\n") |> String.trim_trailing(),
         raw: content,
         frontmatter: frontmatter,
         id: id_from_path(source_path)
       }}
    end
  end

  @doc "Read and parse a file from disk."
  def parse_file(path) do
    case File.read(path) do
      {:ok, content} -> parse(content, path)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  A subject folder, the way `/learn` already spells it: `job-search` → `Job Search`,
  `fundamentals` → `Fundamentals`.

  The page and the track have to agree on the name, or the same lessons appear under
  two headings and nobody can tell which one is real. `GlobalSurface.Learn` uses
  exactly this expression, which is why this one is spelled the same way.
  """
  def humanize_subject(subject) do
    subject
    |> String.replace(["-", "_"], " ")
    |> String.capitalize()
  end

  @doc """
  A stable UUID for a lesson, derived from its PARA path.

  16 bytes of SHA-256, formatted as a UUID. Deterministic across nodes and across
  imports, so a re-import lands on the same `lessons.chunk_id` and updates instead of
  duplicating.
  """
  def id_from_path(path) do
    <<a::32, b::16, c::16, d::16, e::48>> = binary_part(:crypto.hash(:sha256, path), 0, 16)

    Enum.join(
      [
        hex(<<a::32>>),
        hex(<<b::16>>),
        hex(<<c::16>>),
        hex(<<d::16>>),
        hex(<<e::48>>)
      ],
      "-"
    )
  end

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  # --- frontmatter ------------------------------------------------------------

  @frontmatter ~r/\A---\r?\n(.*?)\r?\n---[ \t]*\r?\n?(.*)\z/s

  defp split_frontmatter(content) do
    case Regex.run(@frontmatter, content) do
      [_, yaml, body] -> {read_yaml(yaml), body}
      nil -> {%{}, content}
    end
  end

  # A frontmatter block that does not parse is treated as no frontmatter rather than
  # as a broken file: the body is still a lesson, and the filename still carries the
  # order. The alternative is dropping a lesson because of one bad line in a header.
  defp read_yaml(yaml) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, map} when is_map(map) -> stringify(map)
      _ -> %{}
    end
  end

  defp stringify(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  # --- the parts ---------------------------------------------------------------

  # 93 of the 103 frontmatter blocks carry `lesson:`. The other ten, and every file
  # without frontmatter, are ordered by the `NNNN-` filename prefix — which is how
  # `/learn` has always ordered them.
  defp order(frontmatter, basename) do
    case integer(frontmatter["lesson"]) do
      nil -> order_from_filename(basename)
      lesson -> lesson
    end
  end

  defp order_from_filename(basename) do
    case Regex.run(~r/\A(\d+)-/, basename) do
      [_, digits] -> String.to_integer(digits)
      nil -> nil
    end
  end

  # `title:` wins. Otherwise the first `# ` heading, which is what the two files
  # without frontmatter have. Read the heading out of the body and drop it, so the
  # explanation does not open by repeating the title the page already shows.
  defp title(frontmatter, basename, body) do
    case Map.get(frontmatter, "title") do
      title when is_binary(title) and title != "" ->
        {:ok, title, body}

      _ ->
        case Regex.run(~r/\A\s*#\s+(.+?)\s*\n/, body) do
          [_, heading] -> {:ok, String.trim(heading), strip_leading_blank(body)}
          nil -> {:ok, humanize_filename(basename), body}
        end
    end
  end

  defp strip_leading_blank(body) do
    body
    |> String.replace(~r/\A\s*#\s+.+?\s*\n/, "", global: false)
    |> String.trim_leading("\n")
  end

  defp humanize_filename(basename) do
    basename
    |> Path.rootname()
    |> String.replace(~r/\A\d+-/, "")
    |> String.replace(["-", "_"], " ")
    |> String.capitalize()
  end

  defp basename(source_path) do
    name = Path.basename(source_path)
    if String.ends_with?(name, ".md"), do: {:ok, name}, else: {:error, :not_markdown}
  end

  defp parent_dir(source_path) do
    source_path |> Path.dirname() |> Path.basename()
  end

  defp readme?(basename), do: String.downcase(basename) == "readme.md"

  defp reject(true), do: {:error, :not_a_lesson}
  defp reject(_), do: :ok

  defp integer(value) when is_integer(value), do: value

  defp integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp integer(_), do: nil
end
