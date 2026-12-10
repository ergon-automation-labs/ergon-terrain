defmodule BotArmyTerrain.AdsLintTest do
  use ExUnit.Case, async: false
  # Reads the sibling spots checkout, which CI does not have: `mix test --include integration`.
  @moduletag :integration

  alias BotArmyTerrain.Ads

  @catalogue "../bot_army_spots/priv/spots/creatives/terrain"

  test "the catalogue spots_bot ships for terrain passes the story lint" do
    creatives =
      @catalogue
      |> Path.join("*.json")
      |> Path.wildcard()
      |> Enum.sort()
      |> Enum.map(&(&1 |> File.read!() |> Jason.decode!()))

    assert {:ok, 3} = Ads.lint(creatives)
  end
end
