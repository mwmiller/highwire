defmodule HighWire.SSB.SecondWriterTest do
  @moduledoc """
  The check that keeps a migrating install from forking its own feed: a
  JS store still holding this identity's key is watched for appends.
  """

  # Not async: the cases repoint the app home and the JS store, and the
  # watcher keeps its baseline in the running child.
  use ExUnit.Case, async: false

  alias HighWire.SSB.{Import, SecondWriter}

  setup do
    home = tmp!("hw-second-writer-home")
    js = Path.join(home, "ssb")

    previous_dir = Application.get_env(:highwire, :application_dir)
    previous_ssb = Application.get_env(:highwire, :ssb, [])

    Application.put_env(:highwire, :application_dir, home)
    Application.put_env(:highwire, :ssb, Keyword.put(previous_ssb, :js_home, js))

    on_exit(fn ->
      restore(:application_dir, previous_dir)
      restore(:ssb, previous_ssb)
      reboot()
      File.rm_rf!(home)
    end)

    {:ok, home: home, js: js}
  end

  test "a feed with no JS store is left alone", %{js: js} do
    refute File.exists?(Path.join(js, "secret"))

    reboot()
    assert SecondWriter.check() == :ok
  end

  test "an append to the store holding this identity refuses one publish", %{js: js} do
    log = shared_store!(js)
    reboot()

    assert SecondWriter.check() == :ok

    File.write!(log, "another message\n", [:append])

    assert SecondWriter.check() == {:error, {:second_writer, log}}
    # One refusal per append: the next press is the reader saying the
    # other client is closed.
    assert SecondWriter.check() == :ok
  end

  test "a store that grew while the app was closed refuses on the next launch", %{js: js} do
    log = shared_store!(js)
    reboot()
    assert SecondWriter.check() == :ok

    # The app closes, the other client writes, the app opens again.
    reboot()
    File.write!(log, "written while highwire was shut\n", [:append])

    assert SecondWriter.check() == {:error, {:second_writer, log}}

    # The refusal is recorded too, so the next launch is not refused for
    # an append it has already answered.
    reboot()
    assert SecondWriter.check() == :ok
  end

  test "a store belonging to another key writes nothing this app signs", %{js: js} do
    _ours = mint_secret!(Import.repo())
    _theirs = mint_secret!(js)
    log = Path.join([js, "flume", "log.offset"])
    File.mkdir_p!(Path.dirname(log))
    File.write!(log, "their message\n")

    reboot()
    assert SecondWriter.check() == :ok

    File.write!(log, "another of theirs\n", [:append])

    assert SecondWriter.check() == :ok
  end

  test "a store that is gone stops being watched", %{js: js} do
    _log = shared_store!(js)
    reboot()

    assert SecondWriter.check() == :ok
    File.rm!(Path.join(js, "secret"))

    assert SecondWriter.check() == :ok
  end

  # -- helpers -----------------------------------------------------------

  # A JS store holding this install's own secret, with a log another
  # client would append to.
  defp shared_store!(js) do
    _id = mint_secret!(js)
    File.mkdir_p!(Import.repo())
    File.cp!(Path.join(js, "secret"), Import.local_secret())

    log = Path.join([js, "flume", "log.offset"])
    File.mkdir_p!(Path.dirname(log))
    File.write!(log, "the first message\n")

    log
  end

  defp mint_secret!(dir) do
    pub = Base.encode64(:crypto.strong_rand_bytes(32))
    priv = Base.encode64(:crypto.strong_rand_bytes(64))
    id = "@#{pub}.ed25519"

    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "secret"),
      """
      # a secret
      {"curve":"ed25519","public":"#{pub}.ed25519","private":"#{priv}.ed25519","id":"#{id}"}
      """
    )

    id
  end

  # The baseline lives in the child, so each case starts a fresh one
  # against the store it just built.
  defp reboot do
    _ = Supervisor.terminate_child(HighWire.Supervisor, SecondWriter)
    {:ok, _pid} = Supervisor.restart_child(HighWire.Supervisor, SecondWriter)
    :ok
  end

  defp tmp!(prefix) do
    path =
      Path.join(
        System.tmp_dir!(),
        "#{prefix}-#{System.system_time(:microsecond)}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(path)
    path
  end

  defp restore(key, nil), do: Application.delete_env(:highwire, key)
  defp restore(key, value), do: Application.put_env(:highwire, key, value)
end
