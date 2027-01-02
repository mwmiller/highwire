defmodule HighWireWeb.DiagnosticsLiveTest do
  use HighWireWeb.ConnCase

  import Phoenix.LiveViewTest

  alias HighWire.{Blob, BlobAccess, BlobIndex}
  alias HighWire.SSB.Profile

  setup do
    # The prune preview reads the index out of `:persistent_term`, and the
    # real indexer would publish over whatever a test puts there. A dozing
    # process under its name keeps `ensure_started/0` satisfied, so the
    # rows a test publishes are the rows the page reads.
    :ok = Supervisor.terminate_child(HighWire.Supervisor, BlobIndex)

    start_supervised!(%{
      id: :blob_index_idle,
      start: {Agent, :start_link, [fn -> :ok end, [name: BlobIndex]]}
    })

    on_exit(fn -> Supervisor.restart_child(HighWire.Supervisor, BlobIndex) end)

    :ok
  end

  describe "diagnostics page" do
    test "renders the health report", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/diagnostics")

      assert html =~ "Diagnostics"
      assert html =~ "Engine views"
      assert html =~ "Local window"
      assert html =~ "Sidecar:"
    end

    test "the rail jump-links every section", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/diagnostics")

      assert html =~ ~s(href="#engine")
      assert html =~ ~s(href="#window")
    end

    test "measures the disk in the background and fills the section in", %{conn: conn} do
      {:ok, view, html} = live(conn, "/diagnostics")

      # The first paint must not wait on a walk of the whole engine home.
      assert html =~ "Measuring the disk"
      refute html =~ "on disk."

      html = render_async(view)
      assert html =~ "on disk · measured "
      assert html =~ "Engine home"
    end

    test "a down sidecar reports its state", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/diagnostics")

      # No sidecar process in tests; the page must surface that, not hide it.
      assert html =~ "down"
    end

    test "reports the BLE transport as off when it is not enabled", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/diagnostics")

      assert html =~ ~s(id="ble-off")
      refute html =~ ~s(id="ble-status")
    end

    test "shows links, pending dials, outbound state and nearby keys", %{conn: conn} do
      key = :binary.copy(<<1>>, 32)
      short = key |> Base.encode64() |> binary_part(0, 8) |> Kernel.<>("…")

      status = %{
        links: [%{key: key, role: :central}],
        pending: [key],
        outbound: true,
        nearby: [key]
      }

      start_supervised!(%{
        id: :ble_stub,
        start: {__MODULE__.BleStub, :start_link, [status]}
      })

      {:ok, _view, html} = live(conn, "/diagnostics")

      assert html =~ ~s(id="ble-running")
      assert html =~ "Links: 1"
      assert html =~ "central"
      assert html =~ "Pending dials: 1"
      assert html =~ "Nearby keys: 1"
      assert html =~ short
      assert html =~ ~s(id="ble-outbound")
      assert html =~ "on"
    end
  end

  describe "the prune preview" do
    test "keeps avatars and recently viewed blobs, and filters change the total", %{
      conn: conn
    } do
      avatar = prune_blob("avatar", size: 1_000, ago: 90 * 86_400)
      viewed = prune_blob("viewed", size: 2_000, ago: 90 * 86_400)
      old = prune_blob("old", size: 3_000, ago: 90 * 86_400)
      fresh = prune_blob("fresh", size: 4_000, ago: 60)
      audio = prune_blob("audio", kind: :audio, size: 5_000, ago: 90 * 86_400)

      protect_avatar(avatar.ref)
      touch_blob(viewed.hex)
      publish([avatar, viewed, old, fresh, audio])

      {:ok, view, html} = live(conn, "/diagnostics")

      assert html =~ ~s(id="storage-prune")
      assert html =~ "Remove 2 files (7.8 KB)"
      assert html =~ "Kept: 1 avatar · 1 viewed · 1 recent"

      # The same blobs with no age or view protection: only the avatar stays kept.
      html =
        render_change(view, "prune-filter", %{
          "viewed" => "none",
          "age" => "any",
          "kind" => "all",
          "size" => "any"
        })

      assert html =~ "Remove 4 files (13.7 KB)"

      # Narrowing the kind to sound removes only the sound blob.
      html =
        render_change(view, "prune-filter", %{
          "viewed" => "none",
          "age" => "any",
          "kind" => "audio",
          "size" => "any"
        })

      assert html =~ "Remove 1 file (4.9 KB)"

      # Nothing was deleted by any preview or filter change.
      assert File.exists?(Blob.store_path(old.hex))
      assert File.exists?(Blob.store_path(fresh.hex))
    end

    test "deletes only after confirm, and keeps protected blobs", %{conn: conn} do
      avatar = prune_blob("confirm-avatar", size: 1_000, ago: 90 * 86_400)
      viewed = prune_blob("confirm-viewed", size: 2_000, ago: 90 * 86_400)
      old = prune_blob("confirm-old", size: 3_000, ago: 90 * 86_400)

      protect_avatar(avatar.ref)
      touch_blob(viewed.hex)
      publish([avatar, viewed, old])

      {:ok, view, html} = live(conn, "/diagnostics")
      assert html =~ "Remove 1 file (2.9 KB)"

      # The first press only opens the confirmation.
      html = render_click(view, "prune-start", %{})
      assert html =~ ~s(id="prune-confirm")
      assert File.exists?(Blob.store_path(old.hex))

      render_click(view, "prune-confirm", %{})
      html = wait_for(view, &(&1 =~ "Deleted 1 file, freed 2.9 KB."))
      refute File.exists?(Blob.store_path(old.hex))
      assert File.exists?(Blob.store_path(avatar.hex))
      assert File.exists?(Blob.store_path(viewed.hex))
      assert html =~ "Remove 0 files (0 B)"
    end

    test "deletes the cache copy with the store file and counts both", %{conn: conn} do
      old = prune_blob("cached-old", size: 3_000, ago: 90 * 86_400)
      cache = cache_copy(old.hex, 3_000)
      publish([old])

      {:ok, view, html} = live(conn, "/diagnostics")
      assert html =~ "Remove 2 files (5.9 KB)"

      render_click(view, "prune-start", %{})
      render_click(view, "prune-confirm", %{})
      html = wait_for(view, &(&1 =~ "Deleted 2 files, freed 5.9 KB."))

      refute File.exists?(Blob.store_path(old.hex))
      refute File.exists?(cache)
      assert html =~ "Remove 0 files (0 B)"
    end

    test "refuses to prune when view history cannot be read", %{conn: conn} do
      old = prune_blob("no-views-old", size: 3_000, ago: 90 * 86_400)
      publish([old])

      :ok = Supervisor.terminate_child(HighWire.Supervisor, BlobAccess)

      on_exit(fn -> Supervisor.restart_child(HighWire.Supervisor, BlobAccess) end)

      {:ok, view, html} = live(conn, "/diagnostics")
      assert html =~ ~s(id="prune-error")
      assert html =~ "Cannot check recent views."
      refute html =~ ~s(id="prune-remove")

      render_click(view, "prune-start", %{})
      render_click(view, "prune-confirm", %{})
      assert File.exists?(Blob.store_path(old.hex))
    end

    test "refuses to prune when avatars cannot be checked", %{conn: conn} do
      old = prune_blob("no-avatar-old", size: 3_000, ago: 90 * 86_400)
      publish([old])

      :ets.delete(Profile)
      on_exit(fn -> Profile.create() end)

      {:ok, view, html} = live(conn, "/diagnostics")
      assert html =~ "Cannot check avatars."
      refute html =~ ~s(id="prune-remove")

      render_click(view, "prune-start", %{})
      render_click(view, "prune-confirm", %{})
      assert File.exists?(Blob.store_path(old.hex))
    end

    test "confirm without a pending start deletes nothing", %{conn: conn} do
      old = prune_blob("stray-confirm", size: 3_000, ago: 90 * 86_400)
      publish([old])

      {:ok, view, _html} = live(conn, "/diagnostics")

      html = render_click(view, "prune-confirm", %{})
      assert File.exists?(Blob.store_path(old.hex))
      assert html =~ "Remove 1 file"
    end

    test "a row change refreshes the preview and drops the confirmation", %{conn: conn} do
      old = prune_blob("rows-old", size: 3_000, ago: 90 * 86_400)
      publish([old])

      {:ok, view, html} = live(conn, "/diagnostics")
      assert html =~ "Remove 1 file"

      html = render_click(view, "prune-start", %{})
      assert html =~ ~s(id="prune-confirm")

      fresh = prune_blob("rows-fresh", size: 4_000, ago: 90 * 86_400)
      publish([old, fresh])
      send(view.pid, :updated)
      html = render(view)

      refute html =~ ~s(id="prune-confirm")
      assert html =~ "Remove 2 files"

      # The dropped confirmation means a stray confirm cannot delete.
      render_click(view, "prune-confirm", %{})
      assert File.exists?(Blob.store_path(old.hex))
      assert File.exists?(Blob.store_path(fresh.hex))
    end

    test "shows the engine cycle note when HighWire owns the running engine", %{conn: conn} do
      old = prune_blob("cycle-old", size: 3_000, ago: 90 * 86_400)
      publish([old])

      start_supervised!(%{
        id: :sidecar_stub,
        start: {HighWireWeb.DiagnosticsLiveTest.SidecarStub, :start_link, [:ready]}
      })

      put_engine_config(enabled: true, engine: :spawn)

      {:ok, view, html} = live(conn, "/diagnostics")
      assert html =~ ~s(id="prune-cycle")
      assert html =~ "Pruning stops the engine, deletes the files, then starts the engine again."
      refute html =~ ~s(id="prune-running")

      html = render_click(view, "prune-start", %{})
      assert html =~ ~s(id="prune-confirm")

      html = render_click(view, "prune-cancel", %{})
      refute html =~ ~s(id="prune-confirm")
      assert File.exists?(Blob.store_path(old.hex))
    end

    test "refuses to prune when another program runs the engine", %{conn: conn} do
      old = prune_blob("foreign-old", size: 3_000, ago: 90 * 86_400)
      publish([old])

      start_supervised!(%{
        id: :sidecar_stub,
        start: {HighWireWeb.DiagnosticsLiveTest.SidecarStub, :start_link, [:ready]}
      })

      put_engine_config(enabled: true, engine: :attach)

      {:ok, view, html} = live(conn, "/diagnostics")
      assert html =~ ~s(id="prune-running")
      assert html =~ "HighWire cannot stop it to prune the store."

      render_click(view, "prune-start", %{})
      refute render(view) =~ ~s(id="prune-confirm")

      render_click(view, "prune-confirm", %{})
      assert File.exists?(Blob.store_path(old.hex))
    end

    test "the Blobs page no longer holds the prune form", %{conn: conn} do
      publish([])

      {:ok, _view, html} = live(conn, "/blobs")

      refute html =~ ~s(id="storage-prune")
      refute html =~ "Prune the store"
    end
  end

  describe "Timeline.diagnose/0" do
    test "returns a structured report when the timeline is down" do
      report = HighWire.Timeline.diagnose()

      assert is_map(report)
      assert Map.has_key?(report, :sidecar)
      assert Map.has_key?(report, :window)
      assert Map.has_key?(report, :probes)
    end
  end

  defp prune_blob(label, opts) do
    hex = :crypto.hash(:sha256, "prune-" <> label) |> Base.encode16(case: :lower)
    size = Keyword.get(opts, :size, 1_000)
    path = Blob.store_path(hex)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :binary.copy("x", size))

    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)

    %{
      hex: hex,
      ref: Blob.ref_from_hex(hex),
      kind: Keyword.get(opts, :kind, :image),
      size: size,
      mtime: System.system_time(:second) - Keyword.get(opts, :ago, 0)
    }
  end

  defp protect_avatar(ref) do
    id = "@prune-avatar-test=.ed25519"
    Profile.put_about(id, %{"image" => ref})

    ExUnit.Callbacks.on_exit(fn ->
      :ets.delete(Profile, id)
      :dets.delete(:highwire_profiles, id)
    end)
  end

  defp touch_blob(hex) do
    BlobAccess.touch(hex)
    {:ok, _rows} = BlobAccess.all()

    ExUnit.Callbacks.on_exit(fn -> :dets.delete(:highwire_blob_access, hex) end)
  end

  defp put_engine_config(opts) do
    ssb = Application.get_env(:highwire, :ssb, [])
    engine = Application.get_env(:highwire, :engine)
    Application.put_env(:highwire, :ssb, Keyword.put(ssb, :enabled, opts[:enabled]))
    Application.put_env(:highwire, :engine, opts[:engine])

    on_exit(fn ->
      Application.put_env(:highwire, :ssb, ssb)

      if engine,
        do: Application.put_env(:highwire, :engine, engine),
        else: Application.delete_env(:highwire, :engine)
    end)
  end

  defp wait_for(view, check, tries \\ 100) do
    html = render(view)

    if check.(html) or tries == 0 do
      html
    else
      Process.sleep(10)
      wait_for(view, check, tries - 1)
    end
  end

  defp cache_copy(hex, size) do
    path = Blob.cache_path(hex)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :binary.copy("x", size))

    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)
    path
  end

  defmodule BleStub do
    use GenServer

    def start_link(status),
      do: GenServer.start_link(__MODULE__, status, name: HighWire.Ble)

    @impl true
    def init(status), do: {:ok, status}

    @impl true
    def handle_call(:status, _from, status), do: {:reply, status, status}
  end

  defmodule SidecarStub do
    use GenServer

    def start_link(status),
      do: GenServer.start_link(__MODULE__, status, name: HighWire.SSB.Sidecar)

    @impl true
    def init(status), do: {:ok, status}

    @impl true
    def handle_call(:status, _from, status), do: {:reply, status, status}
  end

  defp publish(rows) do
    :persistent_term.put({BlobIndex, :rows}, rows)
    :persistent_term.put({BlobIndex, :parents}, %{})
    :persistent_term.put({BlobIndex, :counts}, %{all: length(rows)})
    :persistent_term.put({BlobIndex, :status}, :ready)
  end
end
