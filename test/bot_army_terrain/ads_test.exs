defmodule BotArmyTerrain.AdsTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyTerrain.Ads
  alias BotArmyTerrain.Story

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
      Path.join(System.tmp_dir!(), "terrain_ads_story_#{System.unique_integer([:positive])}")

    File.mkdir_p!(story_dir)
    File.write!(Path.join(story_dir, "chapter_03.json"), Jason.encode!(@chapter_three))

    Application.put_env(:bot_army_terrain, :story_dir, story_dir)
    Application.put_env(:bot_army_terrain, :ads_enabled, true)

    on_exit(fn ->
      Application.delete_env(:bot_army_terrain, :ads_enabled)
      Application.delete_env(:bot_army_terrain, :story_dir)
      File.rm_rf(story_dir)
    end)

    :ok
  end

  describe "chapter_end_request/2" do
    test "a trailer may only teach the next chapter's lesson" do
      request = Ads.chapter_end_request(%{chapter: "ch1"}, ~D[2026-11-15])

      assert request["slot"] == "story_boundary"
      assert request["placement_key"] == "ch1"
      assert request["boundary_key"] == "chapter_end:ch1"
      assert request["date"] == "2026-11-15"
      assert request["kind_topics"]["trailer"] == [Story.chapter("ch2")["lesson"]]
      assert request["kind_topics"]["correction"] == "*"
      assert request["kind_topics"]["psa"] == "*"
    end

    test "a sponsor's lesson must be at least two chapters old" do
      lesson = fn id -> Story.chapter(id)["lesson"] end

      assert Ads.chapter_end_request(%{chapter: "ch1"}, ~D[2026-11-15])["kind_topics"]["sponsor"] ==
               []

      assert Ads.chapter_end_request(%{chapter: "ch2"}, ~D[2026-11-15])["kind_topics"]["sponsor"] ==
               []

      assert Ads.chapter_end_request(%{chapter: "ch3"}, ~D[2026-11-15])["kind_topics"]["sponsor"] ==
               [lesson.("ch1")]
    end

    test "the last published chapter has no trailer to ask for" do
      request = Ads.chapter_end_request(%{chapter: "ch3"}, ~D[2026-11-15])

      refute Map.has_key?(request["kind_topics"], "trailer")
    end

    test "nothing may leak an answer from the chapter it precedes" do
      request = Ads.chapter_end_request(%{chapter: "ch1"}, ~D[2026-11-15])

      assert request["forbidden_terms"] == Ads.forbidden_terms(Story.chapter("ch2"))
      assert request["forbidden_terms"] != []
    end

    test "ads_enabled: false is absolute for commercials, but a recap is not one" do
      Application.put_env(:bot_army_terrain, :ads_enabled, false)

      refute Ads.enabled?()
      assert Ads.chapter_end_request(%{chapter: "ch1"}, ~D[2026-11-15]) == nil

      assert %{"kind_topics" => %{"recap" => _}} =
               Ads.scene_request(%{chapter: "ch2", scene_id: "door"}, ~D[2026-11-15])
    end
  end

  describe "scene_request/2" do
    test "a recap is asked for on a chapter's start scene, and restates the last lesson" do
      request = Ads.scene_request(%{chapter: "ch2", scene_id: "door"}, ~D[2026-11-15])

      assert request["slot"] == "chapter_start"
      assert request["placement_key"] == "ch1"
      assert request["boundary_key"] == "chapter_start:ch2"
      assert request["kind_topics"] == %{"recap" => [Story.chapter("ch1")["lesson"]]}
      assert request["forbidden_terms"] == Ads.forbidden_terms(Story.chapter("ch2"))
    end

    test "a recap is story, not inventory: it ignores the skip silence" do
      request = Ads.scene_request(%{chapter: "ch2", scene_id: "door"}, ~D[2026-11-15])

      assert request["respect_silence"] == false
      refute Map.has_key?(request, "caps")
    end

    test "no recap in the middle of a chapter or before the first one" do
      assert Ads.scene_request(%{chapter: "ch2", scene_id: "pen"}, ~D[2026-11-15]) == nil
      assert Ads.scene_request(%{chapter: "ch1", scene_id: "wake"}, ~D[2026-11-15]) == nil
    end
  end

  describe "forbidden_terms/1" do
    test "are the correct labels and the card backs of the chapter" do
      chapter = Story.chapter("ch2")
      terms = Ads.forbidden_terms(chapter)

      correct =
        for {_id, scene} <- chapter["scenes"],
            option <- get_in(scene, ["choice", "options"]) || [],
            option["correct"],
            do: option["label"]

      backs =
        for {_id, scene} <- chapter["scenes"],
            back = get_in(scene, ["choice", "card", "back"]),
            do: back

      assert correct != []
      assert Enum.all?(correct ++ backs, &(&1 in terms))
      refute Enum.any?(terms, &(&1 in [nil, ""]))
    end

    test "a wrong option's label is not forbidden" do
      chapter = %{
        "scenes" => %{
          "a" => %{
            "choice" => %{
              "options" => [
                %{"label" => "Right", "correct" => true},
                %{"label" => "Wrong"}
              ],
              "card" => %{"back" => "The back"}
            }
          }
        }
      }

      assert Enum.sort(Ads.forbidden_terms(chapter)) == ["Right", "The back"]
    end

    test "no chapter forbids nothing" do
      assert Ads.forbidden_terms(nil) == []
    end
  end

  describe "answer_free?/2" do
    test "a body that contains an answer from the next chapter is refused" do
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
  end

  describe "to_interstitial/1" do
    test "spots' topic is the story's lesson, and spots' bookkeeping is dropped" do
      spot = %{
        "id" => "ch1-trailer-ch2",
        "kind" => "trailer",
        "topic" => "The door decides the row.",
        "scope" => "terrain",
        "boundary_key" => "chapter_end:ch1"
      }

      assert Ads.to_interstitial(spot) == %{
               "id" => "ch1-trailer-ch2",
               "kind" => "trailer",
               "lesson" => "The door decides the row.",
               "boundary_key" => "chapter_end:ch1"
             }
    end

    test "no spot is no interstitial" do
      assert Ads.to_interstitial(nil) == nil
    end
  end

  describe "event_kinds/0" do
    test "are the four the page reports" do
      assert Enum.sort(Ads.event_kinds()) == ~w(answer impression skip start)
    end
  end

  describe "lint/1" do
    defp creative(overrides) do
      Map.merge(
        %{
          "id" => "c",
          "kind" => "trailer",
          "slot" => "story_boundary",
          "placement_keys" => ["ch1"],
          "topic" => "The door decides the row.",
          "title" => "Next",
          "body" => "A manifest is a suggestion nobody reads.",
          "tagline" => %{"prompt" => "Where does a default decide for you?", "max_chars" => 120}
        },
        overrides
      )
    end

    test "a well-formed trailer, recap and sponsor pass" do
      recap =
        creative(%{
          "id" => "r",
          "kind" => "recap",
          "slot" => "chapter_start",
          "topic" => Story.chapter("ch1")["lesson"]
        })

      sponsor =
        creative(%{
          "id" => "s",
          "kind" => "sponsor",
          "placement_keys" => ["ch3"],
          "topic" => Story.chapter("ch1")["lesson"],
          "body" => "A word from the Archive."
        })

      assert {:ok, 3} = Ads.lint([creative(%{}), recap, sponsor])
    end

    test "the legacy air_after and lesson names are accepted" do
      legacy =
        creative(%{})
        |> Map.delete("placement_keys")
        |> Map.delete("topic")
        |> Map.merge(%{"air_after" => "ch1", "lesson" => "The door decides the row."})

      assert {:ok, 1} = Ads.lint([legacy])
    end

    test "a trailer that leaks the next chapter's answer is refused" do
      leaking = creative(%{"body" => "One card. That is all you need."})

      assert {:error, errors} = Ads.lint([leaking])
      assert Enum.any?(errors, &(&1 =~ "leaks an answer"))
    end

    test "a trailer with the wrong lesson is refused" do
      wrong = creative(%{"topic" => "A green light is a claim, not a fact."})

      assert {:error, errors} = Ads.lint([wrong])
      assert Enum.any?(errors, &(&1 =~ "lesson must match the next chapter exactly"))
    end

    test "a trailer with no next chapter is refused" do
      last = creative(%{"placement_keys" => ["ch3"], "body" => "There is no next page."})

      assert {:error, errors} = Ads.lint([last])
      assert Enum.any?(errors, &(&1 =~ "needs a next chapter"))
    end

    test "a sponsor whose lesson is too young is refused" do
      young =
        creative(%{
          "kind" => "sponsor",
          "placement_keys" => ["ch2"],
          "topic" => Story.chapter("ch1")["lesson"],
          "body" => "A word from the Archive."
        })

      assert {:error, errors} = Ads.lint([young])
      assert Enum.any?(errors, &(&1 =~ "too young"))
    end

    test "a recap that does not restate the previous lesson is refused" do
      recap =
        creative(%{
          "kind" => "recap",
          "slot" => "chapter_start",
          "topic" => "The door decides the row."
        })

      assert {:error, errors} = Ads.lint([recap])
      assert Enum.any?(errors, &(&1 =~ "must restate the previous lesson"))
    end

    test "a trailer or recap may not air after more than one chapter, a sponsor or psa may" do
      trailer = creative(%{"placement_keys" => ["ch1", "ch2", "ch3"]})

      assert {:error, errors} = Ads.lint([trailer])

      assert Enum.any?(
               errors,
               &(&1 =~ "only a sponsor or psa may air after more than one chapter")
             )

      psa =
        creative(%{
          "kind" => "psa",
          "placement_keys" => ["ch1", "ch2"],
          "body" => "A word from the Archive."
        })

      assert {:ok, 1} = Ads.lint([psa])
    end

    test "an unknown kind and a wrong slot are refused" do
      assert {:error, [unknown]} = Ads.lint([creative(%{"kind" => "banner"})])
      assert unknown =~ "unknown kind"

      assert {:error, [slot]} = Ads.lint([creative(%{"slot" => "chapter_start"})])
      assert slot =~ "slot must be story_boundary"
    end

    test "a placement outside the season is refused" do
      assert {:error, [error]} = Ads.lint([creative(%{"placement_keys" => ["ch99"]})])
      assert error =~ "is not in the season"
    end
  end
end
