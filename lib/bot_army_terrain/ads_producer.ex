defmodule BotArmyTerrain.AdsProducer do
  @moduledoc """
  Asks spots_bot to write the two interstitials for a chapter boundary while she is still
  reading: one recap that restates the lesson she just used, and one trailer that shows where
  the next lesson shows up.

  Terrain owns meaning — the prompt, the ids, the lesson metadata, the template and the answers
  a creative must not leak. Spots owns the job: queue, ten-minute watchdog, validation, the
  atomic write and `events.spots.ready`.
  """

  alias BotArmyTerrain.{Ads, SpotsClient, Story}

  @order 100

  @doc """
  Make sure the boundary after `chapter_id` has its recap and trailer, now or soon.

  Returns `{:ok, :ready}` when both already exist, `{:ok, :queued}` or `{:ok, :writing}` from
  spots, and an error for an unknown chapter, the end of the season, or spots being away.
  """
  def ensure(tenant_id, chapter_id) do
    previous = Story.chapter(chapter_id)
    next = Story.next_chapter(chapter_id)

    cond do
      is_nil(previous) -> {:error, :unknown_chapter}
      is_nil(next) -> {:error, :no_next_chapter}
      covered?(chapter_id) -> {:ok, :ready}
      true -> submit(tenant_id, previous, next)
    end
  end

  @doc "The `spots.produce` request for one boundary."
  def request(tenant_id, previous, next) do
    %{
      "tenant_id" => tenant_id,
      "job_key" => "boundary:" <> previous["id"],
      "prompt" => prompt(previous, next),
      "drafts" => [
        draft("recap", previous, next, previous["lesson"], "chapter_start", "Previously on The Quiet Archive"),
        draft("trailer", previous, next, next["lesson"], "story_boundary", "Next: #{next["title"]}")
      ],
      "fallback" => fallback_creatives(previous, next),
      "forbidden_terms" => Ads.forbidden_terms(next),
      "metadata" => %{"previous_chapter" => previous["id"], "next_chapter" => next["id"]}
    }
  end

  defp submit(tenant_id, previous, next) do
    case SpotsClient.produce(request(tenant_id, previous, next)) do
      {:ok, %{"status" => status}} when status in ["queued", "writing", "ready"] ->
        {:ok, String.to_existing_atom(status)}

      {:ok, other} ->
        {:error, {:unexpected_reply, other}}

      error ->
        error
    end
  end

  defp covered?(chapter_id) do
    case SpotsClient.list(%{"placement_key" => chapter_id}) do
      {:ok, creatives} ->
        Enum.any?(creatives, &(&1["kind"] == "recap" and &1["slot"] == "chapter_start")) and
          Enum.any?(creatives, &(&1["kind"] == "trailer" and &1["slot"] == "story_boundary"))

      _ ->
        false
    end
  end

  defp draft(kind, previous, next, lesson, slot, title_default) do
    %{
      "key" => kind,
      "title_default" => title_default,
      "creative" => %{
        "id" => "#{previous["id"]}-#{kind}-#{next["id"]}-auto",
        "kind" => kind,
        "slot" => slot,
        "placement_keys" => [previous["id"]],
        "topic" => lesson,
        "order" => @order,
        "media" => nil,
        "sponsor" => nil
      }
    }
  end

  @doc """
  The prompt for the two interstitials at one boundary.

  The model owns the prose and the tagline question. This module owns the ids, the lesson
  metadata, and the slot, so a returned creative cannot drift away from the season.
  """
  def prompt(previous, next) do
    season = Story.season()

    """
    You are writing two short interstitials for "The Quiet Archive", a choose-your-own-adventure
    in which every choice is a flashcard. The learner is the ship's new operator. Write in second
    person, present tense. No shame, no streaks, no urgency, no countdown, no scarcity.

    Season: #{season["title"]}
    Through-line: #{season["through_line"]}

    She just finished: #{previous["title"]}
    Its lesson: #{previous["lesson"]}

    Next: #{next["title"]}
    Its one lesson: #{next["lesson"]}

    Return ONLY a JSON object, no prose and no code fences, in this shape:

    {
      "recap": {
        "title": "Previously on The Quiet Archive",
        "body": "Two short paragraphs. Restate the lesson she just used as the thread the next chapter pulls. Do not explain the next lesson.",
        "tagline": {
          "prompt": "One short question that asks her where that lesson showed up in her own day.",
          "max_chars": 120
        }
      },
      "trailer": {
        "title": "Next: #{next["title"]}",
        "body": "Two short paragraphs. DEMONSTRATE one ordinary place the next lesson shows up. Show the consequence of getting it wrong; do not define the lesson as a lecture.",
        "tagline": {
          "prompt": "One short question that asks her to predict where she will meet this next.",
          "max_chars": 120
        }
      }
    }

    Rules for both:
    - The text must be useful with no video. It is read, not watched.
    - Do not use any answer, option label, or card back from the next chapter. The reader has not met it yet.
    - The recap may name the previous lesson. The trailer may name the next lesson, but must earn it first.
    - Keep each body under 600 characters and each title under 80.
    - Do not mention scores, streaks, reminders, or that this is an ad.
    """
  end

  @doc "The template used when the model is late, unavailable, or writes something unsafe."
  def fallback_creatives(previous, next) do
    recap = %{
      "title" => "Previously on The Quiet Archive",
      "body" =>
        "The lesson was: #{previous["lesson"]}\n\nThat is the thread #{next["title"]} picks up.",
      "tagline" => %{"prompt" => "Where did that lesson show up in your day?", "max_chars" => 120}
    }

    trailer = %{
      "title" => "Next: #{next["title"]}",
      "body" =>
        "#{next["title"]} starts with a choice that looks small.\n\nThe lesson: #{next["lesson"]}",
      "tagline" => %{"prompt" => "Where will you meet that next?", "max_chars" => 120}
    }

    %{"recap" => recap, "trailer" => trailer}
  end
end
