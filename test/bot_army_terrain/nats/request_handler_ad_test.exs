defmodule BotArmyTerrain.NATS.RequestHandlerAdTest.FakeSpots do
  @moduledoc false
  def serve(tenant, request), do: notify({:serve, tenant, request}, :serve_reply)
  def record_event(tenant, attrs), do: notify({:record_event, tenant, attrs}, :record_reply)
  def list(filters), do: notify({:list, filters}, :list_reply)
  def produce(request), do: notify({:produce, request}, :produce_reply)

  defp notify(message, reply_key) do
    send(Application.fetch_env!(:bot_army_terrain, :spots_test_pid), message)
    Application.get_env(:bot_army_terrain, reply_key)
  end
end

defmodule BotArmyTerrain.NATS.RequestHandlerAdTest do
  use ExUnit.Case
  @moduletag :nats

  alias BotArmyTerrain.NATS.RequestHandler
  alias BotArmyTerrain.NATS.RequestHandlerAdTest.FakeSpots

  setup do
    Application.put_env(:bot_army_terrain, :spots_client, FakeSpots)
    Application.put_env(:bot_army_terrain, :spots_test_pid, self())
    Application.put_env(:bot_army_terrain, :record_reply, {:ok, %{"recorded" => true}})

    on_exit(fn ->
      for key <- [:spots_client, :spots_test_pid, :record_reply],
          do: Application.delete_env(:bot_army_terrain, key)
    end)

    :ok
  end

  defp ask(topic, payload) do
    RequestHandler.handle_info(
      {:msg, %{topic: topic, body: Jason.encode!(payload), reply_to: "_INBOX.terrain.test"}},
      %{}
    )
  end

  defp event(overrides \\ %{}) do
    Map.merge(
      %{
        "tenant_id" => "house",
        "creative_id" => "ch1-trailer-ch2",
        "kind" => "impression",
        "boundary_key" => "chapter_end:ch1",
        "date" => "2026-11-16"
      },
      overrides
    )
  end

  test "an impression is forwarded to spots against the boundary and the household day" do
    assert {:noreply, _} = ask("terrain.ad.event", event())

    assert_received {:record_event, "house", attrs}
    assert attrs["creative_id"] == "ch1-trailer-ch2"
    assert attrs["kind"] == "impression"
    assert attrs["boundary_key"] == "chapter_end:ch1"
    assert attrs["date"] == "2026-11-16"
  end

  test "a skip is forwarded like any other event" do
    assert {:noreply, _} = ask("terrain.ad.event", event(%{"kind" => "skip"}))

    assert_received {:record_event, "house", %{"kind" => "skip"}}
  end

  test "every kind the story reports is forwarded" do
    for kind <- BotArmyTerrain.Ads.event_kinds() do
      assert {:noreply, _} = ask("terrain.ad.event", event(%{"kind" => kind}))
      assert_received {:record_event, "house", %{"kind" => ^kind}}
    end
  end

  test "an unknown event is refused without reaching spots" do
    assert {:noreply, _} = ask("terrain.ad.event", event(%{"kind" => "click"}))

    refute_received {:record_event, _, _}
  end

  test "an event without a boundary is refused without reaching spots" do
    assert {:noreply, _} = ask("terrain.ad.event", event(%{"boundary_key" => ""}))

    refute_received {:record_event, _, _}
  end

  test "an event without a creative is refused without reaching spots" do
    assert {:noreply, _} = ask("terrain.ad.event", event(%{"creative_id" => nil}))

    refute_received {:record_event, _, _}
  end

  test "spots being away is a refused event, not a crashed handler" do
    Application.put_env(:bot_army_terrain, :record_reply, {:error, :unavailable})

    assert {:noreply, _} = ask("terrain.ad.event", event())
    assert_received {:record_event, "house", _}
  end
end
