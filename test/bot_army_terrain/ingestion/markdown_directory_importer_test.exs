defmodule BotArmyTerrain.Ingestion.MarkdownDirectoryImporterTest do
  use ExUnit.Case, async: true

  alias BotArmyTerrain.Ingestion.MarkdownDirectoryImporter

  # Two subjects is enough: the interesting decisions are "which files are lessons",
  # "which folder is a track", and "what order", and all three show up with two.
  defp write(root, relative, content) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  describe "plan/1" do
    @tag :tmp_dir
    test "a folder per subject, a lesson per markdown file", %{tmp_dir: root} do
      write(root, "basics/0002-the-five-git-moves.md", """
      ---
      subject: basics
      lesson: 2
      title: The five git moves
      minutes: 7
      ---

      Body two.
      """)

      write(root, "basics/0001-find-anything.md", """
      ---
      subject: basics
      lesson: 1
      title: Find anything in a repo
      minutes: 8
      ---

      Body one.
      """)

      write(root, "positioning/0000-the-autonomy-scale.md", """
      ---
      subject: positioning
      lesson: 0
      title: The autonomy scale
      minutes: 10
      ---

      Body zero.
      """)

      assert {:ok, plan} = MarkdownDirectoryImporter.plan(root)

      assert Enum.map(plan, & &1.title) == [
               "Find anything in a repo",
               "The five git moves",
               "The autonomy scale"
             ]

      assert Enum.map(plan, & &1.track) == ["Basics", "Basics", "Positioning"]

      # The path a lesson reports is PARA-relative, so provenance survives a node move.
      assert Enum.map(plan, & &1.source_path) == [
               "basics/0001-find-anything.md",
               "basics/0002-the-five-git-moves.md",
               "positioning/0000-the-autonomy-scale.md"
             ]
    end

    @tag :tmp_dir
    test "files that are not lessons are left out, not imported as lessons", %{tmp_dir: root} do
      write(root, "README.md", "# Terrain lessons\n\nHow the whole set works.\n")
      write(root, "SESSION.md", "# Session manual\n")
      write(root, "basics/README.md", "# Basics\n\nWhat this folder is about.\n")
      write(root, "basics/npcs.yaml", "npc_players: []\n")

      write(
        root,
        "basics/0001-real-lesson.md",
        "---\nsubject: basics\nlesson: 1\ntitle: Real\n---\n\nBody\n"
      )

      assert {:ok, plan} = MarkdownDirectoryImporter.plan(root)
      assert Enum.map(plan, & &1.title) == ["Real"]
    end

    @tag :tmp_dir
    test "a lesson with no number sorts last in its track, not first", %{tmp_dir: root} do
      write(root, "life/0001-first.md", "---\nsubject: life\nlesson: 1\ntitle: First\n---\n\nB\n")

      write(
        root,
        "life/notes-on-something.md",
        "---\nsubject: life\ntitle: Unnumbered\n---\n\nB\n"
      )

      assert {:ok, plan} = MarkdownDirectoryImporter.plan(root)
      assert Enum.map(plan, & &1.title) == ["First", "Unnumbered"]
    end

    @tag :tmp_dir
    test "an empty directory plans zero lessons instead of failing", %{tmp_dir: root} do
      assert {:ok, []} = MarkdownDirectoryImporter.plan(root)
    end

    test "a directory that is not there is an error, not an empty import" do
      assert {:error, :enoent} = MarkdownDirectoryImporter.plan("/nonexistent/terrain_lessons")
    end
  end
end
