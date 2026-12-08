defmodule BotArmyTerrain.Repo.Migrations.AddImageToAdEvents do
  @moduledoc """
  Which still the card was drawn with, when the creative carried one.

  Nullable on purpose: every row written before the gallery existed is complete without it, and
  a creative with no `images` list still has no picture to name. The column is the file name in
  the gallery, not a URL — the serving host is configuration, and a row that embeds a hostname
  stops being true the day the host moves.
  """
  use Ecto.Migration

  def change do
    alter table(:ad_events, prefix: "terrain") do
      add(:image, :string, null: true)
    end
  end
end
