defmodule BotArmyTerrain.Ingestion.ExerciseCardsTest do
  use ExUnit.Case, async: true

  alias BotArmyTerrain.Ingestion.{ExerciseCards, MarkdownLessonParser}

  @track_id "6f1c0a2e-1c1f-4f3e-9f0a-0d0c0b0a0908"
  @chunk_id "8bf91624-5b5c-5a1c-7a79-58ca6f0da591"

  @lesson """
  ---
  subject: agents
  lesson: 1
  title: The loop in forty lines
  minutes: 7
  ---

  ## What ends the loop

  The model has just produced text and no tool call. What stopped the loop?

  <!-- exercise: predict
  options:
    The model decided the task was finished
    The response contained no tool call, and that is the only normal exit
  answer: The response contained no tool call, and that is the only normal exit
  why: the budget is the guard, not the exit.
  hint: the loop cannot read the model's mind, only its reply.
  -->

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

  defp cards do
    {:ok, lesson} = MarkdownLessonParser.parse(@lesson, "agents/0001-the-loop.md")
    ExerciseCards.for_lesson(lesson, @track_id, @chunk_id)
  end

  test "one card per answered exercise, pointed at the lesson it came from" do
    assert [predict, spot] = cards()

    assert predict.track_id == @track_id
    assert predict.chunk_id == @chunk_id
    assert predict.card_type == "basic"
    assert predict.generation_model == "markdown_import"
    assert predict.front =~ "What ends the loop"
    assert spot.front =~ "Which line is the guard"
  end

  test "the front is the heading and the ask, because a card is read out of its slide" do
    [predict | _] = cards()

    assert predict.front ==
             "What ends the loop — The model has just produced text and no tool call. What stopped the loop?"
  end

  test "the back is the answer and the lesson's why, and never the hint" do
    [predict | _] = cards()

    assert predict.back =~ "The response contained no tool call, and that is the only normal exit"
    assert predict.back =~ "the budget is the guard, not the exit."
    # The hint points at the front; on the back it would hand over the answer.
    refute predict.back =~ "cannot read the model's mind"
  end

  test "a spot answer names the line instead of saying 1" do
    [_, spot] = cards()

    assert spot.back =~ "1. \"def run(_task, _ctx, steps) when steps >= @max_steps"
    refute spot.back =~ ~r/\A1\n/
  end

  test "a spot front carries the numbered code, because the code is what is spotted" do
    [_, spot] = cards()

    assert spot.front =~ "1. \"def run(_task, _ctx, steps) when steps >= @max_steps"
    assert spot.front =~ "2. \"result = Tools.call(name, args)\""
    refute spot.back =~ "result = Tools.call(name, args)"
  end

  test "two spot exercises over one heading are two cards, not one" do
    # The corpus has exactly this: the same heading and prose above two different code
    # blocks, both answered with "2". A front that leaves the code out collapses them.
    content = """
    ---
    subject: coding
    lesson: 4
    title: The edge case pass
    ---

    ## Try it: find the line that cannot survive the empty list

    Order is also the fifth edge.

    <!-- exercise: spot
    code:
      total / length(list)
      Enum.sum(list) / length(list)
    answer: 2
    -->

    <!-- exercise: spot
    code:
      [first | rest]
      hd(list)
    answer: 2
    -->
    """

    {:ok, lesson} = MarkdownLessonParser.parse(content, "coding/0004-the-edge-case-pass.md")
    cards = ExerciseCards.for_lesson(lesson, @track_id, @chunk_id)

    assert length(cards) == 2
    assert Enum.uniq_by(cards, & &1.front) == cards
    assert Enum.at(cards, 1).front =~ "hd(list)"
  end

  test "the options go on the back, because rejecting the wrong one is half the recall" do
    [predict | _] = cards()

    assert predict.back =~ "- The model decided the task was finished"

    assert predict.back =~
             "- The response contained no tool call, and that is the only normal exit"
  end

  test "the same lesson twice yields the same cards, so a re-import cannot duplicate a deck" do
    assert Enum.map(cards(), & &1.front) == Enum.map(cards(), & &1.front)
    assert length(Enum.uniq_by(cards(), & &1.front)) == 2
  end

  test "a lesson that only explains raises nothing" do
    plain = """
    ---
    subject: basics
    lesson: 1
    title: Find anything
    ---

    ## Look before you leap

    Read the file.
    """

    {:ok, lesson} = MarkdownLessonParser.parse(plain, "basics/0001-find-anything.md")

    assert ExerciseCards.for_lesson(lesson, @track_id, @chunk_id) == []
  end

  test "a front too long to be a question is cut on a word, not mid-word" do
    long = String.duplicate("a question that keeps going ", 40)

    content = """
    ---
    subject: basics
    lesson: 1
    title: Long
    ---

    ## Heading

    #{long}

    <!-- exercise: predict
    answer: Because.
    -->
    """

    {:ok, lesson} = MarkdownLessonParser.parse(content, "basics/0001-long.md")
    [card] = ExerciseCards.for_lesson(lesson, @track_id, @chunk_id)

    assert String.ends_with?(card.front, "…")
    assert byte_size(card.front) <= 302
    refute card.front =~ ~r/going…\\z/
  end
end
