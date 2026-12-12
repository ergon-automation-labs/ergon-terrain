defmodule BotArmyTerrain.Ingestion.ExerciseCards do
  @moduledoc """
  Turns a lesson's exercises into cards for the deck.

  An imported lesson is readable, but reading is not remembering. The lesson already
  states, in its own words, the question it asks and the answer it wants — the
  `<!-- exercise: ... -->` block — so the deck is raised from that rather than from a
  model's paraphrase of it. A card that says exactly what the lesson says cannot drift
  from the lesson.

  Pure: a lesson in, card attrs out. The caller owns the database, the tenant and the
  decision to write.

  Two shapes, because the corpus has two:

    * `predict` / `choice` — a question with options and a spoken answer. The options go
      on the back beside the answer: knowing the answer is half of it, knowing which of
      the three the lesson rejected is the other half.
    * `spot` — a question about a numbered code block, answered with the number of a
      line. Its code goes on the front: a spot card without the code asks the reader to
      remember the code and the answer at once, which is two cards. The back names the
      line, because "1" alone is not an answer.

  A card's front is what the reader is asked; its back is the answer plus the lesson's
  own `why:`. The `hint:` is left off — it is a nudge towards the front, and putting it
  on the back hands over the answer the reader was meant to reach.
  """

  alias BotArmyTerrain.Ingestion.MarkdownLessonParser

  # The deck shows a front in one line and a back in one card. Long is not wrong, but a
  # front that will not fit is not a question anymore, and a back past this is the whole
  # lesson rather than an answer.
  @front_max 300
  # A spot front carries the code it asks about, and a block of four lines is longer than
  # a sentence. Without it, two exercises over the same heading would look identical —
  # and the corpus has them.
  @spot_front_max 800
  @back_max 1_200

  @doc """
  Card attrs for one lesson, one per exercise that has both a question and an answer.

  `track_id` and `chunk_id` are carried so a card can be traced back to the lesson it
  was raised from — and so `terrain.cards.list` can answer "what does this track ask".
  """
  def for_lesson(%MarkdownLessonParser{} = lesson, track_id, chunk_id) do
    lesson.exercises
    |> Enum.map(&attrs(&1, track_id, chunk_id))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.front)
  end

  defp attrs(exercise, track_id, chunk_id) do
    question = question(exercise)

    with true <- question != "",
         answer when is_binary(answer) and answer != "" <- String.trim(exercise.answer || "") do
      %{
        track_id: track_id,
        chunk_id: chunk_id,
        front: clip(front(exercise, question), front_max(exercise)),
        back: clip(back(exercise, answer), @back_max),
        card_type: "basic",
        generation_model: "markdown_import"
      }
    else
      _ -> nil
    end
  end

  defp front_max(%{kind: "spot"}), do: @spot_front_max
  defp front_max(_exercise), do: @front_max

  # A spot is asked about code, so the code is part of the ask.
  defp front(%{kind: "spot"} = exercise, question) do
    case code(exercise) do
      nil -> question
      block -> question <> "\n\n" <> block
    end
  end

  defp front(_exercise, question), do: question

  # The heading names the slide; the prose under it is the actual ask. When both exist
  # and differ, the heading comes first, because a card out of context still needs to
  # say which rung of the track it came from.
  defp question(exercise) do
    heading = String.trim(exercise.question || "")
    prompt = String.trim(exercise.prompt || "")

    [heading, prompt]
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join(" — ")
    |> String.replace(~r/\s+/u, " ")
  end

  defp back(exercise, answer) do
    answer = if exercise.kind == "spot", do: spotted(exercise, answer), else: answer

    [answer, why(exercise), options(exercise)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  # `answer: 1` means the first line of `code:`, not the number one.
  defp spotted(exercise, answer) do
    with {index, ""} <- Integer.parse(answer),
         line when is_binary(line) <- Enum.at(exercise.code || [], index - 1) do
      "#{index}. #{line}"
    else
      _ -> answer
    end
  end

  defp why(exercise) do
    case String.trim(exercise.why || "") do
      "" -> nil
      why -> why
    end
  end

  defp options(exercise) do
    case Enum.reject(exercise.options || [], &(&1 == "")) do
      [] -> nil
      options -> Enum.map_join(options, "\n", &("- " <> &1))
    end
  end

  defp code(exercise) do
    case Enum.reject(exercise.code || [], &(&1 == "")) do
      [] -> nil
      lines -> Enum.map_join(Enum.with_index(lines, 1), "\n", fn {line, n} -> "#{n}. #{line}" end)
    end
  end

  # Cut on a word boundary: a front that ends mid-word reads as a copy error rather
  # than as a long question.
  defp clip(text, max) when byte_size(text) <= max, do: text

  defp clip(text, max) do
    text
    |> String.slice(0, max)
    |> then(fn cut ->
      case String.split(cut, " ") do
        [_single] -> cut
        words -> words |> Enum.drop(-1) |> Enum.join(" ")
      end
    end)
    |> Kernel.<>("…")
  end
end
