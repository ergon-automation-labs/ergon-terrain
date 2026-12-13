defmodule BotArmyTerrain.NATS.RequestHandlerContractTest do
  @moduledoc """
  The shape of a refusal, for every door on this bot.

  Before this, each clause answered a missing field in its own words and its own code —
  `"path required" :missing_path`, `"track_id required" :missing_track_id` twice, plus
  `session_id`, `card_id`, and an `"chunk_id, chunk_title, and chunk_content required"` whose
  claim was false: `""` is truthy in Elixir, so an empty title queued a lesson anyway. A caller
  that wanted to say "you forgot the prompt" had to know which door it was talking to.

  Now every door names its fields in one table, the door is checked before any clause runs, and
  the refusal is the fleet's: `code: "missing_fields"`, a `missing` list, one sentence naming
  the whole contract, and an `origin` for whoever sent it. These tests ask the doors directly,
  with no broker, which is why `answer/2` is public.
  """
  use ExUnit.Case
  @moduletag :nats

  import Mox

  alias BotArmyTerrain.NATS.RequestHandler

  setup :verify_on_exit!

  defp reply(topic, payload) do
    topic |> RequestHandler.answer(payload) |> Jason.decode!()
  end

  describe "the table and the registry are the same set" do
    test "every subject a door answers carries the fields it needs" do
      subjects = RequestHandler.subjects()
      table = Map.new(subjects, &{&1.subject, &1.required})

      assert map_size(table) == length(subjects)
      assert length(subjects) == 30
    end

    test "a door that needs nothing is advertised as needing nothing" do
      assert RequestHandler.required_fields("terrain.tracks.list") == []
      assert RequestHandler.required_fields("terrain.lesson.list") == []
      assert RequestHandler.required_fields("terrain.tip.today") == []
    end

    test "the fields are the ones each door refused to work without" do
      assert RequestHandler.required_fields("terrain.tracks.import") == ["path"]
      assert RequestHandler.required_fields("terrain.track.import") == ["path"]

      assert RequestHandler.required_fields("terrain.ad.event") ==
               ["creative_id", "kind", "boundary_key"]

      assert RequestHandler.required_fields("terrain.cards.create") == ["track_id"]
      assert RequestHandler.required_fields("terrain.cards.update") == ["card_id"]
      assert RequestHandler.required_fields("terrain.review.submit") == ["card_id", "quality"]

      assert RequestHandler.required_fields("terrain.lesson.generation.request") ==
               ["chunk_id", "chunk_title", "chunk_content"]

      assert RequestHandler.required_fields("terrain.game.status") == ["track_id"]
    end

    test "the advertised contract is on the subject list, not in a second list" do
      row = Enum.find(RequestHandler.subjects(), &(&1.subject == "terrain.tracks.import"))

      assert row.required == ["path"]
      assert row.description == "Import track"
    end
  end

  describe "a request that lacks a field is refused by name" do
    test "every door with a contract answers an empty payload the same way" do
      for %{subject: subject, required: required} <- RequestHandler.subjects(),
          required != [] do
        body = reply(subject, %{})

        assert body["ok"] == false, "#{subject} answered ok"
        assert body["code"] == "missing_fields", "#{subject} answered #{inspect(body["code"])}"
        assert body["missing"] == required, "#{subject} named #{inspect(body["missing"])}"

        assert body["error"] ==
                 "#{subject} needs #{Enum.join(required, ", ")}; missing: " <>
                   Enum.join(required, ", ")
      end
    end

    test "a partly-filled request names only what it lacked" do
      body = reply("terrain.ad.event", %{"creative_id" => "ch1-trailer-ch2"})

      assert body["missing"] == ["kind", "boundary_key"]

      assert body["error"] ==
               "terrain.ad.event needs creative_id, kind, boundary_key; " <>
                 "missing: kind, boundary_key"
    end

    test "the whole contract is named even when only one field is missing" do
      body = reply("terrain.tracks.import", %{})

      assert body["missing"] == ["path"]
      assert body["error"] == "terrain.tracks.import needs path; missing: path"
    end

    test "a blank string is a missing field, and so is whitespace" do
      for value <- ["", "   ", "\n\t"] do
        body = reply("terrain.tracks.import", %{"path" => value})

        assert body["code"] == "missing_fields", "path #{inspect(value)} was accepted"
        assert body["missing"] == ["path"]
      end
    end

    test "an empty list is missing, so an empty pitch is not a pitch" do
      body = reply("terrain.pitch.today", %{"projects" => []})

      assert body["code"] == "missing_fields"
      assert body["missing"] == ["projects"]
    end

    test "no door is consulted when the door itself refuses" do
      expect(BotArmyTerrain.ReviewSessionStoreMock, :get_session_stats, 0, fn _, _ ->
        {:ok, %{}}
      end)

      assert reply("terrain.session.stats", %{})["code"] == "missing_fields"
    end
  end

  describe "the refusal says who sent the request" do
    test "an undeclared sender is null, never a guess" do
      body = reply("terrain.cards.similar", %{})

      assert body["origin"] == %{"bot" => nil, "node" => nil}
    end

    test "a declared sender is named" do
      BotArmyLibraryRuntime.Correlation.remember([
        {"x-source-bot", "maid-panel"},
        {"x-source-node", "mini"}
      ])

      on_exit(fn -> BotArmyLibraryRuntime.Correlation.remember([]) end)

      body = reply("terrain.cards.similar", %{})

      assert body["origin"] == %{"bot" => "maid-panel", "node" => "mini"}
    end
  end

  describe "a sender is read off the message this bot was handed" do
    # This bot subscribes with `Gnat.sub`, so Gnat delivers to this process directly and the
    # library's traced consumer never runs. Measured on mini at 0.13.2: a request sent with
    # `x-source-bot` set was answered `origin: null`.
    test "the headers on the message name the sender" do
      RequestHandler.handle_info(
        {:msg,
         %{
           topic: "terrain.tracks.import",
           body: "{}",
           reply_to: "_INBOX.terrain.test",
           headers: [{"x-source-bot", "maid-panel"}, {"x-source-node", "mini"}]
         }},
        %{}
      )

      assert BotArmyLibraryRuntime.Correlation.source() == %{bot: "maid-panel", node: "mini"}
    end

    test "a message with no headers clears the previous caller" do
      BotArmyLibraryRuntime.Correlation.remember([{"x-source-bot", "maid-panel"}])

      RequestHandler.handle_info(
        {:msg, %{topic: "terrain.tracks.list", body: "{}", reply_to: "_INBOX.terrain.test"}},
        %{}
      )

      assert BotArmyLibraryRuntime.Correlation.source() == %{bot: nil, node: nil}
    end
  end

  describe "a subject this bot does not answer" do
    test "is still the old refusal, not a list of thirty doors" do
      body = reply("terrain.not.a.door", %{})

      assert body["ok"] == false
      assert body["code"] == "unknown_topic"
      assert body["error"] == "unknown topic"
    end
  end
end
