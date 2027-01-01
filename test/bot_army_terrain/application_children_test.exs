defmodule BotArmyTerrain.ApplicationChildrenTest do
  @moduledoc """
  Every process the bot needs at runtime is in the supervision tree.

  The Consumer was not. It had a subject list, a registry registration, and handlers for
  `bot.army.terrain.command.ingest`, `.import_cards` and `.generate_cards` — and no line in
  `application.ex` started it, so on the host those three publishes went to a subject with
  no subscriber and disappeared. A publish to nobody is not an error: it is silence, which
  is why it survived. This test is the regression guard for the *class* of defect: the
  broker-facing children are named in one function, and the consumer is one of them.
  """
  use ExUnit.Case
  @moduletag :core

  alias BotArmyTerrain.Application

  test "the command consumer is supervised in a release" do
    modules = Application.nats_children(:prod) |> Enum.map(&elem(&1, 0))

    assert BotArmyTerrain.NATS.Consumer in modules,
           "the Consumer subscribes to bot.army.terrain.command.*; without it those commands are dropped"
  end

  test "the reads and events are supervised beside it" do
    modules = Application.nats_children(:prod) |> Enum.map(&elem(&1, 0))

    assert BotArmyTerrain.NATS.RequestHandler in modules
  end

  # One subscriber per event subject. There were two — the Consumer and a
  # `NATS.EventHandler` that repeated it branch for branch — so every LLM event
  # was handled twice and a single phase-1 completion produced four phase-2 log
  # lines. Measured on mini 2026-12-12: `/subsz?subs=1` listed sids 42 and 47 on
  # one connection for the game_generation subject.
  #
  # The subject literal below is the subscription-list shape (`subject: "…"`),
  # not the `handle_event("…")` shape, so handler clauses in the same file do not
  # count. A count of subscriptions is the thing that failed; it is the thing
  # asserted here.
  test "each event subject has exactly one subscribing module" do
    sources =
      Path.wildcard("lib/**/*.ex")
      |> Enum.map(&{&1, File.read!(&1)})

    for subject <- [
          "events.llm.response.parsed",
          "events.llm.embedding.created",
          "events.llm.completion.terrain.lesson_generation",
          "events.llm.completion.terrain.game_generation",
          "events.llm.completion.terrain.story_generation"
        ] do
      subscribers =
        sources
        |> Enum.filter(fn {_path, src} -> src =~ ~s(subject: "#{subject}") end)
        |> Enum.map(&elem(&1, 0))

      assert length(subscribers) == 1,
             "expected exactly one module to subscribe to #{subject}, got #{inspect(subscribers)}"
    end
  end

  test "tests boot no broker children" do
    assert Application.nats_children(:test) == []
  end

  # `Mix` is not in a release. A call to it from a function that runs after boot is a crash on
  # every start that the test suite cannot see, because under `mix test` Mix is loaded and the
  # call quietly works. That is how this bot was dead: `maybe_add_health_responder/1` read
  # `Mix.Project.config()[:version]` while building the supervision tree, the beam died during
  # `Application.start/2`, and launchd restarted it into the same wall every ten seconds — for
  # weeks. Nothing answered `terrain.cards.due`, so the lens logged a dead door every thirty
  # seconds and the terrain surface went quiet.
  #
  # The rule this pins: in code that ships, `Mix.` may appear only in a module attribute, which
  # the compiler evaluates while Mix is still there. `lib/mix/tasks/**` is exempt — a Mix task is
  # the one place Mix is the point.
  test "nothing that ships calls Mix at runtime" do
    offenders =
      Path.wildcard("lib/**/*.ex")
      |> Enum.reject(&String.starts_with?(&1, "lib/mix/"))
      |> Enum.flat_map(fn path ->
        path
        |> File.read!()
        |> String.split("\n")
        |> Enum.with_index(1)
        |> Enum.filter(fn {line, _n} ->
          String.contains?(line, "Mix.") and not String.starts_with?(String.trim(line), "@") and
            not String.starts_with?(String.trim(line), "#")
        end)
        |> Enum.map(fn {line, n} -> "#{path}:#{n}: #{String.trim(line)}" end)
      end)

    assert offenders == [], """
    Mix is not available in a release; these lines crash the bot on boot:
    #{Enum.join(offenders, "\n")}
    """
  end

  test "the health responder is told the version the release is" do
    {:ok, vsn} = :application.get_key(:bot_army_terrain, :vsn)

    assert Application.version() == to_string(vsn),
           "the responder must report the released version, or verify-deployed compares against nothing"
  end
end
