defmodule BotArmyTerrain.Ads do
  @moduledoc """
  The story's canon for its interstitials. The catalogue, caps, silence and the event log live
  in spots_bot (scope `"terrain"`); this module only knows what the *story* allows.

  Two slots: the end of a chapter (`story_boundary`) and the first scene of the next
  (`chapter_start`, the recap). A trailer must teach the next chapter's lesson, a sponsor's
  lesson must be at least two chapters old, nothing may leak an answer from the chapter it
  precedes, and `ads_enabled: false` is absolute for commercials. A recap is story, not
  inventory, so it survives both `ads_enabled: false` and the skip silence.
  """

  alias BotArmyTerrain.Story

  @slot "story_boundary"
  @chapter_start_slot "chapter_start"
  @sponsor_min_age 2
  @kinds ~w(trailer sponsor recap correction psa)
  @reuse_kinds ~w(sponsor psa)
  @caps %{"per_day" => 2, "per_topic" => 3, "window_days" => 7}

  @doc "Whether commercials are allowed at all."
  def enabled? do
    Application.get_env(:bot_army_terrain, :ads_enabled, true) != false
  end

  @doc "The event kinds a story interstitial may record."
  def event_kinds, do: ~w(impression skip answer start)

  @doc """
  The `spots.serve` request for the end of `progress.chapter`, or nil when no commercial may air.
  """
  def chapter_end_request(progress, date) do
    if enabled?() do
      chapter_id = progress.chapter
      next = Story.next_chapter(chapter_id)

      %{
        "slot" => @slot,
        "placement_key" => chapter_id,
        "boundary_key" => "chapter_end:" <> chapter_id,
        "date" => Date.to_iso8601(date),
        "kind_topics" => chapter_end_topics(chapter_id, next),
        "forbidden_terms" => forbidden_terms(next),
        "caps" => @caps
      }
    end
  end

  @doc """
  The `spots.serve` request for the recap when she opens `progress.chapter`, or nil.

  Only the chapter's first scene carries a recap, so a reload mid-chapter cannot bring it back.
  """
  def scene_request(progress, date) do
    chapter = Story.chapter(progress.chapter)
    previous = previous_chapter(progress.chapter)

    if chapter && previous && progress.scene_id == chapter["start"] do
      %{
        "slot" => @chapter_start_slot,
        "placement_key" => previous["id"],
        "boundary_key" => "chapter_start:" <> progress.chapter,
        "date" => Date.to_iso8601(date),
        "kind_topics" => %{"recap" => [previous["lesson"]]},
        "forbidden_terms" => forbidden_terms(chapter),
        "respect_silence" => false
      }
    end
  end

  @doc "The reply shape the page has always read: spots' `topic` is the story's `lesson`."
  def to_interstitial(nil), do: nil

  def to_interstitial(%{} = spot) do
    spot
    |> Map.put("lesson", spot["topic"])
    |> Map.drop(["topic", "scope"])
  end

  @doc "Every answer, option label and card back in `chapter` — what a creative must not say."
  def forbidden_terms(nil), do: []

  def forbidden_terms(chapter) do
    chapter
    |> Map.get("scenes", %{})
    |> Map.values()
    |> Enum.flat_map(fn scene ->
      choice = scene["choice"] || %{}

      correct =
        choice
        |> Map.get("options", [])
        |> Enum.filter(& &1["correct"])
        |> Enum.map(& &1["label"])

      correct ++ [get_in(choice, ["card", "back"])]
    end)
    |> Enum.reject(&blank?/1)
  end

  @doc "Whether a creative leaks an answer from `chapter`."
  def answer_free?(creative, nil), do: not blank?(creative_text(creative))

  def answer_free?(creative, chapter) do
    text = creative |> creative_text() |> String.downcase()

    chapter
    |> forbidden_terms()
    |> Enum.all?(fn answer -> not String.contains?(text, String.downcase(answer)) end)
  end

  @doc """
  Check authored creatives against the story canon, before they are published to spots.

  Refuses a trailer with no next chapter or the wrong lesson, a recap that does not restate the
  chapter she just finished, a sponsor that is too young, and any text that leaks an answer.
  The shared shape rules (fields, images, tagline) are spots' own `spots.lint`.
  """
  def lint(creatives) when is_list(creatives) do
    case Enum.flat_map(creatives, &validate_creative/1) do
      [] -> {:ok, length(creatives)}
      errors -> {:error, errors}
    end
  end

  defp chapter_end_topics(chapter_id, next) do
    trailer = if next, do: %{"trailer" => [next["lesson"]]}, else: %{}

    trailer
    |> Map.put("sponsor", old_lessons(chapter_id))
    |> Map.put("correction", "*")
    |> Map.put("psa", "*")
  end

  defp old_lessons(chapter_id) do
    case chapter_index(chapter_id) do
      index when is_integer(index) ->
        (Story.season()["chapters"] || [])
        |> Enum.with_index()
        |> Enum.filter(fn {_chapter, i} -> index - i >= @sponsor_min_age end)
        |> Enum.map(fn {chapter, _i} -> chapter["lesson"] end)
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp previous_chapter(id) do
    chapters = Story.chapters()

    case Enum.find_index(chapters, &(&1["id"] == id)) do
      index when is_integer(index) and index > 0 -> Enum.at(chapters, index - 1)
      _ -> nil
    end
  end

  defp chapter_index(id), do: Enum.find_index(Story.chapters(), &(&1["id"] == id))

  defp lesson_chapter(lesson) do
    (Story.season()["chapters"] || [])
    |> Enum.find_value(fn
      %{"lesson" => ^lesson, "id" => id} -> id
      _ -> nil
    end)
  end

  defp creative_text(creative) do
    [creative["title"], creative["body"], get_in(creative, ["tagline", "prompt"])]
    |> Enum.reject(&blank?/1)
    |> Enum.join("\n")
  end

  defp placement_keys(%{"placement_keys" => list}) when is_list(list), do: list
  defp placement_keys(%{"air_after" => list}) when is_list(list), do: list
  defp placement_keys(%{"air_after" => id}) when is_binary(id), do: [id]
  defp placement_keys(_creative), do: []

  defp topic(creative), do: creative["topic"] || creative["lesson"]

  defp validate_creative(creative) do
    id = creative["id"] || "(no id)"
    kind = creative["kind"]

    cond do
      kind not in @kinds ->
        ["#{id}: unknown kind #{inspect(kind)}"]

      creative["slot"] != expected_slot(kind) ->
        ["#{id}: slot must be #{expected_slot(kind)} for a #{kind}"]

      placement_keys(creative) == [] ->
        ["#{id}: placement_keys must name a chapter"]

      length(placement_keys(creative)) > 1 and kind not in @reuse_kinds ->
        [
          "#{id}: only a #{Enum.join(@reuse_kinds, " or ")} may air after more than one " <>
            "chapter — a trailer and a recap are tied to their boundary"
        ]

      true ->
        content_errors(kind, creative, id)
    end
  end

  defp expected_slot("recap"), do: @chapter_start_slot
  defp expected_slot(_kind), do: @slot

  defp content_errors(kind, creative, id) do
    ids = placement_keys(creative)

    case Enum.reject(ids, &known_boundary?/1) do
      [_ | _] = unknown ->
        Enum.map(unknown, &"#{id}: placement #{inspect(&1)} is not in the season")

      [] ->
        # Authored ahead of the chapter it follows: there is no canon to check against yet.
        if Enum.any?(ids, &(Story.chapter(&1) == nil)),
          do: [],
          else: kind_content_errors(kind, creative, id)
    end
  end

  defp known_boundary?(chapter_id) do
    Story.chapter(chapter_id) != nil or Story.season_chapter(chapter_id) != nil
  end

  defp kind_content_errors("trailer", creative, id) do
    case next_chapter(creative) do
      nil ->
        ["#{id}: a trailer needs a next chapter"]

      next ->
        if(topic(creative) == next["lesson"],
          do: [],
          else: ["#{id}: lesson must match the next chapter exactly"]
        ) ++ answer_errors(creative, id, next)
    end
  end

  defp kind_content_errors("recap", creative, id) do
    previous = Story.chapter(List.first(placement_keys(creative)))
    current = next_chapter(creative)

    cond do
      is_nil(current) ->
        ["#{id}: a recap needs a next chapter to open"]

      topic(creative) != previous["lesson"] ->
        ["#{id}: the recap must restate the previous lesson"]

      true ->
        answer_errors(creative, id, current)
    end
  end

  defp kind_content_errors("sponsor", creative, id) do
    lesson_index = chapter_index(lesson_chapter(topic(creative)))

    creative
    |> placement_keys()
    |> Enum.reject(fn chapter_id ->
      air = chapter_index(chapter_id)

      is_integer(air) and is_integer(lesson_index) and air - lesson_index >= @sponsor_min_age and
        answer_free?(creative, Story.next_chapter(chapter_id))
    end)
    |> Enum.map(fn chapter_id ->
      "#{id}: the sponsoring lesson is too young at #{chapter_id}, or the body leaks " <>
        "the next chapter"
    end)
  end

  defp kind_content_errors(_kind, creative, id),
    do: answer_errors(creative, id, next_chapter(creative))

  defp answer_errors(creative, id, chapter) do
    if answer_free?(creative, chapter),
      do: [],
      else: ["#{id}: the body or tagline leaks an answer from the next chapter"]
  end

  defp next_chapter(creative),
    do: Story.next_chapter(List.first(placement_keys(creative)) || "")

  defp blank?(value), do: not is_binary(value) or String.trim(value) == ""
end
