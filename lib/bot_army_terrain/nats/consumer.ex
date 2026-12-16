defmodule BotArmyTerrain.NATS.Consumer do
  @moduledoc """
  NATS consumer for Terrain.

  Subscribes to:
  - bot.army.terrain.command.ingest — trigger ingestion (CSV, markdown, etc.)
  """

  use GenServer
  require Logger

  @version Mix.Project.config()[:version]
  @registry_heartbeat_ms 20_000

  @subjects [
    %{
      subject: "gossip.tavern.narrated",
      type: :request,
      description: "Narrate a gossip event to the tavern"
    },
    %{
      subject: "bot.army.terrain.command.ingest",
      type: :subscribe,
      description: "Ingest terrain data"
    },
    %{
      subject: "bot.army.terrain.command.import_cards",
      type: :subscribe,
      description: "Import cards"
    },
    %{
      subject: "bot.army.terrain.command.generate_cards",
      type: :subscribe,
      description: "Generate cards"
    },
    %{
      subject: "events.llm.response.parsed",
      type: :subscribe,
      description: "LLM response parsed"
    },
    %{
      subject: "events.llm.embedding.created",
      type: :subscribe,
      description: "LLM embedding created"
    },
    %{
      subject: "events.llm.completion.terrain.lesson_generation",
      type: :subscribe,
      description: "Lesson generation"
    },
    %{
      subject: "events.llm.completion.terrain.game_generation",
      type: :subscribe,
      description: "Game generation"
    },
    %{
      subject: "events.llm.completion.terrain.story_generation",
      type: :subscribe,
      description: "Story chapter generation"
    }
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    state = %{subscriptions: [], opts: opts, reconnect_attempt: 0}
    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case get_connection() do
      {:ok, conn} ->
        BotArmyLibraryRuntime.NATS.Connection.subscribe_to_status()
        subscribe(conn, state)

      {:error, _} ->
        schedule_reconnect(state)
    end
  end

  @impl true
  def handle_info({:msg, %{topic: topic, body: body} = msg}, state) do
    BotArmyLibraryRuntime.Tracing.with_consumer_span(topic, Map.get(msg, :headers, []), fn ->
      Logger.debug("Terrain received NATS: #{topic}")

      case decode(body) do
        {:ok, decoded} -> handle_command(topic, decoded)
        {:error, reason} -> Logger.warning("Terrain decode failed: #{inspect(reason)}")
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(:connect_retry, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    next_attempt = state.reconnect_attempt + 1
    delay = BotArmyLibraryRuntime.NATS.Connection.calculate_backoff(state.reconnect_attempt, 1000)

    Logger.warning(
      "Terrain disconnected from NATS, will reconnect in #{delay}ms (attempt #{next_attempt})"
    )

    Process.send_after(self(), :connect_retry, delay)
    {:noreply, %{state | subscriptions: [], reconnect_attempt: next_attempt}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Logger.info("Terrain reconnected to NATS, re-subscribing")
    {:noreply, %{state | reconnect_attempt: 0}, {:continue, :connect}}
  end

  @impl true
  def handle_info(:registry_heartbeat, state) do
    if state.subscriptions != [] do
      deployment_status =
        Application.get_env(:bot_army_terrain, :deployment_status, "experimental")

      register_with_retry("terrain", @subjects, @version, deployment_status, 0)
      Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
    end

    {:noreply, state}
  end

  defp get_connection do
    try do
      GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 5000)
    rescue
      _ -> {:error, :unavailable}
    catch
      :exit, _ -> {:error, :unavailable}
    end
  end

  defp subscribe(conn, state) do
    # Registry metadata and the subscription list were hand-duplicated, and a new subject could
    # be advertised without ever being subscribed. There is one list; this is it.
    subjects = @subjects |> Enum.map(& &1.subject) |> Enum.uniq()

    subs =
      Enum.map(subjects, fn subject ->
        case Gnat.sub(conn, self(), subject) do
          {:ok, sub} ->
            Logger.info("Terrain subscribed to #{subject}")
            sub

          {:error, reason} ->
            Logger.error("Terrain subscribe failed for #{subject}: #{inspect(reason)}")
            nil
        end
      end)
      |> Enum.reject(&is_nil/1)

    if subs != [] do
      deployment_status =
        Application.get_env(:bot_army_terrain, :deployment_status, "experimental")

      case register_with_retry("terrain", @subjects, @version, deployment_status, 0) do
        :ok ->
          Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
          {:noreply, %{state | subscriptions: subs}}

        :error ->
          Logger.error("Terrain failed to register with registry")
          schedule_reconnect(state)
      end
    else
      Logger.error("Terrain failed to subscribe to any subjects")
      schedule_reconnect(state)
    end
  end

  defp schedule_reconnect(state) do
    Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
    {:noreply, state}
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, map} -> {:ok, map}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  defp handle_command("bot.army.terrain.command.ingest", msg) do
    payload = msg["payload"] || msg
    path = payload["path_or_blob_ref"] || payload["path"]
    source_type = (payload["source_type"] || "csv") |> to_string() |> String.downcase()

    case source_type do
      "csv" when is_binary(path) and path != "" ->
        case BotArmyTerrain.Ingestion.IngestionWorker.ingest_csv(path) do
          {:ok, stats} -> Logger.info("Terrain ingest completed: #{inspect(stats)}")
          {:error, reason} -> Logger.error("Terrain ingest failed: #{inspect(reason)}")
        end

      "markdown" when is_binary(path) and path != "" ->
        # A 105-file import is seconds of file reads and database writes. It runs in a
        # task so the consumer keeps answering health and review while it works, and
        # the result lands in the log as a line an operator can grep for.
        resolved = resolve_lessons_path(path)

        Task.start(fn ->
          Logger.info("Terrain markdown ingest starting: #{resolved}")

          case BotArmyTerrain.Ingestion.MarkdownDirectoryImporter.import(resolved) do
            {:ok, stats} ->
              Logger.info("Terrain markdown ingest completed: #{inspect(stats)}")

            {:error, reason} ->
              Logger.error("Terrain markdown ingest failed: #{inspect(reason)}")
          end
        end)

      _ ->
        Logger.info("Terrain ingest: unsupported source_type=#{source_type} or missing path")
    end
  end

  # `/app/lessons` is the path lessons are addressed by in the fleet; it maps to the
  # configured root so the same command works on a laptop and in a release. An
  # absolute path is taken as given, because a PARA import names its own directory.
  defp resolve_lessons_path(path) do
    case path do
      "/app/lessons" ->
        configured_lessons_root()

      "/app/lessons/" <> suffix ->
        Path.join(configured_lessons_root(), suffix)

      absolute ->
        absolute
    end
  end

  defp configured_lessons_root do
    case System.get_env("TERRAIN_LESSONS_ROOT") do
      env_root when is_binary(env_root) and env_root != "" -> env_root
      _ -> "/etc/bot_army/lessons"
    end
  end

  defp handle_command("bot.army.terrain.command.import_cards", msg) do
    payload = msg["payload"] || msg
    path = payload["path"]

    case path do
      path when is_binary(path) and path != "" ->
        case BotArmyTerrain.Ingestion.CardImporter.import_csv(path) do
          {:ok, stats} -> Logger.info("Terrain card import completed: #{inspect(stats)}")
          {:error, reason} -> Logger.error("Terrain card import failed: #{inspect(reason)}")
        end

      _ ->
        Logger.info("Terrain card import: missing path")
    end
  end

  defp handle_command("bot.army.terrain.command.generate_cards", msg) do
    payload = msg["payload"] || msg
    path = payload["path"]
    text = payload["text"]
    track_name = payload["track_name"] || payload["track"] || "Default"
    model = payload["model"] || "haiku"

    result =
      cond do
        is_binary(path) and path != "" ->
          BotArmyTerrain.Ingestion.CardGenerator.generate_from_path(path,
            track_name: track_name,
            model: model
          )

        is_binary(text) and text != "" ->
          BotArmyTerrain.Ingestion.CardGenerator.generate_from_text(text,
            track_name: track_name,
            model: model
          )

        true ->
          {:error, :missing_path_or_text}
      end

    case result do
      {:ok, stats} -> Logger.info("Terrain card generation initiated: #{inspect(stats)}")
      {:error, reason} -> Logger.error("Terrain card generation failed: #{inspect(reason)}")
    end
  end

  defp handle_command("events.llm.response.parsed", msg) do
    case BotArmyTerrain.Handlers.LlmResponseHandler.handle_parsed(msg) do
      :ignore -> :ok
      _ -> :ok
    end
  end

  defp handle_command("events.llm.embedding.created", msg) do
    payload = msg["payload"] || %{}

    cond do
      payload["lesson_id"] ->
        BotArmyTerrain.Handlers.LessonEmbeddingHandler.handle_embedding(msg)

      payload["card_id"] ->
        BotArmyTerrain.Handlers.CardEmbeddingHandler.handle_embedding(msg)

      payload["chunk_id"] ->
        embedding = payload["embedding"]
        chunk_id = payload["chunk_id"]

        case BotArmyTerrain.ChunkStore.update_embedding(chunk_id, embedding) do
          {:ok, _chunk} ->
            Logger.debug("Updated embedding for chunk #{chunk_id}")

          {:error, reason} ->
            Logger.warning("Failed to update embedding for chunk #{chunk_id}: #{inspect(reason)}")
        end

      true ->
        Logger.warning("Unknown embedding type in payload")
    end

    :ok
  end

  defp handle_command("events.llm.completion.terrain.lesson_generation", msg) do
    BotArmyTerrain.Handlers.LessonCompletionHandler.handle_completion(msg)
    :ok
  end

  defp handle_command("events.llm.completion.terrain.game_generation", msg) do
    BotArmyTerrain.Handlers.GameCompletionHandler.handle_completion(msg)
    :ok
  end

  defp handle_command("events.llm.completion.terrain.story_generation", msg) do
    BotArmyTerrain.StoryWriter.complete(msg)
    :ok
  end

  defp handle_command(_topic, _msg), do: :ok

  # Private functions

  defp register_with_retry(_bot, _subjects, _version, _status, attempts) when attempts > 3 do
    :error
  end

  defp register_with_retry(bot, subjects, version, status, attempts) do
    BotArmyLibraryRuntime.Registry.register(bot, subjects, version, status)
    :ok
  rescue
    _e ->
      Process.sleep(100 * (attempts + 1))
      register_with_retry(bot, subjects, version, status, attempts + 1)
  end
end
