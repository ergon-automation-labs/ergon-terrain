defmodule Mix.Tasks.Terrain.Ads.Lint do
  @shortdoc "Check story interstitials against the canon and placement rules"

  @moduledoc """
  Run the same checks the selector uses before a creative is allowed near her:

      mix terrain.ads.lint [DIR]

  DIR defaults to the spots checkout's terrain scope, `../bot_army_spots/priv/spots/creatives/terrain`.

  A trailer must have a next chapter, match its lesson exactly, and leak none of its answers.
  A recap must restate the lesson of the chapter it follows. A sponsor's lesson must be at
  least two chapters old. Every file must carry the fields the panel renders.
  """

  use Mix.Task

  @impl true
  def run(args) do
    dir = List.first(args) || "../bot_army_spots/priv/spots/creatives/terrain"

    creatives =
      dir
      |> Path.join("*.json")
      |> Path.wildcard()
      |> Enum.sort()
      |> Enum.map(&(&1 |> File.read!() |> Jason.decode!()))

    case BotArmyTerrain.Ads.lint(creatives) do
      {:ok, count} ->
        Mix.shell().info("Checked #{count} creative(s): no issues.")

      {:error, errors} ->
        Enum.each(errors, &Mix.shell().error("  " <> &1))
        Mix.raise("#{length(errors)} problem(s) in the interstitial catalogue")
    end
  end
end
