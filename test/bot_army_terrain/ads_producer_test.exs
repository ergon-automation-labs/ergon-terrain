defmodule BotArmyTerrain.AdsProducerTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyTerrain.{Ads, AdsProducer, Story}

  @chapter_three %{
    "id" => "ch3",
    "title" => "Chapter Three — The Smallest Unit",
    "start" => "one",
    "lesson" => "The smallest unit is the blast radius.",
    "scenes" => %{
      "one" => %{
        "title" => "One",
        "text" => "A room with one door.",
        "choice" => %{
          "prompt" => "Which unit do you move?",
          "card" => %{"deck" => "The System", "front" => "The smallest unit."},
          "options" => [%{"label" => "The smallest unit.", "correct" => true, "next" => "end"}]
        }
      },
      "end" => %{"end" => true}
    }
  }

  setup do
    story_dir =
      Path.join(System.tmp_dir!(), "terrain_ads_producer_#{System.unique_integer([:positive])}")

    File.mkdir_p!(story_dir)
    File.write!(Path.join(story_dir, "chapter_03.json"), Jason.encode!(@chapter_three))
    Application.put_env(:bot_army_terrain, :story_dir, story_dir)

    on_exit(fn ->
      Application.delete_env(:bot_army_terrain, :story_dir)
      File.rm_rf(story_dir)
    end)

    {:ok, previous: Story.chapter("ch2"), next: Story.chapter("ch3")}
  end

  test "the request is one job per boundary with a recap draft and a trailer draft", ctx do
    request = AdsProducer.request("tenant", ctx.previous, ctx.next)

    assert request["tenant_id"] == "tenant"
    assert request["job_key"] == "boundary:ch2"
    assert request["metadata"] == %{"previous_chapter" => "ch2", "next_chapter" => "ch3"}

    assert [%{"key" => "recap"} = recap, %{"key" => "trailer"} = trailer] = request["drafts"]

    assert recap["creative"]["id"] == "ch2-recap-ch3-auto"
    assert recap["creative"]["kind"] == "recap"
    assert recap["creative"]["slot"] == "chapter_start"
    assert recap["creative"]["placement_keys"] == ["ch2"]
    assert recap["creative"]["topic"] == ctx.previous["lesson"]

    assert trailer["creative"]["id"] == "ch2-trailer-ch3-auto"
    assert trailer["creative"]["kind"] == "trailer"
    assert trailer["creative"]["slot"] == "story_boundary"
    assert trailer["creative"]["placement_keys"] == ["ch2"]
    assert trailer["creative"]["topic"] == ctx.next["lesson"]

    assert recap["title_default"] =~ "Previously"
    assert trailer["title_default"] =~ ctx.next["title"]
  end

  test "nothing the model writes may say the next chapter's answers", ctx do
    request = AdsProducer.request("tenant", ctx.previous, ctx.next)

    assert request["forbidden_terms"] == Ads.forbidden_terms(ctx.next)
    assert "The smallest unit." in request["forbidden_terms"]
  end

  test "the prompt names both lessons and demands a JSON object", ctx do
    prompt = AdsProducer.prompt(ctx.previous, ctx.next)

    assert prompt =~ ctx.previous["lesson"]
    assert prompt =~ ctx.next["lesson"]
    assert prompt =~ ~s("recap")
    assert prompt =~ ~s("trailer")
    assert AdsProducer.request("tenant", ctx.previous, ctx.next)["prompt"] == prompt
  end

  test "the fallback is the template text for both, ready for spots to write", ctx do
    fallback = AdsProducer.fallback_creatives(ctx.previous, ctx.next)

    assert %{"recap" => recap, "trailer" => trailer} = fallback
    assert recap["body"] =~ ctx.previous["lesson"]
    assert trailer["body"] =~ ctx.next["lesson"]
    assert trailer["title"] =~ ctx.next["title"]

    for text <- [recap, trailer] do
      assert is_binary(text["title"]) and text["title"] != ""
      assert is_binary(text["tagline"]["prompt"])
      assert text["tagline"]["max_chars"] > 0
    end

    assert AdsProducer.request("tenant", ctx.previous, ctx.next)["fallback"] == fallback
  end

  test "an unknown chapter and the end of the season are refused before spots is asked" do
    assert {:error, :unknown_chapter} = AdsProducer.ensure("tenant", "ch99")
    assert {:error, :no_next_chapter} = AdsProducer.ensure("tenant", "ch3")
  end
end
