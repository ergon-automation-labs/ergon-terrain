defmodule BotArmyTerrain.AdsTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyTerrain.Ads
  alias BotArmyTerrain.Story

  setup do
    Application.put_env(:bot_army_terrain, :ads_enabled, true)

    on_exit(fn ->
      Application.delete_env(:bot_army_terrain, :ads_enabled)
      Application.delete_env(:bot_army_terrain, :ads_dir)
    end)

    :ok
  end

  test "a trailer airs at the boundary, names the next lesson, and does not leak its answers" do
    ad = Ads.for_chapter(%{chapter: "ch1"}, ~D[2026-11-15])

    assert ad["id"] == "ch1-trailer-ch2"
    assert ad["kind"] == "trailer"
    assert ad["boundary_key"] == "chapter_end:ch1"
    assert ad["lesson"] == Story.chapter("ch2")["lesson"]
    assert ad["media"]["key"] == "ch1-trailer-ch2"
    assert ad["tagline"]["prompt"] =~ "default"
    assert Ads.answer_free?(ad, Story.chapter("ch2"))
  end

  test "no creative is invented for a boundary that has none" do
    assert Ads.for_chapter(%{chapter: "ch2"}, ~D[2026-11-15]) == nil
  end

  test "a recap airs on the first scene of the next chapter and restates the last lesson" do
    ad = Ads.for_scene(%{chapter: "ch2", scene_id: "door"}, ~D[2026-11-15])

    assert ad["id"] == "ch1-recap-ch2"
    assert ad["kind"] == "recap"
    assert ad["boundary_key"] == "chapter_start:ch2"
    assert ad["lesson"] == Story.chapter("ch1")["lesson"]
    assert Ads.answer_free?(ad, Story.chapter("ch2"))
  end

  test "a recap does not air in the middle of a chapter or before the first one" do
    assert Ads.for_scene(%{chapter: "ch2", scene_id: "pen"}, ~D[2026-11-15]) == nil
    assert Ads.for_scene(%{chapter: "ch1", scene_id: "wake"}, ~D[2026-11-15]) == nil
  end

  test "ads_enabled: false is absolute for ads, but a recap is not an ad" do
    Application.put_env(:bot_army_terrain, :ads_enabled, false)

    assert Ads.for_chapter(%{chapter: "ch1"}, ~D[2026-11-15]) == nil
    assert Ads.for_scene(%{chapter: "ch2", scene_id: "door"}, ~D[2026-11-15])["kind"] == "recap"
  end

  test "a trailer whose body contains an answer from the next chapter is refused" do
    leaking = %{
      "id" => "leak",
      "title" => "Next",
      "body" => "One card. That is all you need.",
      "tagline" => %{"prompt" => "What is on the wall?"}
    }

    assert Ads.answer_free?(leaking, Story.chapter("ch2")) == false
  end

  test "a tagline that contains an answer is refused too" do
    leaking = %{
      "id" => "leak",
      "title" => "Next",
      "body" => "A manifest is not a suggestion.",
      "tagline" => %{"prompt" => "Which port? Only 30014."}
    }

    assert Ads.answer_free?(leaking, Story.chapter("ch2")) == false
  end

  test "a sponsor waits until its lesson is at least two chapters old" do
    # The sponsor creative targets ch1 and is declared after ch3. Ch3 is not published yet, so
    # there is no ch3 boundary and no airing; the rule is checked by the creative's own age.
    assert Enum.any?(Ads.creatives(), &(&1["id"] == "ch3-sponsor-ch1"))
    assert Ads.for_chapter(%{chapter: "ch2"}, ~D[2026-11-15]) == nil
  end

  test "two skipped interstitials in a row silence the catalogue for seven days" do
    latest = %{"occurred_on" => ~D[2026-11-16]}
    previous = %{"occurred_on" => ~D[2026-11-15]}

    assert Ads.silenced?([latest, previous], ~D[2026-11-16])
    assert Ads.silenced?([latest, previous], ~D[2026-11-22])
    refute Ads.silenced?([latest, previous], ~D[2026-11-23])

    # The store hands back atom-keyed rows; the pure rule reads both shapes.
    assert Ads.silenced?([%{occurred_on: ~D[2026-11-16]}, previous], ~D[2026-11-16])
  end

  test "two impressions in the household day are a full day" do
    creative = %{"id" => "ch1-trailer-ch2", "lesson" => "The door decides the row."}

    events = [
      %{occurred_on: ~D[2026-11-16], creative_id: "ch1-trailer-ch2"},
      %{occurred_on: ~D[2026-11-16], creative_id: "ch1-recap-ch2"}
    ]

    assert Ads.capped?(events, ~D[2026-11-16], creative)
    refute Ads.capped?(Enum.take(events, 1), ~D[2026-11-16], creative)
    refute Ads.capped?(events, ~D[2026-11-17], creative)
  end

  test "three impressions about one lesson in the window are a full lesson" do
    creative = %{"id" => "ch1-trailer-ch2", "lesson" => "The door decides the row."}

    events =
      for day <- 14..16 do
        %{occurred_on: Date.new!(2026, 11, day), creative_id: "ch1-trailer-ch2"}
      end

    assert Ads.capped?(events, ~D[2026-11-16], creative)

    other = %{"id" => "ch3-sponsor-ch1", "lesson" => "A green light is a claim, not a fact."}
    refute Ads.capped?(events, ~D[2026-11-16], other)
  end

  test "one skip is not a silence" do
    refute Ads.silenced?([%{"occurred_on" => ~D[2026-11-16]}], ~D[2026-11-16])
    refute Ads.silenced?([], ~D[2026-11-16])
  end

  test "a picture is one still from the gallery, drawn beside the text" do
    ad = Ads.for_chapter(%{chapter: "ch1"}, ~D[2026-11-15])

    assert ad["image"] == %{
             "file" => "2026-12-08_737907721_00001_.webp",
             "alt" => "shelves of identical figures in black frames, one row lit orange"
           }

    # A creative with no pictures decorates with nil, so the card is exactly what it was
    # before the gallery existed.
    assert Ads.for_scene(%{chapter: "ch2", scene_id: "door"}, ~D[2026-11-15])["image"] == nil
  end

  test "art rotates by airing, round-robin and never random" do
    # A psa the operator drops in the runtime catalogue: two pictures at the boundary after
    # ch2. The index is the count of impressions the creative already has, so the second
    # drawing is not the first drawing and a refresh cannot reshuffle the art.
    write_creative(%{
      "id" => "loop-psa",
      "kind" => "psa",
      "slot" => "story_boundary",
      "air_after" => "ch2",
      "title" => "A word",
      "body" => "A word from the Archive.",
      "lesson" => "The door decides the row.",
      "images" => [
        %{"file" => "one.webp", "alt" => "a shelf of identical rows"},
        %{"file" => "two.webp", "alt" => "a door with one row lit"}
      ]
    })

    seen_once = [%{creative_id: "loop-psa", occurred_on: ~D[2026-11-15]}]
    seen_twice = seen_once ++ [%{creative_id: "loop-psa", occurred_on: ~D[2026-11-16]}]

    first = Ads.for_chapter(%{chapter: "ch2"}, ~D[2026-11-15])
    assert first["boundary_key"] == "chapter_end:ch2"
    assert first["image"]["file"] == "one.webp"

    assert Ads.for_chapter(%{chapter: "ch2"}, ~D[2026-11-16], impressions: seen_once)["image"][
             "file"
           ] == "two.webp"

    assert Ads.for_chapter(%{chapter: "ch2"}, ~D[2026-11-17], impressions: seen_twice)["image"][
             "file"
           ] == "one.webp"

    # Somebody else's impressions do not advance this creative's rotation.
    other = [%{creative_id: "ch1-trailer-ch2", occurred_on: ~D[2026-11-16]}]

    assert Ads.for_chapter(%{chapter: "ch2"}, ~D[2026-11-16], impressions: other)["image"]["file"] ==
             "one.webp"
  end

  test "a sponsor may air after several chapters; a trailer is tied to one" do
    write_creative(%{
      "id" => "loop-psa",
      "kind" => "psa",
      "slot" => "story_boundary",
      "air_after" => ["ch1", "ch2"],
      "order" => 5,
      "title" => "A word",
      "body" => "A word from the Archive.",
      "lesson" => "The door decides the row."
    })

    # One place reads `air_after`, so the same creative is a candidate at both boundaries.
    for chapter <- ~w(ch1 ch2) do
      ad = Ads.for_chapter(%{chapter: chapter}, ~D[2026-11-15])
      assert ad["id"] == "loop-psa"
      assert ad["boundary_key"] == "chapter_end:" <> chapter
    end

    # A trailer and a recap are tied to their boundary by what they mean, so a list is refused.
    trailer = %{
      "id" => "two-doors",
      "kind" => "trailer",
      "slot" => "story_boundary",
      "air_after" => ["ch1", "ch2", "ch3"],
      "title" => "Next",
      "body" => "One card.",
      "lesson" => "The door decides the row."
    }

    assert {:error, errors} = Ads.lint([trailer])
    assert Enum.any?(errors, &(&1 =~ "only a sponsor or psa may air after more than one chapter"))
  end

  test "a picture is a file name in the gallery, with a caption" do
    base = %{
      "id" => "pic",
      "kind" => "psa",
      "slot" => "story_boundary",
      "air_after" => "ch3",
      "title" => "A word",
      "body" => "One card.",
      "lesson" => "A green light is a claim, not a fact."
    }

    assert {:ok, 1} = Ads.lint([Map.put(base, "images", [])])
    assert {:ok, 1} = Ads.lint([Map.put(base, "images", nil)])

    path = %{"file" => "../../etc/passwd.webp", "alt" => "a door"}
    assert {:error, errors} = Ads.lint([Map.put(base, "images", [path])])
    assert Enum.any?(errors, &(&1 =~ "must be a file name in the gallery, not a path"))

    png = %{"file" => "2026-12-08_424242_00001_.png", "alt" => "a door"}
    assert {:error, errors} = Ads.lint([Map.put(base, "images", [png])])
    assert Enum.any?(errors, &(&1 =~ "run make assets-derive"))

    captionless = %{"file" => "fax_hero_00001_.webp", "alt" => " "}
    assert {:error, errors} = Ads.lint([Map.put(base, "images", [captionless])])
    assert Enum.any?(errors, &(&1 =~ "needs an alt"))

    twice = %{"file" => "fax_hero_00001_.webp", "alt" => "a door"}
    assert {:error, errors} = Ads.lint([Map.put(base, "images", [twice, twice])])
    assert Enum.any?(errors, &(&1 =~ "appears 2 times"))
  end

  test "a silenced catalogue serves no trailer, but the recap still opens the chapter" do
    progress = %{chapter: "ch1", scene_id: "edit"}
    recap = %{chapter: "ch2", scene_id: "door"}

    assert Ads.for_chapter(progress, ~D[2026-11-16])["kind"] == "trailer"
    assert is_nil(Ads.for_chapter(progress, ~D[2026-11-16], silent: true))
    assert Ads.for_scene(recap, ~D[2026-11-16], silent: true)["kind"] == "recap"
  end

  defp write_creative(creative) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "terrain-ads-" <> Integer.to_string(:erlang.unique_integer([:positive]))
      )

    File.mkdir_p!(dir)
    File.write!(Path.join(dir, creative["id"] <> ".json"), Jason.encode!(creative))
    Application.put_env(:bot_army_terrain, :ads_dir, dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end
end
