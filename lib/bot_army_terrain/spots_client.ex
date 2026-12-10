defmodule BotArmyTerrain.SpotsClient do
  @moduledoc """
  Terrain's interstitials live in spots_bot (scope `"terrain"`). This is the only module that
  talks to it.

  Serving is on the page's path, so its timeout is short and every failure is "no spot": a slow
  or absent spots bot costs the page an interstitial, never the page.
  """

  require Logger

  alias BotArmyLibraryRuntime.NATS.Publisher

  @scope "terrain"
  @serve_timeout_ms 300
  @write_timeout_ms 2_000

  def scope, do: @scope

  @doc "One spot for `request`, or nil."
  def serve(tenant_id, request) do
    case call(
           "spots.serve",
           Map.merge(request, %{"tenant_id" => tenant_id, "scope" => @scope}),
           @serve_timeout_ms
         ) do
      {:ok, %{"spot" => %{} = spot}} -> spot
      _ -> nil
    end
  end

  def record_event(tenant_id, attrs) do
    call(
      "spots.event.record",
      Map.merge(attrs, %{"tenant_id" => tenant_id, "scope" => @scope}),
      @write_timeout_ms
    )
  end

  def list(filters) do
    case call("spots.list", Map.put(filters, "scope", @scope), @write_timeout_ms) do
      {:ok, %{"creatives" => list}} when is_list(list) -> {:ok, list}
      {:ok, _} -> {:ok, []}
      error -> error
    end
  end

  def produce(request) do
    call("spots.produce", Map.put(request, "scope", @scope), @write_timeout_ms)
  end

  defp call(subject, payload, timeout_ms) do
    case Publisher.request(subject, payload, timeout_ms: timeout_ms) do
      {:ok, %{"ok" => true, "data" => data}} ->
        {:ok, data}

      {:ok, %{"ok" => false} = reply} ->
        {:error, {reply["code"], reply["error"]}}

      {:ok, other} ->
        {:error, {:unexpected_reply, other}}

      {:error, reason} = error ->
        Logger.debug("Terrain: #{subject} unavailable: #{inspect(reason)}")
        error
    end
  rescue
    error -> {:error, {:exception, Exception.message(error)}}
  catch
    :exit, _ -> {:error, :unavailable}
  end
end
