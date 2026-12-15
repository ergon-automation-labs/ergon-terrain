defmodule BotArmyTerrain.NatsBrokerTest do
  @moduledoc """
  A test run cannot be pointed at the production broker.

  Handler tests call handlers, handlers call `Outcomes.emit/5`, and `emit` publishes. On
  2026-12-15 a `make test-all` ran from a shell that exported `NATS_PORT=4222`: every bot
  suite connected to the live broker and wrote its fixtures into the fleet's own record —
  22 `workout_log_invalid`, 6 `chore_create_invalid`, 4+4 terrain session failures, all of
  it indistinguishable from a day of real work until the log lines that should have
  accompanied them turned out not to exist.

  So this is not a style rule: `config/runtime.exs` pins the `:test` broker to 4223, and
  this test fails if that pin is removed. The port is the assertion because the port is
  the whole risk — 4222 is production, and a fixture on it is a false memory.
  """

  use ExUnit.Case, async: true

  @production 4222

  test "the test run's broker is not production" do
    config = Application.get_env(:bot_army_library_runtime, :nats, [])

    servers =
      case config[:servers] do
        [{host, port} | _] -> {host, port}
        other -> flunk("no NATS server configured for this test run: #{inspect(other)}")
      end

    assert {_host, port} = servers

    assert port != @production,
           "this test run is configured for the production broker (port #{@production}); " <>
             "a handler test that emits would write a fabricated outcome into the fleet record"
  end
end
