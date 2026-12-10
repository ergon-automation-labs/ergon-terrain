defmodule BotArmyTerrain.NATS.RequestHandlerStoryTest do
  use ExUnit.Case
  @moduletag :nats

  import Mox

  alias BotArmyTerrain.NATS.RequestHandler
  alias BotArmyTerrain.Story

  setup :verify_on_exit!

  defmodule FakeSpots do
    @moduledoc false
    def serve(tenant, request) do
      send(Application.fetch_env!(:bot_army_terrain, :spots_test_pid), {:serve, tenant, request})
      Application.get_env(:bot_army_terrain, :serve_reply)
    end

    def record_event(tenant, attrs) do
      send(
        Application.fetch_env!(:bot_army_terrain, :spots_test_pid),
        {:record_event, tenant, attrs}
      )

      {:ok, %{"recorded" => true}}
    end

    def list(filters) do
      send(Application.fetch_env!(:bot_army_terrain, :spots_test_pid), {:list, filters})
      {:ok, []}
    end

    def produce(request) do
      send(Application.fetch_env!(:bot_army_terrain, :spots_test_pid), {:produce, request})
      {:ok, %{"status" => "queued"}}
    end
  end

  # The handler publishes its reply through the NATS connection. The runtime's Connection is pointed
  # at a fake Gnat process, which lets the test read what the page would have been sent.
  defmodule FakeGnat do
    @moduledoc false
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    def init(test_pid), do: {:ok, test_pid}

    def handle_call({:pub, topic, message, _opts}, _from, test_pid) do
      send(test_pid, {:published, topic, message})
      {:reply, :ok, test_pid}
    end

    def handle_call(_other, _from, test_pid), do: {:reply, {:error, :timeout}, test_pid}
  end

  setup do
    me = self()

    Application.put_env(:bot_army_terrain, :story_reviewer, fn msg ->
      send(me, {:graded, msg}) && :ok
    end)

    dir =
      Path.join(
        System.tmp_dir!(),
        "terrain_handler_story_test_#{System.unique_integer([:positive])}"
      )

    Application.put_env(:bot_army_terrain, :story_dir, dir)

    Application.put_env(:bot_army_terrain, :spots_client, FakeSpots)
    Application.put_env(:bot_army_terrain, :spots_test_pid, me)
    Application.put_env(:bot_army_terrain, :serve_reply, nil)

    Application.put_env(:bot_army_terrain, :ads_producer, fn _tenant, _chapter ->
      {:ok, :ready}
    end)

    gnat = start_supervised!({FakeGnat, me})
    connection = BotArmyLibraryRuntime.NATS.Connection
    original = :sys.get_state(connection).connection
    :sys.replace_state(connection, &%{&1 | connection: gnat})
    on_exit(fn -> :sys.replace_state(connection, &%{&1 | connection: original}) end)

    on_exit(fn ->
      File.rm_rf(dir)
      Application.delete_env(:bot_army_terrain, :story_dir)
      Application.delete_env(:bot_army_terrain, :story_reviewer)
      Application.delete_env(:bot_army_terrain, :story_writer)
      Application.delete_env(:bot_army_terrain, :ads_producer)
      Application.delete_env(:bot_army_terrain, :spots_client)
      Application.delete_env(:bot_army_terrain, :spots_test_pid)
      Application.delete_env(:bot_army_terrain, :serve_reply)
    end)

    :ok
  end

  defp ask(topic, payload) do
    RequestHandler.handle_info(
      {:msg, %{topic: topic, body: Jason.encode!(payload), reply_to: "_INBOX.terrain.test"}},
      %{}
    )
  end

  defp reply_data do
    assert_received {:published, "_INBOX.terrain.test", message}
    %{"ok" => true, "data" => data} = Jason.decode!(message)
    data
  end

  defp greek_deck do
    stub(BotArmyTerrain.TrackStoreMock, :get_by_name, fn _ -> %{id: "t-greek"} end)

    stub(BotArmyTerrain.CardStoreMock, :list_cards_for_track, fn _, _ ->
      [%{id: "c-nai", front: "What does **Ναι** mean?", back: "Yes", hook: nil}]
    end)
  end

  test "today starts a story that has none, and reads it without writing" do
    greek_deck()
    expect(BotArmyTerrain.StoryStoreMock, :get, fn _tenant -> nil end)
    expect(BotArmyTerrain.StoryStoreMock, :put, 0, fn _, _ -> {:ok, %{}} end)

    assert {:noreply, _} = ask("terrain.story.today", %{"date" => "2026-11-14"})
  end

  test "a right choice saves the next scene and grades the scene's card" do
    greek_deck()
    expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> Story.start() end)

    expect(BotArmyTerrain.StoryStoreMock, :put, fn _tenant, progress ->
      assert progress.scene_id == "hangar"
      {:ok, progress}
    end)

    right = Enum.find_index(Story.scene("wake")["choice"]["options"], & &1["correct"])

    assert {:noreply, _} =
             ask("terrain.story.choose", %{
               "date" => "2026-11-14",
               "scene_id" => "wake",
               "option" => right
             })

    assert_received {:graded, %{"card_id" => "c-nai", "quality" => 3}}
  end

  test "a second choice after a passed scene saves and grades nothing" do
    progress = %{
      Story.start()
      | scene_id: "hangar",
        chosen_on: ~D[2026-11-14],
        last_outcome: %{"status" => "passed"}
    }

    expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> progress end)
    expect(BotArmyTerrain.StoryStoreMock, :put, 0, fn _, _ -> {:ok, %{}} end)

    assert {:noreply, _} =
             ask("terrain.story.choose", %{
               "date" => "2026-11-14",
               "scene_id" => "hangar",
               "option" => 0
             })

    refute_received {:graded, _}
  end

  test "the end of a chapter starts the next one" do
    ended = %{Story.start() | scene_id: "end", facts: %{"airlock_alarm" => true}}

    expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> ended end)

    expect(BotArmyTerrain.StoryStoreMock, :put, fn _tenant, progress ->
      assert progress.chapter == "ch2"
      assert progress.scene_id == "door"
      {:ok, progress}
    end)

    assert {:noreply, _} = ask("terrain.story.next", %{"date" => "2026-11-14"})
  end

  test "turning the last page queues the boundary's interstitials" do
    me = self()

    Application.put_env(:bot_army_terrain, :ads_producer, fn tenant, chapter ->
      send(me, {:produce_ads, tenant, chapter})
      {:ok, :queued}
    end)

    ended = %{Story.start() | scene_id: "end"}

    expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> ended end)
    expect(BotArmyTerrain.StoryStoreMock, :put, fn _, progress -> {:ok, progress} end)

    assert {:noreply, _} = ask("terrain.story.next", %{"date" => "2026-11-14"})
    assert_received {:produce_ads, _tenant, "ch1"}
  end

  test "at the end of the last published chapter, the writer is asked and the page says it is writing" do
    me = self()

    Application.put_env(:bot_army_terrain, :story_writer, fn tenant, chapter ->
      send(me, {:write_next, tenant, chapter})
      {:ok, :writing}
    end)

    ended = %{Story.start("ch2") | scene_id: "end"}

    expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> ended end)
    expect(BotArmyTerrain.StoryStoreMock, :put, 0, fn _, _ -> {:ok, %{}} end)

    assert {:noreply, _} = ask("terrain.story.today", %{"date" => "2026-11-14"})
    assert_received {:write_next, _tenant, "ch2"}
  end

  test "entering a chapter with no next one asks the writer while she reads" do
    me = self()

    Application.put_env(:bot_army_terrain, :story_writer, fn tenant, chapter ->
      send(me, {:write_next, tenant, chapter})
      {:ok, :queued}
    end)

    progress = Story.start("ch2")

    expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> progress end)
    expect(BotArmyTerrain.StoryStoreMock, :put, 0, fn _, _ -> {:ok, %{}} end)

    assert {:noreply, _} = ask("terrain.story.today", %{"date" => "2026-11-14"})
    assert_received {:write_next, _tenant, "ch2"}
  end

  test "the next page clears the outcome and saves the scene that follows" do
    greek_deck()

    progress = %{
      Story.start()
      | scene_id: "hangar",
        chosen_on: ~D[2026-11-14],
        last_outcome: %{"status" => "passed", "text" => "You did it."}
    }

    expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> progress end)

    expect(BotArmyTerrain.StoryStoreMock, :put, fn _tenant, saved ->
      assert saved.scene_id == "hangar"
      assert saved.chosen_on == nil
      assert saved.last_outcome == nil
      {:ok, saved}
    end)

    assert {:noreply, _} = ask("terrain.story.next", %{"date" => "2026-11-14"})
  end

  describe "interstitials" do
    @spot %{
      "id" => "ch1-trailer-ch2",
      "kind" => "trailer",
      "topic" => "The door decides the row.",
      "scope" => "terrain",
      "title" => "Next",
      "body" => "A body.",
      "boundary_key" => "chapter_end:ch1"
    }

    test "the end of a chapter carries the spot spots served, with the lesson the page reads" do
      Application.put_env(:bot_army_terrain, :serve_reply, @spot)
      expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> %{Story.start() | scene_id: "end"} end)

      assert {:noreply, _} = ask("terrain.story.today", %{"date" => "2026-11-14"})

      assert_received {:serve, _tenant, request}
      assert request["slot"] == "story_boundary"
      assert request["boundary_key"] == "chapter_end:ch1"
      assert request["kind_topics"]["trailer"] == [Story.chapter("ch2")["lesson"]]

      interstitial = reply_data()["body"]["interstitial"]
      assert interstitial["id"] == "ch1-trailer-ch2"
      assert interstitial["lesson"] == "The door decides the row."
      refute Map.has_key?(interstitial, "topic")
      refute Map.has_key?(interstitial, "scope")
    end

    test "the end of a chapter has no interstitial when spots serves nothing" do
      expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> %{Story.start() | scene_id: "end"} end)

      assert {:noreply, _} = ask("terrain.story.today", %{"date" => "2026-11-14"})

      assert_received {:serve, _tenant, _request}
      refute Map.has_key?(reply_data()["body"], "interstitial")
    end

    test "ads_enabled: false never asks spots for a chapter-end commercial" do
      Application.put_env(:bot_army_terrain, :ads_enabled, false)
      on_exit(fn -> Application.delete_env(:bot_army_terrain, :ads_enabled) end)
      Application.put_env(:bot_army_terrain, :serve_reply, @spot)
      expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> %{Story.start() | scene_id: "end"} end)

      assert {:noreply, _} = ask("terrain.story.today", %{"date" => "2026-11-14"})

      refute_received {:serve, _, _}
      refute Map.has_key?(reply_data()["body"], "interstitial")
    end

    test "the first scene of a chapter carries the recap spots served" do
      recap = %{@spot | "id" => "ch1-recap-ch2", "kind" => "recap", "topic" => "A lesson."}
      Application.put_env(:bot_army_terrain, :serve_reply, recap)
      expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> Story.start("ch2") end)

      assert {:noreply, _} = ask("terrain.story.today", %{"date" => "2026-11-14"})

      assert_received {:serve, _tenant, request}
      assert request["slot"] == "chapter_start"
      assert request["respect_silence"] == false

      interstitial = reply_data()["body"]["interstitial"]
      assert interstitial["kind"] == "recap"
      assert interstitial["lesson"] == "A lesson."
    end

    test "a scene with no spot has no interstitial" do
      expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> Story.start("ch2") end)

      assert {:noreply, _} = ask("terrain.story.today", %{"date" => "2026-11-14"})

      assert_received {:serve, _tenant, _request}
      refute Map.has_key?(reply_data()["body"], "interstitial")
    end

    test "a mid-chapter scene does not ask spots at all" do
      greek_deck()
      expect(BotArmyTerrain.StoryStoreMock, :get, fn _ -> Story.start() end)

      assert {:noreply, _} = ask("terrain.story.today", %{"date" => "2026-11-14"})

      refute_received {:serve, _, _}
      refute Map.has_key?(reply_data()["body"], "interstitial")
    end
  end
end
