defmodule BotArmyTerrain.ReleaseCreateTest do
  @moduledoc """
  `BotArmyTerrain.Release.create_with/3` — the retry that keeps a loaded node from failing a
  deploy.

  Three terrain deploys in a row died in the migrate step on
  `Could not create database … connection not available and request was dropped from queue
  after 4000ms`, against a database that already existed. `storage_up/1` is idempotent; a
  queue timeout is not a fact about the schema, so it is retried. These tests drive the loop
  with a counter, not a database: the seam is the `up` function `create/1` passes in.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias BotArmyTerrain.Release

  # Answers the first `fails` calls with a queue timeout, then succeeds. The count lives in
  # the process dictionary because the loop calls it in this process, and a test that cannot
  # say how many times it was called cannot tell a retry from a wait.
  defp flaky(fails) do
    fn _config ->
      n = Process.get(:attempts, 0) + 1
      Process.put(:attempts, n)

      if n <= fails, do: {:error, "connection not available"}, else: :ok
    end
  end

  test "a create that is refused once succeeds on the second attempt" do
    assert :ok = Release.create_with(flaky(1), [], attempts: 3, retry_wait_ms: 0)
    assert Process.get(:attempts) == 2
  end

  test "a database that is already up is not an error and is not retried" do
    up = fn _config ->
      send(self(), :called)
      {:error, :already_up}
    end

    assert :ok = Release.create_with(up, [], attempts: 3, retry_wait_ms: 0)
    assert_received :called
    refute_received :called
  end

  test "a refusal that survives every attempt raises, naming the repo and the reason" do
    log =
      capture_log(fn ->
        error =
          assert_raise RuntimeError, fn ->
            Release.create_with(flaky(99), [], attempts: 3, retry_wait_ms: 0, label: "Repo")
          end

        assert error.message =~ "Could not create database for Repo"
        assert error.message =~ "connection not available"
      end)

    # Every attempt is announced, so a log of a slow create says which attempt it was.
    assert log =~ "create attempt 1/3"
    assert log =~ "create attempt 2/3"
    assert Process.get(:attempts) == 3
  end
end
