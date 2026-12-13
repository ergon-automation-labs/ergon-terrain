defmodule BotArmyTerrain.NATS.RequestHandler do
  @moduledoc """
  NATS request/reply handler for terrain surface queries.

  Handles:
  - terrain.tracks.list → {tracks: [...]}
  - terrain.cards.due → {cards, due, total, next_at} for one deck or all of them
  - terrain.review.submit → fire-and-forget
  - terrain.lesson.generation.request → {queued: true}
  """

  use GenServer
  require Logger

  alias BotArmyLibraryRuntime.NATS.Requirements
  alias BotArmyTerrain.{TrackStore, CardStore, Handlers.SessionHandler}

  @reconnect_delay_ms 5000
  @registry_heartbeat_ms 20_000
  @version Mix.Project.config()[:version]

  # What each door cannot answer without — one row per subject, and the row is what both the
  # refusal and the advertised `required:` come from, so the two cannot disagree.
  #
  # A row holds only fields this door already refused to work without, or answered a question it
  # could not have understood: `terrain.game.status` with no `track_id` used to answer
  # `"status": "not_generated"`, which reads as "this deck has no game" when the truth was "you
  # named no deck". `[]` is a real row — it says the door takes no field it cannot default.
  #
  # `terrain.story.choose` is `[]` on purpose: its payload is a *choice* (a `gate` index, or a
  # `scene_id` with an `option`), and a table of conjunctions cannot say "one of these". The
  # handler's own sentence is the better answer there.
  @requires %{
    "terrain.tracks.list" => [],
    "terrain.tracks.import" => ["path"],
    "terrain.track.import" => ["path"],
    "terrain.cards.due" => [],
    "terrain.tip.today" => [],
    "terrain.story.today" => [],
    "terrain.story.choose" => [],
    "terrain.story.next" => [],
    "terrain.ad.event" => ["creative_id", "kind", "boundary_key"],
    "terrain.pitch.today" => ["projects"],
    "terrain.pitch.record" => ["project_id"],
    "terrain.cards.list" => [],
    "terrain.cards.create" => ["track_id"],
    "terrain.cards.update" => ["card_id"],
    "terrain.cards.delete" => ["card_id"],
    "terrain.cards.restore" => ["card_id"],
    "terrain.tracks.create" => ["name"],
    "terrain.tracks.update" => ["track_id"],
    "terrain.review.submit" => ["card_id", "quality"],
    "terrain.session.start" => ["track_id"],
    "terrain.session.end" => ["session_id"],
    "terrain.session.stats" => ["session_id"],
    "terrain.cards.similar" => ["card_id"],
    "terrain.lesson.generation.request" => ["chunk_id", "chunk_title", "chunk_content"],
    "terrain.lesson.get" => ["chunk_id"],
    "terrain.lesson.list" => [],
    "terrain.game.generate" => ["track_id"],
    "terrain.game.status" => ["track_id"],
    "terrain.game.get" => ["track_id"],
    "terrain.system.srs_signal" => []
  }

  @doc "The fields a subject cannot answer without. `[]` for a subject that takes none."
  def required_fields(subject), do: Requirements.required(@requires, subject)

  @subjects [
    %{subject: "terrain.tracks.list", type: :request_reply, description: "List all tracks"},
    %{subject: "terrain.tracks.import", type: :request_reply, description: "Import track"},
    %{
      subject: "terrain.track.import",
      type: :request_reply,
      description: "Import track (singular)"
    },
    %{subject: "terrain.cards.due", type: :request_reply, description: "List due cards"},
    %{
      subject: "terrain.story.today",
      type: :request_reply,
      description: "This morning's story scene, recall gate, or outcome"
    },
    %{
      subject: "terrain.story.choose",
      type: :request_reply,
      description: "Make the scene's choice (option) or answer the recall gate (gate)"
    },
    %{
      subject: "terrain.story.next",
      type: :request_reply,
      description: "Turn the page after a passed scene, without waiting for tomorrow"
    },
    %{
      subject: "terrain.ad.event",
      type: :request_reply,
      description: "Record an interstitial impression, skip, answer, or start"
    },
    %{
      subject: "terrain.pitch.today",
      type: :request_reply,
      description: "One purpose spot (or one why question) for a project the panel holds"
    },
    %{
      subject: "terrain.pitch.record",
      type: :request_reply,
      description: "Record a purpose spot's shown/start/snooze/retire/why event"
    },
    %{
      subject: "terrain.tip.today",
      type: :request_reply,
      description: "One card from one deck for this morning, with the words to tell it in"
    },
    %{
      subject: "terrain.cards.list",
      type: :request_reply,
      description:
        "List every card on a deck, or on every deck when no track is named (management)"
    },
    %{
      subject: "terrain.cards.create",
      type: :request_reply,
      description: "Add one card to a deck (management)"
    },
    %{
      subject: "terrain.cards.update",
      type: :request_reply,
      description: "Edit one card's front or back (management)"
    },
    %{
      subject: "terrain.cards.delete",
      type: :request_reply,
      description: "Remove one card from a deck (management; reversible)"
    },
    %{
      subject: "terrain.cards.restore",
      type: :request_reply,
      description: "Put a removed card back on its deck (management undo)"
    },
    %{
      subject: "terrain.tracks.create",
      type: :request_reply,
      description: "Create a deck (management)"
    },
    %{
      subject: "terrain.tracks.update",
      type: :request_reply,
      description: "Rename a deck or change its description (management)"
    },
    %{subject: "terrain.review.submit", type: :request_reply, description: "Submit review"},
    %{
      subject: "terrain.session.start",
      type: :request_reply,
      description: "Start review session"
    },
    %{subject: "terrain.session.end", type: :request_reply, description: "End review session"},
    %{subject: "terrain.session.stats", type: :request_reply, description: "Get session stats"},
    %{subject: "terrain.cards.similar", type: :request_reply, description: "Find similar cards"},
    %{
      subject: "terrain.lesson.generation.request",
      type: :request_reply,
      description: "Request lesson generation"
    },
    %{subject: "terrain.lesson.get", type: :request_reply, description: "Get lesson"},
    %{subject: "terrain.lesson.list", type: :request_reply, description: "List lessons"},
    %{subject: "terrain.game.generate", type: :request_reply, description: "Generate game"},
    %{subject: "terrain.game.status", type: :request_reply, description: "Get game status"},
    %{subject: "terrain.game.get", type: :request_reply, description: "Get game data"},
    %{
      subject: "terrain.system.srs_signal",
      type: :request_reply,
      description: "System-wide SM-2 signal for retry confidence"
    }
  ]

  # A subject with no row, or a row with no subject, is a compile error. The table is the door's
  # contract and `@subjects` is the door's registry; if they can drift, one of them is a lie.
  subjects_without_row = Enum.map(@subjects, & &1.subject) -- Map.keys(@requires)
  rows_without_subject = Map.keys(@requires) -- Enum.map(@subjects, & &1.subject)

  if subjects_without_row != [] or rows_without_subject != [] do
    raise """
    @requires and @subjects disagree in #{__MODULE__}:
      subjects with no row: #{inspect(subjects_without_row)}
      rows with no subject: #{inspect(rows_without_subject)}
    """
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    state = %{subscriptions: [], opts: opts}
    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case get_connection() do
      {:ok, conn} ->
        BotArmyLibraryRuntime.Health.Responder.register_subjects(subjects())
        subscribe(conn, state)

      {:error, _} ->
        schedule_reconnect(state)
    end
  end

  @impl true
  def handle_info({:msg, %{topic: topic, body: body, reply_to: reply_to} = msg}, state) do
    Logger.debug("Terrain RequestHandler: #{topic}")
    remember_sender(msg)

    case decode(body) do
      {:ok, msg} ->
        send_reply(state, reply_to, answer(topic, msg))

      {:error, reason} ->
        Logger.warning("Terrain decode failed: #{inspect(reason)}")
    end

    {:noreply, state}
  end

  # One bad read is a refused read, never a dead handler.
  #
  # A raise inside a `handle_request/2` clause takes the whole RequestHandler down with it —
  # every registered read on this bot, not just the one that was asked. That has now happened
  # twice for the same reason (a clause calling a store with the wrong arity:
  # `terrain.game.get` with a nil track, and `terrain.session.stats` with one argument where
  # the store takes two), and both times the symptom on the far side was not an error but
  # **silence**: a request/reply with a dead handler simply times out. So the crash is caught
  # here, logged with its stacktrace, and answered as a refusal the caller can show.
  @doc """
  Answer one request, as a JSON binary.

  `handle_info/2` is the transport; this is the door. It is public so a test can ask it a
  question without a broker, which is how the contract below is checked.
  """
  def answer(topic, msg) do
    # The contract is checked before the door, so no clause can forget it and no two doors can
    # answer the same gap in different words.
    case Requirements.check(@requires, topic, msg) do
      :ok ->
        handle_request(topic, msg)

      {:missing, required, missing} ->
        Requirements.refuse(topic, required, missing)

      # A topic with no row is not one of @subjects; `handle_request/2`'s catch-all refuses it as
      # `unknown_topic`, which is the answer this bot has always given. The test below is what
      # keeps the table and the registry the same set.
      :unknown_subject ->
        handle_request(topic, msg)
    end
  rescue
    error ->
      Logger.error(
        "Terrain request #{topic} raised: #{Exception.message(error)}\n" <>
          Exception.format_stacktrace(__STACKTRACE__)
      )

      BotArmyLibraryRuntime.NATS.Reply.error(
        "this read failed inside the bot",
        :request_failed
      )
  end

  @impl true
  def handle_info({:msg, %{topic: topic, body: body} = msg}, state) do
    Logger.debug("Terrain RequestHandler (no reply): #{topic}")
    remember_sender(msg)

    case decode(body) do
      {:ok, msg} -> handle_event(topic, msg)
      {:error, reason} -> Logger.warning("Terrain decode failed: #{inspect(reason)}")
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(:connect_retry, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(:registry_heartbeat, state) do
    if state.subscriptions != [] do
      register_with_registry()
      Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
    end

    {:noreply, state}
  end

  # `@subjects` is the registry (subject, type, description); `@requires` is the contract. Both
  # are advertised together, so `bot.terrain.subjects` says what a door needs to be asked.
  @doc "The doors this bot answers, each with the fields it cannot answer without."
  def subjects do
    Enum.map(@subjects, &Map.put(&1, :required, required_fields(&1.subject)))
  end

  # This bot subscribes through `Gnat.sub`, so Gnat hands the message straight to this process
  # and the library's traced consumer never sees it. Without this, every refusal said
  # `origin: null` about a caller that had named itself in `x-source-bot` — measured on mini at
  # 0.13.2, 2026-12-13: `terrain.tracks.import {}` answered
  # `{"origin":{"bot":null,"node":null}}` to a request sent with the header set.
  #
  # `remember/1` writes `%{bot: nil, node: nil}` for a message with no headers, so a long-lived
  # handler cannot attribute one caller's name to the next request.
  defp remember_sender(msg) do
    BotArmyLibraryRuntime.Correlation.remember(Map.get(msg, :headers))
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
    # The registry list above is the one source of truth: there used to be a second, hand-kept
    # list here, and a new subject could be registered without ever being subscribed (which is
    # exactly what happened to `terrain.ad.event` on 0.9.0).
    subscriptions = Enum.map(@subjects, & &1.subject)

    # Same as the event handler: no `:nats, :connected` clause, so the
    # Connection must own the re-subscription. Registering the subjects against
    # this pid is what survives a replaced Gnat link.
    :ok = BotArmyLibraryRuntime.NATS.Connection.subscribe(subscriptions)
    Logger.info("Terrain subscribed to #{length(subscriptions)} subjects")
    results = subscriptions

    if Enum.all?(results, &(&1 != nil)) do
      register_with_registry()
      Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
      {:noreply, %{state | subscriptions: results}}
    else
      schedule_reconnect(state)
    end
  end

  defp register_with_registry(attempts \\ 0)

  defp register_with_registry(attempts) when attempts > 3 do
    Logger.error("Terrain failed to register with registry")
    :error
  end

  defp register_with_registry(attempts) do
    deployment_status = Application.get_env(:bot_army_terrain, :deployment_status, "experimental")

    BotArmyLibraryRuntime.Registry.register("terrain", subjects(), @version, deployment_status)

    :ok
  rescue
    _e ->
      Process.sleep(100 * (attempts + 1))
      register_with_registry(attempts + 1)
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

  defp handle_request("terrain.tracks.list", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    tracks = TrackStore.list_tracks(status: "active")

    track_list =
      Enum.map(tracks, fn track ->
        cards_due = CardStore.count_due_cards(tenant_id, track.id)

        %{
          "id" => track.id,
          "name" => track.name,
          "card_count" => track.card_count || 0,
          "chunk_count" => track.chunk_count || 0,
          "cards_due" => cards_due || 0,
          "status" => track.status,
          "last_reviewed_at" => track.updated_at && DateTime.to_iso8601(track.updated_at)
        }
      end)

    BotArmyLibraryRuntime.NATS.Reply.ok(%{"tracks" => track_list})
  end

  defp handle_request("terrain.tracks.import", msg) do
    # A payload with no path never reaches this clause: the door refused it above, by name.
    path = msg["path"]
    resolved_path = resolve_import_path(path)

    cond do
      not is_binary(path) ->
        BotArmyLibraryRuntime.NATS.Reply.error("path must be a string", :invalid_path)

      not File.exists?(resolved_path) ->
        BotArmyLibraryRuntime.NATS.Reply.error(
          "file not found: #{resolved_path}",
          :file_not_found
        )

      File.dir?(resolved_path) ->
        # Queue directory import asynchronously to avoid blocking RequestHandler
        _task =
          Task.start(fn ->
            case BotArmyTerrain.Ingestion.LessonDirectoryImporter.import_directory(resolved_path) do
              {:ok, result} ->
                Logger.info(
                  "Track import queued: #{path} → #{result.tracks_imported} tracks, #{result.lessons_imported} lessons"
                )

              {:error, reason} ->
                Logger.error("Track import failed: #{path} → #{inspect(reason)}")
            end
          end)

        BotArmyLibraryRuntime.NATS.Reply.ok(%{
          "status" => "queued",
          "requested_path" => path,
          "resolved_path" => resolved_path,
          "message" => "Track import queued for background processing"
        })

      true ->
        # Queue file import asynchronously to avoid blocking RequestHandler
        _task =
          Task.start(fn ->
            case BotArmyTerrain.Ingestion.YamlImporter.import_file(resolved_path) do
              {:ok, result} ->
                Logger.info(
                  "Track import completed: #{path} → #{result.track}, #{result.chunks_imported} chunks"
                )

              {:error, reason} ->
                Logger.error("Track import failed: #{path} → #{inspect(reason)}")
            end
          end)

        BotArmyLibraryRuntime.NATS.Reply.ok(%{
          "status" => "queued",
          "requested_path" => path,
          "resolved_path" => resolved_path,
          "message" => "Track import queued for background processing"
        })
    end
  end

  defp handle_request("terrain.track.import", msg) do
    # Alias for terrain.tracks.import (singular form)
    handle_request("terrain.tracks.import", msg)
  end

  # `list_due_cards/3` is tenant-scoped and takes the tenant *first*. This clause used to
  # call `list_due_cards(track_id, limit: 20)`, which matched the default-argument arity
  # and put the track where the tenant belongs and `[limit: 20]` where the track belongs —
  # so every call to this subject raised inside the query builder rather than answering.
  # Nothing called it until the maid's panel did (2026-10-26), which is why the defect
  # survived: no test exercised the clause either. The store is read through the app env
  # now, like every other handler here, so the clause can be tested without a database.
  # A payload with no track is the review page's question — "what does the schedule want
  # now" — and it is answered across every deck. A payload with a track is one deck's queue.
  # Both replies carry the same four keys, so the page parses one shape: `cards` (the queue),
  # `due` (how much of the deck is due), `total` (how big the deck is) and `next_at` (when the
  # next card comes back, so an empty page can say when to return rather than nothing).
  defp handle_request("terrain.cards.due", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    track_id = msg["track_id"]
    store = card_store()

    {cards, summary} =
      if track_id do
        rows =
          store.list_due_cards(tenant_id, track_id, limit: 20)
          |> Enum.map(&{&1, nil})

        {rows, store.deck_summary(tenant_id, track_id)}
      else
        # The nil is passed rather than defaulted: a mock can only answer a callback's
        # declared arity, and `deck_summary/1` is a defaulted head, not a callback.
        {store.list_due_cards_across(tenant_id, limit: 20), store.deck_summary(tenant_id, nil)}
      end

    card_list =
      Enum.map(cards, fn {card, track_name} ->
        %{
          "id" => card.id,
          "front" => card.front,
          "back" => card.back,
          "hook" => card.hook,
          "track_id" => card.track_id,
          "track_name" => track_name
        }
      end)

    BotArmyLibraryRuntime.NATS.Reply.ok(%{
      "cards" => card_list,
      "due" => summary.due,
      "total" => summary.total,
      "next_at" => summary.next_at && DateTime.to_iso8601(summary.next_at)
    })
  end

  # The tip of the day. Every deck is read, the choice is `Tip.choose/4`'s, and the reply
  # carries the card and the words it is told in. `date` and `since` are the caller's day: a
  # page in Denver has a different morning from UTC, and only the page knows which one it is.
  defp handle_request("terrain.tip.today", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    now = DateTime.utc_now()

    with {:ok, date} <- tip_date(msg["date"], now),
         {:ok, since} <- tip_since(msg["since"], date) do
      decks =
        track_store().list_tracks(status: "active")
        |> Enum.map(fn track ->
          {track, card_store().list_cards_for_track(tenant_id, track.id)}
        end)

      tip =
        case BotArmyTerrain.Tip.choose(decks, date, since, now) do
          nil ->
            nil

          %{track: track, card: card, answered: answered} ->
            %{
              "card_id" => card.id,
              "track_id" => track.id,
              "track" => track.name,
              "front" => card.front,
              "back" => card.back,
              "hook" => Map.get(card, :hook),
              "answered" => answered
            }
        end

      BotArmyLibraryRuntime.NATS.Reply.ok(%{
        "date" => Date.to_iso8601(date),
        "decks" => Enum.count(decks, fn {_t, cards} -> cards != [] end),
        "tip" => tip,
        "voice" => BotArmyTerrain.Tip.voice(date)
      })
    else
      {:error, field} ->
        BotArmyLibraryRuntime.NATS.Reply.error("#{field} is not a valid date", :invalid_date)
    end
  end

  # The morning story (`BotArmyTerrain.Story`). Progress lives in `story_store`; every choice is
  # a card, and its grade goes through the same review path a deck press does.
  defp handle_request("terrain.story.today", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)

    with {:ok, date} <- tip_date(msg["date"], DateTime.utc_now()) do
      progress = story_store().get(tenant_id) || BotArmyTerrain.Story.start()
      BotArmyLibraryRuntime.NATS.Reply.ok(story_reply(tenant_id, progress, date))
    else
      {:error, field} ->
        BotArmyLibraryRuntime.NATS.Reply.error("#{field} is not a valid date", :invalid_date)
    end
  end

  defp handle_request("terrain.story.choose", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)

    with {:ok, date} <- tip_date(msg["date"], DateTime.utc_now()),
         progress = story_store().get(tenant_id) || BotArmyTerrain.Story.start(),
         {:ok, progress, grade} <- story_step(tenant_id, progress, msg, date),
         {:ok, progress} <- story_store().put(tenant_id, progress) do
      grade_story_card(tenant_id, grade)
      BotArmyLibraryRuntime.NATS.Reply.ok(story_reply(tenant_id, progress, date))
    else
      {:error, reason} ->
        BotArmyLibraryRuntime.NATS.Reply.error(story_error(reason), :story_refused)
    end
  end

  defp handle_request("terrain.story.next", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)

    with {:ok, date} <- tip_date(msg["date"], DateTime.utc_now()),
         previous = story_store().get(tenant_id) || BotArmyTerrain.Story.start(),
         {:ok, progress} <- BotArmyTerrain.Story.next(previous, date),
         {:ok, progress} <- story_store().put(tenant_id, progress) do
      maybe_produce_ads(tenant_id, previous, progress)
      BotArmyLibraryRuntime.NATS.Reply.ok(story_reply(tenant_id, progress, date))
    else
      {:error, reason} ->
        BotArmyLibraryRuntime.NATS.Reply.error(story_error(reason), :story_refused)
    end
  end

  # The story's interstitials report back the two things the page knows: that the card was
  # actually drawn, and that she skipped it. The write is idempotent at the boundary, so a
  # refresh cannot inflate an impression, and a skip is recorded before the card is retired.
  defp handle_request("terrain.ad.event", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)

    with {:ok, creative_id} <- required_string(msg["creative_id"], :missing_creative_id),
         {:ok, kind} <- ad_kind(msg["kind"]),
         {:ok, boundary_key} <- required_string(msg["boundary_key"], :missing_boundary_key),
         {:ok, date} <- tip_date(msg["date"], DateTime.utc_now()),
         {:ok, recorded} <-
           spots_client().record_event(tenant_id, %{
             "creative_id" => creative_id,
             "kind" => kind,
             "boundary_key" => boundary_key,
             "date" => Date.to_iso8601(date),
             "image" => ad_image(msg["image"])
           }) do
      BotArmyLibraryRuntime.NATS.Reply.ok(%{"event" => recorded})
    else
      {:error, reason} ->
        BotArmyLibraryRuntime.NATS.Reply.error(ad_event_error(reason), ad_event_code(reason))
    end
  rescue
    _ -> BotArmyLibraryRuntime.NATS.Reply.error("the event could not be saved", :ad_event_refused)
  end

  # The purpose spots (`BotArmyTerrain.Pitch`). The panel already holds the projects, so the
  # read takes them as given rather than making this bot reach the GTD bot on the hot path.
  # A spot is chosen from the project's next action, never from how overdue it is.
  defp handle_request("terrain.pitch.today", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)

    case msg["projects"] do
      projects when is_list(projects) ->
        states =
          tenant_id
          |> pitch_store().all()
          |> Map.new(&{&1.project_id, &1})

        now = DateTime.utc_now()
        today = pitch_date(msg, now)

        BotArmyLibraryRuntime.NATS.Reply.ok(%{
          "pitch" => BotArmyTerrain.Pitch.pick(projects, states, now, today)
        })

      _other ->
        BotArmyLibraryRuntime.NATS.Reply.error("projects must be a list", :invalid_projects)
    end
  end

  defp handle_request("terrain.pitch.record", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    project_id = msg["project_id"]
    now = DateTime.utc_now()

    with true <- (is_binary(project_id) and project_id != "") || {:error, :missing_project_id},
         state = pitch_store().get(tenant_id, project_id),
         {:ok, attrs} <- pitch_attrs(msg, state, now),
         {:ok, saved} <- pitch_store().put(tenant_id, project_id, attrs) do
      BotArmyLibraryRuntime.NATS.Reply.ok(%{"pitch" => saved})
    else
      {:error, reason} ->
        BotArmyLibraryRuntime.NATS.Reply.error(pitch_error(reason), pitch_code(reason))
    end
  end

  # ── the management door (2026-10-26) ────────────────────────────────────────────────────────
  #
  # Her question was "how do I manage collections and decks?", and the answer was "you cannot":
  # `CardStore` has had `create_card`/`update_card`/`delete_card` since the beginning and nothing
  # exposed them, a track's name was write-once (`get_or_create_track_by_name/2` looks a name up
  # and returns it), and the only way to add a card was to import a file that already lived on
  # this host. These six subjects are the door: a deck and the cards in it, read and written one
  # card at a time.
  #
  # They are *material*, not learning. A grade stays the review subjects above; these change what
  # there is to grade. Every one is tenant-scoped the same way the reads are, because the tenant
  # is what keeps one house's deck out of another's.

  # Two questions, one subject. A payload naming a deck is the editing page's question
  # ("what is on this deck"); a payload naming none is the deck's ("what does this bot
  # hold"). The second used to be refused, which made `terrain.cards.list` unable to answer
  # the question its own name asks — and the review page's read (`cards.due`) had already
  # settled the same case the other way: no track means every deck.
  defp handle_request("terrain.cards.list", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)

    case msg["track_id"] do
      track_id when is_binary(track_id) and track_id != "" ->
        case Ecto.UUID.cast(track_id) do
          {:ok, _uuid} ->
            cards = card_store().list_cards_for_track(tenant_id, track_id)

            BotArmyLibraryRuntime.NATS.Reply.ok(%{"cards" => Enum.map(cards, &card_row/1)})

          :error ->
            # A string that is not an id is a caller's mistake, not a read to attempt: the
            # query would raise on the cast and the rescue would report "this read failed
            # inside the bot", which blames the wrong side.
            BotArmyLibraryRuntime.NATS.Reply.error(
              "track_id is not a UUID: #{track_id}",
              :invalid_track_id
            )
        end

      _no_track ->
        cards = card_store().list_cards(tenant_id, [])

        BotArmyLibraryRuntime.NATS.Reply.ok(%{
          "cards" => Enum.map(cards, &card_row/1),
          "total" => length(cards)
        })
    end
  end

  defp handle_request("terrain.cards.create", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    track_id = msg["track_id"]

    cond do
      # Absent or blank is the door's sentence (`missing_fields`); a number or a map is this one.
      not is_binary(track_id) ->
        BotArmyLibraryRuntime.NATS.Reply.error("track_id must be a string", :invalid_track_id)

      is_nil(track_store().get_track(track_id)) ->
        BotArmyLibraryRuntime.NATS.Reply.error("there is no deck with that id", :track_not_found)

      true ->
        attrs = %{
          track_id: track_id,
          front: blank_to_nil(msg["front"]),
          back: blank_to_nil(msg["back"]),
          hook: blank_to_nil(msg["hook"]),
          card_type: msg["card_type"] || "basic"
        }

        case card_store().create_card(tenant_id, attrs) do
          {:ok, card} ->
            track_store().update_card_count_from_store(tenant_id, track_id)
            BotArmyLibraryRuntime.NATS.Reply.ok(%{"card" => card_row(card)})

          {:error, changeset} ->
            BotArmyLibraryRuntime.NATS.Reply.error(card_sentence(changeset), :card_refused)
        end
    end
  end

  defp handle_request("terrain.cards.update", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)

    with {:ok, card} <- find_card(tenant_id, msg["card_id"]) do
      attrs =
        %{}
        |> put_present("front", msg["front"])
        |> put_present("back", msg["back"])
        |> put_present("hook", msg["hook"])
        |> put_present("card_type", msg["card_type"])

      case card_store().update_card(tenant_id, card, attrs) do
        {:ok, card} ->
          BotArmyLibraryRuntime.NATS.Reply.ok(%{"card" => card_row(card)})

        {:error, changeset} ->
          BotArmyLibraryRuntime.NATS.Reply.error(card_sentence(changeset), :card_refused)
      end
    else
      {:error, :not_found} ->
        BotArmyLibraryRuntime.NATS.Reply.error("there is no card with that id", :card_not_found)
    end
  end

  defp handle_request("terrain.cards.delete", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)

    with {:ok, card} <- find_card(tenant_id, msg["card_id"]),
         {:ok, _deleted} <- card_store().delete_card(card.id) do
      track_store().update_card_count_from_store(tenant_id, card.track_id)
      BotArmyLibraryRuntime.NATS.Reply.ok(%{"deleted" => true, "id" => card.id})
    else
      {:error, :not_found} ->
        BotArmyLibraryRuntime.NATS.Reply.error("there is no card with that id", :card_not_found)

      {:error, reason} ->
        BotArmyLibraryRuntime.NATS.Reply.error(
          "the card could not be removed (#{inspect(reason)})",
          :card_not_removed
        )
    end
  end

  # The undo the page draws after a removal. A card that was never removed is not an error: the
  # answer is the card, because "it is on the deck" is what she asked for either way.
  defp handle_request("terrain.cards.restore", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)

    case card_store().restore_card(tenant_id, msg["card_id"]) do
      {:ok, card} ->
        track_store().update_card_count_from_store(tenant_id, card.track_id)
        BotArmyLibraryRuntime.NATS.Reply.ok(%{"card" => card_row(card), "restored" => true})

      {:error, :not_found} ->
        BotArmyLibraryRuntime.NATS.Reply.error("there is no card with that id", :card_not_found)

      {:error, changeset} ->
        BotArmyLibraryRuntime.NATS.Reply.error(card_sentence(changeset), :card_not_restored)
    end
  end

  defp handle_request("terrain.tracks.create", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    name = msg["name"] |> to_string() |> String.trim()

    cond do
      name == "" ->
        BotArmyLibraryRuntime.NATS.Reply.error("a deck needs a name", :missing_name)

      # There is no unique index on a deck's name, so the check is here. `get_or_create` would
      # hand back the existing deck instead of saying "this one is already here", and a press
      # that creates nothing and answers success is the shape of lie this door is meant to end.
      not is_nil(track_store().get_by_name(name)) ->
        BotArmyLibraryRuntime.NATS.Reply.error(
          "there is already a deck called #{name}",
          :track_exists
        )

      true ->
        attrs = %{name: name, tenant_id: tenant_id, description: blank_to_nil(msg["description"])}

        case track_store().create_track(attrs) do
          {:ok, track} ->
            BotArmyLibraryRuntime.NATS.Reply.ok(%{"track" => track_row(track)})

          {:error, changeset} ->
            BotArmyLibraryRuntime.NATS.Reply.error(track_sentence(changeset), :track_refused)
        end
    end
  end

  defp handle_request("terrain.tracks.update", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    track_id = msg["track_id"]

    with track when not is_nil(track) <- track_store().get_track(track_id),
         true <- track.tenant_id in [nil, tenant_id],
         attrs =
           %{}
           |> put_present("name", msg["name"])
           |> put_present("description", msg["description"]),
         false <- Map.has_key?(attrs, "name") and String.trim(attrs["name"]) == "",
         :ok <- deck_name_is_free(attrs["name"], track.id),
         {:ok, track} <- track_store().update_track(track, attrs) do
      BotArmyLibraryRuntime.NATS.Reply.ok(%{"track" => track_row(track)})
    else
      nil ->
        BotArmyLibraryRuntime.NATS.Reply.error("there is no deck with that id", :track_not_found)

      false ->
        BotArmyLibraryRuntime.NATS.Reply.error("a deck needs a name", :missing_name)

      {:error, :track_exists} ->
        # A rename that lands on a deck that already exists would leave two decks with one name,
        # and the chips are the only way to tell them apart.
        BotArmyLibraryRuntime.NATS.Reply.error(
          "there is already a deck called #{String.trim(msg["name"])}",
          :track_exists
        )

      {:error, %Ecto.Changeset{} = changeset} ->
        BotArmyLibraryRuntime.NATS.Reply.error(track_sentence(changeset), :track_refused)
    end
  end

  defp handle_request("terrain.session.start", msg) do
    SessionHandler.handle_start(msg)
  end

  defp handle_request("terrain.session.end", msg) do
    SessionHandler.handle_end(msg)
  end

  defp handle_request("terrain.session.stats", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    session_id = msg["session_id"]

    if is_binary(session_id) do
      store =
        Application.get_env(
          :bot_army_terrain,
          :review_session_store,
          BotArmyTerrain.ReviewSessionStore
        )

      # The store is tenant-scoped: `get_session_stats/2`, not `/1`. The clause called it with
      # one argument, so this subject answered nothing at all — it raised
      # `UndefinedFunctionError` and took the handler down on every ask. A session id alone is
      # not permission to read a session.
      case store.get_session_stats(tenant_id, session_id) do
        {:ok, stats} ->
          BotArmyLibraryRuntime.NATS.Reply.ok(stats)

        {:error, :not_found} ->
          BotArmyLibraryRuntime.NATS.Reply.error("no such session", :not_found)

        {:error, reason} ->
          BotArmyLibraryRuntime.NATS.Reply.error(stats_error(reason), :stats_error)
      end
    else
      BotArmyLibraryRuntime.NATS.Reply.error("session_id must be a string", :invalid_session_id)
    end
  end

  defp stats_error(:unauthorized), do: "that session belongs to another house"
  defp stats_error(other), do: "the session could not be read (#{inspect(other)})"

  defp handle_request("terrain.cards.similar", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    card_id = msg["card_id"]
    limit = msg["limit"] || 5

    if is_binary(card_id) do
      case CardStore.get_card(tenant_id, card_id) do
        nil ->
          BotArmyLibraryRuntime.NATS.Reply.error("card not found", :card_not_found)

        card ->
          if card.embedding_vector do
            similar_cards =
              CardStore.find_similar_cards(card.track_id, card.embedding_vector, limit)

            card_list =
              Enum.map(similar_cards, fn result ->
                %{
                  "id" => result.id,
                  "front" => result.front,
                  "back" => result.back,
                  "similarity" => result.similarity
                }
              end)

            BotArmyLibraryRuntime.NATS.Reply.ok(%{"cards" => card_list})
          else
            BotArmyLibraryRuntime.NATS.Reply.error("card not embedded yet", :card_not_embedded)
          end
      end
    else
      BotArmyLibraryRuntime.NATS.Reply.error("card_id must be a string", :invalid_card_id)
    end
  end

  # `chunk_id`, `chunk_title` and `chunk_content` are all in the table above, so a payload
  # missing any of them — or carrying an empty one — is refused by the door before this clause.
  # It used to be `if chunk_id && chunk_title && chunk_content`, and `""` is truthy in Elixir,
  # so an empty title queued a lesson whose title was the empty string.
  defp handle_request("terrain.lesson.generation.request", msg) do
    chunk_id = msg["chunk_id"]
    chunk_title = msg["chunk_title"]
    chunk_content = msg["chunk_content"]

    BotArmyTerrain.LessonGenerationWorker.queue_lesson(chunk_id, chunk_title, chunk_content)

    BotArmyLibraryRuntime.NATS.Reply.ok(%{
      "queued" => true,
      "chunk_id" => chunk_id,
      "message" => "Lesson generation queued"
    })
  end

  defp handle_request("terrain.lesson.get", msg) do
    chunk_id = msg["chunk_id"]
    tenant_id = msg["tenant_id"] || BotArmyLibraryCore.Tenant.default_tenant_id()

    case lesson_store().get_lesson_by_chunk(tenant_id, chunk_id) do
      nil ->
        BotArmyLibraryRuntime.NATS.Reply.error("lesson not found", :lesson_not_found)

      lesson ->
        # `content` is the file as written — frontmatter, heading, slide rules and
        # speaker notes — because that is what a lesson *is*. `explanation` stays the
        # parsed body for callers that only want prose; `/learn` renders `content`.
        chunk = chunk_store().get(tenant_id, lesson.chunk_id)

        BotArmyLibraryRuntime.NATS.Reply.ok(%{
          "chunk_id" => lesson.chunk_id,
          "track_id" => lesson.track_id,
          "title" => lesson.title,
          "content" => chunk && chunk.content,
          "metadata" => (chunk && chunk.metadata) || %{},
          "source_path" => chunk && chunk.source_path,
          "explanation" => lesson.explanation,
          "external_link" => lesson.external_link || "",
          "difficulty" => lesson.difficulty,
          "quiz_question" => lesson.quiz_question,
          "quiz_options" => lesson.quiz_options || [],
          "quiz_correct_index" => lesson.quiz_correct_index,
          "quiz_questions" => lesson.quiz_questions || [],
          "host_intro" => lesson.host_intro,
          "host_correct" => lesson.host_correct,
          "host_wrong" => lesson.host_wrong,
          "npc_players" => lesson.npc_players || [],
          "generated_at" => DateTime.to_iso8601(lesson.generated_at)
        })
    end
  end

  defp handle_request("terrain.lesson.list", msg) do
    tenant_id = msg["tenant_id"] || BotArmyLibraryCore.Tenant.default_tenant_id()
    include_explanation = Map.get(msg, "include_explanation", true)

    pairs = lesson_store().list_lessons_with_chunk(tenant_id, track_id: msg["track_id"])

    lesson_list =
      pairs
      |> Enum.map(&lesson_row(&1, include_explanation))
      |> Enum.sort_by(&{&1["subject"] || "", &1["order"] || 1_000_000, &1["source_path"] || ""})

    BotArmyLibraryRuntime.NATS.Reply.ok(%{
      "lessons" => lesson_list
    })
  end

  # A listing is a table of contents, so it carries what a table of contents has —
  # which subject, which position, how long — and leaves the body to `terrain.lesson.get`
  # unless the caller asks for it (`include_explanation: true`, the default, because that
  # is what this subject answered before and a caller that wants less can say so).
  defp lesson_row({lesson, chunk}, include_explanation) do
    metadata = chunk.metadata || %{}

    row = %{
      "chunk_id" => lesson.chunk_id,
      "track_id" => lesson.track_id,
      "subject" => metadata["subject"],
      "order" => metadata["order"],
      "minutes" => metadata["minutes"],
      "source_path" => chunk.source_path,
      "title" => lesson.title,
      "external_link" => lesson.external_link || "",
      "difficulty" => lesson.difficulty,
      "generated_at" => DateTime.to_iso8601(lesson.generated_at)
    }

    if include_explanation, do: Map.put(row, "explanation", lesson.explanation), else: row
  end

  defp handle_request("terrain.game.generate", msg) do
    track_id = msg["track_id"]

    cond do
      # An absent `track_id` is refused by the door; this clause answers for a value.
      not is_binary(track_id) ->
        BotArmyLibraryRuntime.NATS.Reply.error("track_id must be a string", :invalid_track_id)

      is_nil(TrackStore.get_track(track_id)) ->
        BotArmyLibraryRuntime.NATS.Reply.error("track not found", :track_not_found)

      true ->
        BotArmyTerrain.GameGenerationWorker.queue_generation(track_id)
        BotArmyLibraryRuntime.NATS.Reply.ok(%{"status" => "queued"})
    end
  end

  defp handle_request("terrain.game.status", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    track_id = msg["track_id"]

    case BotArmyTerrain.GameStateStore.get_by_track(tenant_id, track_id) do
      nil ->
        BotArmyLibraryRuntime.NATS.Reply.ok(%{"status" => "not_generated"})

      game_state ->
        response = %{
          "status" => game_state.status,
          "track_id" => game_state.track_id
        }

        response =
          if game_state.generated_at do
            Map.put(response, "generated_at", DateTime.to_iso8601(game_state.generated_at))
          else
            response
          end

        BotArmyLibraryRuntime.NATS.Reply.ok(response)
    end
  end

  defp handle_request("terrain.game.get", msg) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(msg)
    track_id = msg["track_id"]

    case BotArmyTerrain.GameStateStore.get_by_track(tenant_id, track_id) do
      %{status: "active"} = game_state ->
        BotArmyLibraryRuntime.NATS.Reply.ok(%{
          "game_json" => game_state.game_json,
          "dojo_json" => game_state.dojo_json,
          "generated_at" => DateTime.to_iso8601(game_state.generated_at)
        })

      _ ->
        BotArmyLibraryRuntime.NATS.Reply.error("game not ready", :game_not_ready)
    end
  end

  defp handle_request("terrain.system.srs_signal", msg) do
    BotArmyTerrain.Handlers.SystemSignalHandler.handle_request(msg)
  end

  # A review that carries a reply address is answered.
  #
  # It was not: the subject sat in `@subjects` above declared `:request_reply`, and yet only
  # the no-reply clause reached the handler, so a caller that *waited* for the ack fell
  # through to the catch-all below and was told `unknown_topic` — while the identical payload
  # published without a reply address recorded the review perfectly. The maid's panel waits,
  # because a page that has to re-read the deck to learn whether its own write landed is a
  # page guessing about a race it can see. Both shapes now reach the same handler.
  defp handle_request("terrain.review.submit", msg) do
    case record_review(msg) do
      :ok -> BotArmyLibraryRuntime.NATS.Reply.ok(%{"reviewed" => true})
      {:error, reason} -> BotArmyLibraryRuntime.NATS.Reply.error(review_error(reason), reason)
    end
  end

  defp handle_request(topic, _msg) do
    Logger.warning("Unknown request topic: #{topic}")
    BotArmyLibraryRuntime.NATS.Reply.error("unknown topic", :unknown_topic)
  end

  defp handle_event("terrain.review.submit", msg) do
    case record_review(msg) do
      :ok -> :ok
      {:error, reason} -> Logger.error("Review submit failed: #{inspect(reason)}")
    end
  end

  defp record_review(msg), do: BotArmyTerrain.Handlers.ReviewHandler.handle_submit(msg)

  # The refusal is read by a person on the card, so it is a sentence and not a term: an
  # `inspect/1` of `{:error, :card_not_found}` on her screen is the same defect the rpg
  # panel had (2026-10-26).
  defp review_error(:missing_card_id), do: "the press named no card"
  defp review_error(:card_not_found), do: "that card is no longer in the deck"
  defp review_error(:missing_quality), do: "the press carried no rating"
  defp review_error(:invalid_quality), do: "the rating was not one of the four"
  defp review_error(other), do: "the review was not recorded (#{inspect(other)})"

  defp send_reply(_state, reply_to, response) do
    case get_connection() do
      {:ok, conn} ->
        case Gnat.pub(conn, reply_to, response) do
          :ok -> :ok
          {:error, reason} -> Logger.error("Failed to send reply: #{inspect(reason)}")
        end

      {:error, _} ->
        Logger.error("Cannot send reply: NATS disconnected")
    end
  end

  # Maps container/TUI path prefixes to host runtime paths for bot-side file access.
  # /app/lessons_bot_army/* -> /etc/bot_army/lessons/* (bot-accessible, always works)
  # /app/lessons/* -> ${TERRAIN_LESSONS_ROOT}/* (user paths, dev default)
  defp tip_date(nil, now), do: {:ok, DateTime.to_date(now)}

  defp tip_date(value, _now) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, "date"}
    end
  end

  defp tip_date(_value, _now), do: {:error, "date"}

  defp tip_since(nil, date), do: DateTime.new(date, ~T[00:00:00], "Etc/UTC")

  defp tip_since(value, _date) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, since, _offset} -> {:ok, since}
      _ -> {:error, "since"}
    end
  end

  defp tip_since(_value, _date), do: {:error, "since"}

  defp story_store,
    do: Application.get_env(:bot_army_terrain, :story_store, BotArmyTerrain.StoryStore)

  defp pitch_store,
    do: Application.get_env(:bot_army_terrain, :pitch_store, BotArmyTerrain.PitchStore)

  defp spots_client,
    do: Application.get_env(:bot_army_terrain, :spots_client, BotArmyTerrain.SpotsClient)

  defp pitch_attrs(%{"event" => "shown"} = msg, state, now) do
    {:ok,
     %{
       last_shown_at: now,
       last_shown_on: pitch_date(msg, now),
       shown_count: count(state, :shown_count) + 1
     }}
  end

  defp pitch_attrs(%{"event" => "start"} = msg, state, now) do
    {:ok,
     %{
       last_shown_at: now,
       last_shown_on: pitch_date(msg, now),
       last_started_at: now,
       start_count: count(state, :start_count) + 1
     }}
  end

  defp pitch_attrs(%{"event" => "snooze"}, _state, now),
    do: {:ok, %{snoozed_until: BotArmyTerrain.Pitch.snooze_until(now)}}

  defp pitch_attrs(%{"event" => "retire"}, _state, now),
    do: {:ok, %{status: "retired", retired_at: now}}

  defp pitch_attrs(%{"event" => "why", "why" => text}, _state, _now) do
    case BotArmyTerrain.Pitch.clean_why(text) do
      {:ok, why} ->
        {:ok,
         %{why: why, status: "ready", retired_at: nil, last_shown_at: nil, last_shown_on: nil}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp pitch_attrs(%{"event" => "retire_why"}, _state, now),
    do: {:ok, %{status: "retired", retired_at: now}}

  defp pitch_attrs(_msg, _state, _now), do: {:error, :unknown_event}

  defp count(nil, _field), do: 0
  defp count(state, field), do: Map.get(state, field) || 0

  # The household's day is the panel's, not the server's: air and mini can be on different
  # sides of midnight. The date is taken from the request when it is a real one and falls
  # back to the server's day for a caller that does not send it.
  defp pitch_date(%{"date" => date}, now) when is_binary(date) do
    case Date.from_iso8601(date) do
      {:ok, date} -> date
      _ -> DateTime.to_date(now)
    end
  end

  defp pitch_date(_msg, now), do: DateTime.to_date(now)

  defp required_string(value, _reason) when is_binary(value) and value != "", do: {:ok, value}
  defp required_string(_value, reason), do: {:error, reason}

  defp ad_kind(kind) do
    if kind in BotArmyTerrain.Ads.event_kinds(),
      do: {:ok, kind},
      else: {:error, :unknown_ad_event}
  end

  defp ad_event_error(:missing_creative_id), do: "creative_id required"
  defp ad_event_error(:missing_boundary_key), do: "boundary_key required"
  defp ad_event_error(:unknown_ad_event), do: "that is not an interstitial event"
  defp ad_event_error(other), do: "the event refused (#{inspect(other)})"

  defp ad_event_code(:missing_creative_id), do: :missing_creative_id
  defp ad_event_code(:missing_boundary_key), do: :missing_boundary_key
  defp ad_event_code(:unknown_ad_event), do: :unknown_ad_event
  defp ad_event_code(_other), do: :ad_event_refused

  defp pitch_error(:missing_project_id), do: "project_id required"
  defp pitch_error(:blank_why), do: "the why needs a sentence"
  defp pitch_error(:why_too_long), do: "keep the why to one sentence"
  defp pitch_error(:unknown_event), do: "that is not a pitch event"
  defp pitch_error(%Ecto.Changeset{}), do: "the pitch could not be saved"
  defp pitch_error(other), do: "the pitch refused (#{inspect(other)})"

  defp pitch_code(:missing_project_id), do: :missing_project_id
  defp pitch_code(:blank_why), do: :blank_why
  defp pitch_code(:why_too_long), do: :why_too_long
  defp pitch_code(:unknown_event), do: :unknown_event
  defp pitch_code(%Ecto.Changeset{}), do: :pitch_refused
  defp pitch_code(_other), do: :pitch_refused

  defp story_step(_tenant_id, progress, %{"redeem" => scene_id, "option" => index}, date)
       when is_integer(index),
       do: BotArmyTerrain.Story.redeem(progress, scene_id, index, date)

  defp story_step(_tenant_id, progress, %{"gate" => index}, date),
    do: BotArmyTerrain.Story.answer_gate(progress, index, date)

  defp story_step(tenant_id, progress, %{"scene_id" => scene_id, "option" => index}, date)
       when is_integer(index) do
    BotArmyTerrain.Story.choose(progress, scene_id, index, date, &deck_cards(tenant_id, &1))
  end

  defp story_step(_tenant_id, _progress, _msg, _date), do: {:error, :no_such_option}

  defp story_reply(tenant_id, progress, date) do
    progress
    |> build_story_reply(tenant_id, date)
    |> maybe_write_next(tenant_id, progress, date)
  end

  defp build_story_reply(progress, tenant_id, date) do
    {mode, body} = BotArmyTerrain.Story.today(progress, date)

    body =
      case body do
        %{"terms" => terms} when is_map(terms) ->
          Map.put(body, "terms", resolve_terms(tenant_id, terms))

        other ->
          other
      end

    body = with_interstitial(mode, body, progress, date, tenant_id)

    %{
      "date" => Date.to_iso8601(date),
      "chapter" =>
        (BotArmyTerrain.Story.chapter(progress.chapter) || BotArmyTerrain.Story.chapter())[
          "title"
        ],
      "scene_id" => progress.scene_id,
      "mode" => Atom.to_string(mode),
      "body" => body,
      "note" => BotArmyTerrain.Story.redeem_note(progress, date),
      "path" => BotArmyTerrain.Story.path(progress)
    }
  end

  # An interstitial belongs to a boundary: a chapter end or the first scene of a chapter she just
  # began. Terrain builds the story's request; spots chooses, caps and silences. A slow or absent
  # spots bot costs the page its interstitial, never the page.
  defp with_interstitial(:scene, body, progress, date, tenant_id),
    do: put_ad(body, tenant_id, BotArmyTerrain.Ads.scene_request(progress, date))

  defp with_interstitial(:end, body, progress, date, tenant_id),
    do: put_ad(body, tenant_id, BotArmyTerrain.Ads.chapter_end_request(progress, date))

  defp with_interstitial(_mode, body, _progress, _date, _tenant_id), do: body

  defp put_ad(body, _tenant_id, nil), do: body

  defp put_ad(body, tenant_id, request) do
    case spots_client().serve(tenant_id, request) do
      %{} = spot -> Map.put(body, "interstitial", BotArmyTerrain.Ads.to_interstitial(spot))
      _ -> body
    end
  end

  # The picture the page drew, if it drew one. The file name is checked to be a name in the
  # gallery and nothing more: an event log is not a place to discover a path traversal, and a
  # missing image is a nullable column rather than a refused impression.
  defp ad_image(file) when is_binary(file) do
    trimmed = String.trim(file)

    if Path.basename(trimmed) == trimmed and not String.contains?(trimmed, "..") and
         String.ends_with?(trimmed, ".webp"),
       do: trimmed
  end

  defp ad_image(_file), do: nil

  # The page never waits on a model. When the chapter she is in has no next chapter yet, the
  # writer is asked at the first scene (prefetch); at the end, the page either turns itself or
  # says the press is still setting the type and polls again.
  defp maybe_write_next(%{"mode" => "end"} = reply, tenant_id, progress, date) do
    if reply["body"]["next_chapter"] do
      reply
    else
      case ask_story_writer(tenant_id, progress.chapter) do
        {:ok, :ready} -> build_story_reply(progress, tenant_id, date)
        {:error, :no_next_chapter} -> reply
        _ -> writing_reply(progress, date)
      end
    end
  end

  defp maybe_write_next(%{"mode" => "scene"} = reply, tenant_id, progress, _date) do
    if BotArmyTerrain.Story.next_chapter(progress.chapter) == nil do
      ask_story_writer(tenant_id, progress.chapter)
    end

    reply
  end

  defp maybe_write_next(reply, _tenant_id, _progress, _date), do: reply

  defp writing_reply(progress, date) do
    next = BotArmyTerrain.Story.next_season_chapter(progress.chapter)

    %{
      "date" => Date.to_iso8601(date),
      "chapter" =>
        (BotArmyTerrain.Story.chapter(progress.chapter) || BotArmyTerrain.Story.chapter())[
          "title"
        ],
      "scene_id" => progress.scene_id,
      "mode" => "writing",
      "body" => %{
        "title" => (next && next["title"]) || "The next chapter",
        "text" => "The press is setting the type. This page turns itself when it's ready.",
        "writing" => true,
        "retry_after_ms" => 5_000
      },
      "note" => nil,
      "path" => BotArmyTerrain.Story.path(progress)
    }
  end

  # Turning the last page of a chapter is the one moment both interstitials for that boundary
  # become knowable: the lesson she just used and the lesson the next chapter must earn. The
  # producer only queues a job here; the page does not wait for a model.
  defp maybe_produce_ads(tenant_id, %{chapter: old_id, scene_id: scene_id}, %{chapter: new_id})
       when old_id != new_id do
    if chapter_end?(old_id, scene_id), do: ask_ads_producer(tenant_id, old_id)
  end

  defp maybe_produce_ads(_tenant_id, _previous, _progress), do: :ok

  defp chapter_end?(chapter_id, scene_id) do
    case BotArmyTerrain.Story.scene(chapter_id, scene_id) do
      %{"end" => true} -> true
      _ -> false
    end
  end

  defp ask_ads_producer(tenant_id, chapter_id) do
    try do
      ads_producer().(tenant_id, chapter_id)
    rescue
      error ->
        Logger.warning("Terrain: ad producer unavailable: #{Exception.message(error)}")

        {:error, :producer_unavailable}
    catch
      :exit, _ -> {:error, :producer_unavailable}
    end
  end

  defp ads_producer do
    Application.get_env(
      :bot_army_terrain,
      :ads_producer,
      &BotArmyTerrain.AdsProducer.ensure/2
    )
  end

  defp ask_story_writer(tenant_id, chapter_id) do
    try do
      story_writer().(tenant_id, chapter_id)
    rescue
      error ->
        Logger.warning("Story writer unavailable: #{Exception.message(error)}")
        {:error, :writer_unavailable}
    catch
      :exit, _ -> {:error, :writer_unavailable}
    end
  end

  defp story_writer do
    Application.get_env(
      :bot_army_terrain,
      :story_writer,
      &BotArmyTerrain.StoryWriter.ensure/2
    )
  end

  # A term's card, asked as a question — never its answer. The hover is a cue, not a leak: the
  # card's front is the prompt she is about to be tested on, and the hook is the memory handle.
  # A term whose card is missing is dropped rather than drawn as a link to nothing.
  defp resolve_terms(tenant_id, terms) do
    for {word, %{"deck" => deck, "front" => front}} <- terms,
        card = Enum.find(deck_cards(tenant_id, deck), &(&1.front == front)),
        into: %{},
        do: {word, %{"question" => card.front, "hook" => Map.get(card, :hook)}}
  end

  defp deck_cards(tenant_id, deck) do
    case track_store().get_by_name(deck) do
      nil -> []
      track -> card_store().list_cards_for_track(tenant_id, track.id)
    end
  end

  defp grade_story_card(tenant_id, {%{"deck" => deck, "front" => front}, quality}) do
    case Enum.find(deck_cards(tenant_id, deck), &(&1.front == front)) do
      nil ->
        Logger.warning("Story graded a card that is not on #{deck}: #{front}")

      card ->
        case story_reviewer().(%{
               "card_id" => card.id,
               "quality" => quality,
               "tenant_id" => tenant_id
             }) do
          :ok -> :ok
          other -> Logger.warning("Story grade not recorded: #{inspect(other)}")
        end
    end
  end

  defp story_reviewer,
    do:
      Application.get_env(
        :bot_army_terrain,
        :story_reviewer,
        &BotArmyTerrain.Handlers.ReviewHandler.handle_submit/1
      )

  defp story_error(:already_chosen),
    do: "this choice is already made — turn the page to go on"

  defp story_error(:gate_open), do: "the recall gate is still waiting for an answer"
  defp story_error(:not_done), do: "there is no next page until a choice is passed"
  defp story_error(:no_next_chapter), do: "this is the last chapter for now"

  defp story_error(:stale_scene), do: "that scene has already been played"
  defp story_error(:no_such_option), do: "that choice is not on this scene"
  defp story_error(:missing_card), do: "the card this scene tests is missing from its deck"
  defp story_error(:no_gate), do: "there is no question waiting to be answered"
  defp story_error(:no_redemption), do: "there is no second chance waiting this morning"
  defp story_error(%Ecto.Changeset{}), do: "the story could not be saved"
  defp story_error(other), do: "the story refused (#{inspect(other)})"

  defp card_store,
    do: Application.get_env(:bot_army_terrain, :card_store, BotArmyTerrain.CardStore)

  defp track_store,
    do: Application.get_env(:bot_army_terrain, :track_store, BotArmyTerrain.TrackStore)

  # Cards have had a `:card_store` seam from the beginning; lessons and chunks need the
  # same one, or a door test has to stand up a database to assert what a reply looks like.
  defp lesson_store,
    do: Application.get_env(:bot_army_terrain, :lesson_store, BotArmyTerrain.LessonStore)

  defp chunk_store,
    do: Application.get_env(:bot_army_terrain, :chunk_store, BotArmyTerrain.ChunkStore)

  defp find_card(tenant_id, card_id) when is_binary(card_id) and card_id != "" do
    case card_store().get_card(tenant_id, card_id) do
      nil -> {:error, :not_found}
      card -> {:ok, card}
    end
  end

  defp find_card(_tenant_id, _card_id), do: {:error, :not_found}

  # A field that was not sent is not a field to clear: `""` from a form means "I emptied it",
  # a missing key means "I did not touch it". Cards refuse an empty front or back, so a blank
  # is turned into nil and refused by the changeset rather than blanking a card that has one.
  defp put_present(attrs, _key, nil), do: attrs
  defp put_present(attrs, key, value), do: Map.put(attrs, key, blank_to_nil(value))

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(value), do: value

  defp deck_name_is_free(nil, _track_id), do: :ok

  defp deck_name_is_free(name, track_id) do
    case track_store().get_by_name(String.trim(name)) do
      nil -> :ok
      %{id: ^track_id} -> :ok
      _other -> {:error, :track_exists}
    end
  end

  defp card_row(card) do
    %{
      "id" => card.id,
      "track_id" => card.track_id,
      "front" => card.front,
      "back" => card.back,
      "hook" => Map.get(card, :hook),
      "card_type" => card.card_type,
      "state" => card.state,
      "next_review_at" => card.next_review_at && DateTime.to_iso8601(card.next_review_at)
    }
  end

  # `Map.get/3` rather than `track.description`: the row is also built from a mock's map in
  # tests, and a struct-only field access raises a KeyError there — which the `answer/2` rescue
  # would turn into "this read failed inside the bot" instead of a deck.
  defp track_row(track) do
    %{
      "id" => Map.get(track, :id),
      "name" => Map.get(track, :name),
      "description" => Map.get(track, :description),
      "card_count" => Map.get(track, :card_count) || 0,
      "chunk_count" => Map.get(track, :chunk_count) || 0,
      "status" => Map.get(track, :status)
    }
  end

  # A changeset is a struct full of field maps, and a refusal read by a person is a sentence.
  defp card_sentence(%Ecto.Changeset{} = changeset),
    do: sentence_from(changeset, "the card was refused")

  defp card_sentence(_other), do: "the card was refused"

  defp track_sentence(%Ecto.Changeset{} = changeset),
    do: sentence_from(changeset, "the deck was refused")

  defp track_sentence(_other), do: "the deck was refused"

  defp sentence_from(changeset, fallback) do
    messages =
      changeset
      |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
      |> Enum.flat_map(fn {_field, messages} -> messages end)

    case messages do
      [] -> fallback
      [message | _rest] -> message
    end
  end

  defp resolve_import_path(path) when is_binary(path) do
    cond do
      String.starts_with?(path, "/app/lessons_bot_army") ->
        # Bot-accessible path: always maps to /etc/bot_army/lessons
        suffix =
          String.replace_prefix(path, "/app/lessons_bot_army", "") |> String.trim_leading("/")

        case suffix do
          "" -> "/etc/bot_army/lessons"
          _ -> Path.join("/etc/bot_army/lessons", suffix)
        end

      String.starts_with?(path, "/app/lessons") ->
        # User path: maps to configured root (defaults to user home for dev)
        lessons_root = configured_lessons_root()

        if is_nil(lessons_root) or String.trim(lessons_root) == "" do
          path
        else
          suffix = String.replace_prefix(path, "/app/lessons", "") |> String.trim_leading("/")

          case suffix do
            "" -> lessons_root
            _ -> Path.join(lessons_root, suffix)
          end
        end

      true ->
        path
    end
  end

  defp resolve_import_path(path), do: path

  # Resolve /app/lessons paths to the bot-readable location.
  # Prefer explicit TERRAIN_LESSONS_ROOT env var, but default to /etc/bot_army/lessons
  # (where Salt deploys files and bot_army user has read access).
  defp configured_lessons_root do
    env_root = System.get_env("TERRAIN_LESSONS_ROOT")

    if is_binary(env_root) and String.trim(env_root) != "" do
      env_root
    else
      "/etc/bot_army/lessons"
    end
  end
end
