defmodule BotArmyTerrain.Ingestion.MarkdownLessonParserTest do
  use ExUnit.Case, async: true

  alias BotArmyTerrain.Ingestion.MarkdownLessonParser

  @path "projects/terrain_lessons/basics/0002-the-five-git-moves.md"

  @frontmatter """
  ---
  subject: basics
  lesson: 2
  title: The five git moves
  minutes: 7
  ---

  # The five git moves

  **Read the change before you commit it**
  """

  describe "frontmatter" do
    test "carries the four fields the lessons actually use" do
      assert {:ok, lesson} = MarkdownLessonParser.parse(@frontmatter, @path)
      assert lesson.title == "The five git moves"
      assert lesson.order == 2
      assert lesson.minutes == 7
      assert lesson.track == "Basics"
      assert lesson.source_path == @path
    end

    test "keeps the rare fields instead of dropping them" do
      content = """
      ---
      subject: python
      lesson: 3
      title: Comprehensions
      minutes: 9
      language: python
      manual: true
      ---

      Body.
      """

      assert {:ok, lesson} =
               MarkdownLessonParser.parse(
                 content,
                 "projects/terrain_lessons/python/0003-comprehensions.md"
               )

      assert lesson.frontmatter["language"] == "python"
      assert lesson.frontmatter["manual"] == true
    end

    test "the body is what the page renders: frontmatter gone, text kept" do
      assert {:ok, lesson} = MarkdownLessonParser.parse(@frontmatter, @path)
      refute lesson.body =~ "subject: basics"
      assert lesson.body =~ "**Read the change before you commit it**"
    end

    test "a file with no frontmatter is still a lesson" do
      # Two of the 105 files on mini look like this, and one of them is a real lesson.
      content = "# Ask 0001 · send the ask\n\n**Why this file exists.** Act 4 ends its rep.\n"

      assert {:ok, lesson} =
               MarkdownLessonParser.parse(
                 content,
                 "projects/terrain_lessons/asks/0001-send-the-ask.md"
               )

      assert lesson.title == "Ask 0001 · send the ask"
      assert lesson.order == 1
      assert lesson.minutes == nil
      assert lesson.track == "Asks"
      # The heading became the title, so it is not repeated at the top of the body.
      refute lesson.body =~ "# Ask 0001"
      assert lesson.body =~ "Why this file exists"
    end

    test "frontmatter that does not parse costs the header, not the lesson" do
      content = """
      ---
      subject: basics
      title: [unclosed
      ---

      Body that still counts.
      """

      assert {:ok, lesson} = MarkdownLessonParser.parse(content, @path)
      assert lesson.body =~ "Body that still counts"
      assert lesson.order == 2
    end
  end

  describe "ordering" do
    test "`lesson:` wins over the filename" do
      content = "---\nsubject: basics\nlesson: 9\ntitle: Later\n---\n\nBody\n"

      assert {:ok, lesson} =
               MarkdownLessonParser.parse(content, "projects/terrain_lessons/basics/0002-x.md")

      assert lesson.order == 9
    end

    test "without `lesson:`, the filename prefix orders it" do
      # 10 of the 103 frontmatter blocks have no lesson number.
      content = "---\nsubject: basics\ntitle: No number\n---\n\nBody\n"

      assert {:ok, lesson} =
               MarkdownLessonParser.parse(
                 content,
                 "projects/terrain_lessons/basics/0007-no-number.md"
               )

      assert lesson.order == 7
    end

    test "a zero-padded number is the number" do
      content =
        "---\nsubject: positioning\nlesson: 0000\ntitle: The autonomy scale\n---\n\nBody\n"

      assert {:ok, lesson} =
               MarkdownLessonParser.parse(
                 content,
                 "projects/terrain_lessons/positioning/0000-the-autonomy-scale.md"
               )

      assert lesson.order == 0
    end
  end

  describe "what is not a lesson" do
    test "a README in a subject folder is a document about the folder" do
      assert {:error, :not_a_lesson} =
               MarkdownLessonParser.parse("# Diary\n", "projects/terrain_lessons/diary/README.md")
    end

    test "a non-markdown file is refused" do
      assert {:error, :not_markdown} =
               MarkdownLessonParser.parse("x", "projects/terrain_lessons/basics/npcs.yaml")
    end
  end

  describe "identity" do
    test "the same path always yields the same id, so a re-import updates" do
      assert MarkdownLessonParser.id_from_path(@path) == MarkdownLessonParser.id_from_path(@path)
    end

    test "different paths yield different ids" do
      refute MarkdownLessonParser.id_from_path(@path) ==
               MarkdownLessonParser.id_from_path("projects/terrain_lessons/basics/0003-other.md")
    end

    test "the id is a UUID, because it lands in a binary_id column" do
      assert MarkdownLessonParser.id_from_path(@path) =~
               ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
    end
  end

  describe "exercises" do
    # The corpus has three kinds (measured 2026-12-12: predict 43, spot 42, choice 49
    # across 104 lessons) and they differ only in how the answer is spelled. What the
    # parser owes the deck is the question, the answer and the slide they belong to.
    @lesson """
    ---
    subject: agents
    lesson: 1
    title: The loop in forty lines
    minutes: 7
    ---

    ---

    <!-- duration: 90 -->
    ## What ends the loop

    The model has just produced text and no tool call. What stopped the loop?

    <!-- exercise: predict
    options:
      The model decided the task was finished
      The response contained no tool call, and that is the only normal exit
    answer: The response contained no tool call, and that is the only normal exit
    why: "the model decided it was finished" is a story about intent that the code cannot see.
    hint: the loop cannot read the model's mind, only its reply.
    -->

    ---

    <!-- duration: 90 -->
    ## Which line is the guard

    Four lines from the loop above. Which one exists only to stop a runaway?

    <!-- exercise: spot
    code:
      "def run(_task, _ctx, steps) when steps >= @max_steps, do: {:error, :budget}"
      "result = Tools.call(name, args)"
    answer: 1
    why: the first clause is the only line that ends the loop without an answer.
    -->
    """

    test "an exercise carries the slide's question, the prose ask, and its answer" do
      assert {:ok, lesson} = MarkdownLessonParser.parse(@lesson, @path)
      assert [predict, spot] = lesson.exercises

      assert predict.kind == "predict"
      assert predict.question == "What ends the loop"

      assert predict.prompt ==
               "The model has just produced text and no tool call. What stopped the loop?"

      assert predict.answer ==
               "The response contained no tool call, and that is the only normal exit"

      assert length(predict.options) == 2

      # Quotes *inside* a sentence are the author's punctuation, not a wrapper.
      assert predict.why =~ ~r/\A"the model decided it was finished" is a story/

      assert spot.kind == "spot"
      assert spot.answer == "1"
      assert length(spot.code) == 2
    end

    test "a lesson that only explains has no exercises" do
      assert {:ok, lesson} = MarkdownLessonParser.parse(@frontmatter, @path)
      assert lesson.exercises == []
    end

    test "an exercise with no answer is not a card and not an exercise" do
      content = String.replace(@lesson, "answer: 1\n", "")

      assert {:ok, lesson} = MarkdownLessonParser.parse(content, @path)
      assert Enum.map(lesson.exercises, & &1.kind) == ["predict"]
    end
  end

  describe "track names" do
    test "match how /learn already spells a subject" do
      # GlobalSurface.Learn: subject |> String.replace(["-", "_"], " ") |> String.capitalize()
      assert MarkdownLessonParser.humanize_subject("basics") == "Basics"
      assert MarkdownLessonParser.humanize_subject("job-search") == "Job search"
      assert MarkdownLessonParser.humanize_subject("tdd") == "Tdd"
    end
  end
end
