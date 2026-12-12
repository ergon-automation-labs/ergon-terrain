defmodule BotArmyTerrain.NATS.RequestHandlerLessonsTest do
  @moduledoc """
  The reading door: `terrain.lesson.list` and `terrain.lesson.get`.

  These two subjects are what `/learn` reads once the lesson markdown in PARA has been
  imported. The page navigates subject → lesson → deck, so a listing has to answer
  *which subject* and *which position*, and a read has to hand back the file as written —
  frontmatter, `---` slide rules and all — because the page parses those itself.

  Asserted without a database: the handler reads lessons and chunks through the same
  `Application.get_env/3` seam cards use, and the fakes below are the stores. The reply
  is read off a fake Gnat process, the way the story tests read theirs.
  """

  use ExUnit.Case
  @moduletag :nats

  alias BotArmyTerrain.NATS.RequestHandler

  @track "11111111-1111-1111-1111-111111111111"
  @lesson "22222222-2222-2222-2222-222222222222"

  # --- the two fakes a lesson read needs ------------------------------------

  defmodule FakeLessonStore do
    @moduledoc false
    def list_lessons_with_chunk(_tenant, opts) do
      send(self(), {:asked, opts})

      # Deliberately out of order: the door sorts.
      [
        pair("0003-the-last-one", 3, "The last one"),
        pair("0001-the-first-one", 1, "The first one")
      ]
    end

    # `terrain.lesson.get` looks a lesson up by the chunk it points at.
    def get_lesson_by_chunk(_tenant, _chunk_id) do
      {lesson, _chunk} = pair("0001-the-first-one", 1, "The first one")
      lesson
    end

    defp pair(source_path, order, title) do
      {
        # Every field `terrain.lesson.get` reads, because the real row is a struct and
        # a fake missing one raises where a lesson would have answered.
        %{
          chunk_id: "22222222-2222-2222-2222-222222222222",
          track_id: "11111111-1111-1111-1111-111111111111",
          title: title,
          explanation: "body of #{title}",
          external_link: nil,
          difficulty: 2,
          generated_at: ~U[2026-12-11 00:00:00Z],
          quiz_question: nil,
          quiz_options: nil,
          quiz_correct_index: nil,
          quiz_questions: nil,
          host_intro: nil,
          host_correct: nil,
          host_wrong: nil,
          npc_players: nil
        },
        %{
          content: "---\ntitle: #{title}\n---\n\n# #{title}\n",
          metadata: %{"subject" => "Basics", "order" => order, "minutes" => 7},
          source_path: "projects/terrain_lessons/basics/#{source_path}.md"
        }
      }
    end
  end

  defmodule FakeChunkStore do
    @moduledoc false
    def get(_tenant, _id) do
      %{
        content:
          "---\nsubject: basics\n---\n\n# The first one\n\nfirst slide\n---\nsecond slide\n",
        metadata: %{"subject" => "basics", "order" => 1, "minutes" => 7},
        source_path: "projects/terrain_lessons/basics/0001-the-first-one.md"
      }
    end
  end

  # The handler publishes through the runtime's connection; point it at this process.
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
    Application.put_env(:bot_army_terrain, :lesson_store, FakeLessonStore)
    Application.put_env(:bot_army_terrain, :chunk_store, FakeChunkStore)

    gnat = start_supervised!({FakeGnat, me})
    connection = BotArmyLibraryRuntime.NATS.Connection
    original = :sys.get_state(connection).connection
    :sys.replace_state(connection, &%{&1 | connection: gnat})

    on_exit(fn ->
      :sys.replace_state(connection, &%{&1 | connection: original})
      Application.delete_env(:bot_army_terrain, :lesson_store)
      Application.delete_env(:bot_army_terrain, :chunk_store)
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

  describe "terrain.lesson.list" do
    test "answers the table of contents, in the subject's own order" do
      ask("terrain.lesson.list", %{})
      lessons = reply_data()["lessons"]

      assert Enum.map(lessons, & &1["title"]) == ["The first one", "The last one"]
      assert Enum.map(lessons, & &1["order"]) == [1, 3]
      assert Enum.all?(lessons, &(&1["subject"] == "Basics"))
      assert Enum.all?(lessons, &(&1["track_id"] == @track))
      assert Enum.all?(lessons, &(&1["minutes"] == 7))
    end

    test "carries the body by default and leaves it out when the caller asks" do
      ask("terrain.lesson.list", %{})
      assert [%{"explanation" => "body of The first one"} | _] = reply_data()["lessons"]

      ask("terrain.lesson.list", %{"include_explanation" => false})

      refute Enum.any?(reply_data()["lessons"], &Map.has_key?(&1, "explanation"))
    end

    test "passes a track filter through to the store" do
      ask("terrain.lesson.list", %{"track_id" => @track})
      _lessons = reply_data()["lessons"]

      assert_received {:asked, opts}
      assert opts[:track_id] == @track
    end
  end

  describe "terrain.lesson.get" do
    test "hands back the file as written, next to the parsed body" do
      ask("terrain.lesson.get", %{"chunk_id" => @lesson})
      data = reply_data()

      assert data["content"] =~ "---\nsubject: basics"
      assert data["content"] =~ "---\nsecond slide"
      assert data["explanation"] == "body of The first one"
      assert data["source_path"] == "projects/terrain_lessons/basics/0001-the-first-one.md"
      assert data["metadata"]["minutes"] == 7
    end
  end
end
