defmodule HighWireWeb.DiagnosticsLive do
  @moduledoc """
  The diagnostics page — a live health report for the engine views the
  timeline depends on.

  One probe per view (`createHistoryStream`, `get`, the paged roots tabs)
  plus the sidecar status and the local window summary, each scored
  `:ok` / `:warn` / `:fail` with a short human note. The point is to make
  engine breakage and window under-fill *visible* instead of letting them
  masquerade as an empty "no messages yet" — so a blank timeline can be
  told apart from a broken one at a glance.

  Probes run on demand (the page re-probes on a short timer while it is
  the active tab) through `HighWire.Timeline.diagnose/0`, which reuses the
  authenticated engine client, so the numbers reflect the live engine and
  not a cached guess. The disk summary walks the whole engine home, so it
  is measured in a background task and re-read on the same timer; the
  section says how old its number is rather than pretending to be live.
  The Storage section also holds the blob-store prune: it previews what
  would go from the indexed rows, deletes only after a confirmation, and
  stops the engine for the delete before starting it again.
  Reaches here from Settings → Information.
  """

  use HighWireWeb, :live_view

  alias HighWire.{Ble, BlobIndex, BlobPrune, Storage, Timeline}
  alias HighWire.SSB.Sidecar
  alias HighWireWeb.Components.{Nav, Shell}

  # Re-probe while the tab is active; short enough to feel live, long
  # enough that a stream of probes never hammers the engine.
  @reprobe_ms 5_000

  @kinds [:all, :image, :audio, :video, :html, :file]
  @bands [:any, :small, :medium, :large]
  @prune_viewed [
    {"none", "Off"},
    {"7", "the last 7 days"},
    {"30", "the last 30 days"},
    {"90", "the last 90 days"},
    {"365", "the last year"}
  ]
  @prune_ages [
    {"any", "Off"},
    {"30", "30 days ago"},
    {"90", "90 days ago"},
    {"180", "180 days ago"},
    {"365", "1 year ago"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    _ = BlobIndex.ensure_started()

    if connected?(socket) do
      Process.send_after(self(), :reprobe, @reprobe_ms)
      Phoenix.PubSub.subscribe(HighWire.PubSub, BlobIndex.topic())
    end

    {:ok,
     socket
     |> assign_new(:gossip, fn -> %{connected: 0, pulse: 0} end)
     |> assign(:page_title, "Diagnostics")
     |> assign(:report, Timeline.diagnose())
     |> assign(:ble, ble_status())
     |> assign_async(:storage, fn -> {:ok, %{storage: Storage.summary()}} end)
     |> assign(:reprobe_s, div(@reprobe_ms, 1000))
     |> assign(:version, HighWire.version())
     |> assign(:prune, default_prune())
     |> assign(:prune_confirm?, false)
     |> assign(:prune_busy, false)
     |> assign(:prune_note, nil)
     |> assign(:prune_engine, prune_engine())
     |> put_preview(BlobIndex.rows())}
  end

  @impl true
  def handle_info(:reprobe, socket) do
    if connected?(socket) do
      Process.send_after(self(), :reprobe, @reprobe_ms)
    end

    {:noreply,
     socket
     |> assign(:report, Timeline.diagnose())
     |> assign(:ble, ble_status())
     |> assign(:prune_engine, prune_engine())
     |> remeasure_storage()}
  end

  # A blob index sweep landed: the rows the preview reads have changed.
  # Any pending confirmation named the old rows, so it is dropped.
  def handle_info(:updated, socket) do
    {:noreply,
     socket
     |> assign(prune_confirm?: false)
     |> put_preview(BlobIndex.rows())}
  end

  # The engine has stopped, the files are gone, and the engine was asked
  # to start again. Report what happened and recount the preview.
  def handle_info({:prune_result, result}, socket) do
    socket =
      assign(socket, prune_busy: false, prune_confirm?: false, prune_engine: prune_engine())

    case result do
      {:ok, deleted} ->
        gone = MapSet.new(deleted.gone)
        rows = Enum.reject(BlobIndex.rows(), &MapSet.member?(gone, &1.hex))

        {:noreply,
         socket
         |> assign(prune_note: prune_note(deleted))
         |> put_preview(rows)}

      {:error, reason} ->
        socket = assign(socket, prune_note: prune_result_note(reason))

        if files_may_have_changed?(reason),
          do: {:noreply, put_preview(socket, BlobIndex.rows())},
          else: {:noreply, socket}
    end
  end

  # Nothing else sends here but the timers and prune tasks — but a live
  # view that matches only its own messages dies on anything else, and a
  # diagnostics page must not be the thing that falls over.
  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  # The prune preview is its own set of controls: changing one recomputes
  # the preview and drops any pending confirmation.
  @impl true
  def handle_event("prune-filter", params, socket) do
    {:noreply,
     socket
     |> assign(
       prune: prune_from(params),
       prune_confirm?: false,
       prune_note: nil,
       prune_engine: prune_engine()
     )
     |> put_preview(BlobIndex.rows())}
  end

  def handle_event("prune-start", _params, socket) do
    engine = prune_engine()

    if engine != :blocked and removable?(socket) do
      {:noreply, assign(socket, prune_confirm?: true, prune_note: nil, prune_engine: engine)}
    else
      {:noreply, assign(socket, prune_confirm?: false, prune_engine: engine)}
    end
  end

  def handle_event("prune-cancel", _params, socket) do
    {:noreply, assign(socket, :prune_confirm?, false)}
  end

  # Deletes the rows the open confirmation named — the same files the
  # preview counted — and never a fresh set. The engine stops for the
  # delete and starts again after it; both run off the socket because
  # stopping waits out the engine's shutdown.
  def handle_event("prune-confirm", _params, socket) do
    %{prune_confirm?: confirm?, prune_preview: preview, prune_busy: busy} =
      socket.assigns

    engine = prune_engine()

    cond do
      busy ->
        {:noreply, socket}

      confirm? and preview != nil and engine != :blocked ->
        view = self()

        Task.start(fn ->
          send(
            view,
            {:prune_result, Sidecar.with_stopped(fn -> BlobPrune.delete(preview.remove) end)}
          )
        end)

        {:noreply,
         assign(socket,
           prune_confirm?: false,
           prune_busy: true,
           prune_note: nil,
           prune_engine: engine
         )}

      true ->
        {:noreply, assign(socket, prune_confirm?: false, prune_engine: engine)}
    end
  end

  defp put_preview(socket, rows) do
    case BlobPrune.preview(rows, prune_opts(socket.assigns.prune)) do
      {:ok, preview} ->
        assign(socket, prune_preview: preview, prune_error: nil)

      {:error, reason} ->
        assign(socket,
          prune_preview: nil,
          prune_error: prune_error(reason),
          prune_confirm?: false
        )
    end
  end

  defp removable?(socket) do
    socket.assigns.prune_preview != nil and socket.assigns.prune_preview.remove_files > 0
  end

  defp prune_error(:avatars_unavailable),
    do: "Cannot check avatars. Pruning is off until profile data is available."

  defp prune_error(:views_unavailable),
    do: "Cannot check recent views. Pruning is off until view history is available."

  # The engine writes to the same store; deleting under it races its
  # own reads and writes. A sidecar we cannot ask counts as running.
  defp engine_running? do
    try do
      Sidecar.status() in [:ready, :starting, :importing]
    catch
      _kind, _reason -> true
    end
  end

  # The BLE transport runs only when an adapter is configured and an engine
  # is present; the page reports its state without starting anything.
  defp ble_status do
    case Process.whereis(Ble) do
      pid when is_pid(pid) -> ble_call(pid)
      nil -> if Ble.enabled?(), do: :not_running, else: :off
    end
  end

  defp ble_call(pid) do
    Ble.status(pid)
  catch
    :exit, _reason -> :not_running
  end

  defp key_short(key) do
    key |> Base.encode64() |> binary_part(0, 8) |> Kernel.<>("…")
  end

  # What the prune does about the engine: `:idle` when no engine runs or
  # the engine is off, `:cycle` when a running engine HighWire owns is
  # stopped and started again around the delete, and `:blocked` when the
  # running engine belongs to another program and cannot be stopped.
  defp prune_engine do
    cond do
      not engine_running?() -> :idle
      not Sidecar.enabled?() -> :idle
      HighWire.spawn_engine?() -> :cycle
      true -> :blocked
    end
  end

  defp prune_result_note(:engine_not_owned) do
    "The engine belongs to another program. HighWire cannot stop it to prune the store."
  end

  defp prune_result_note({:restart_failed, _reason}) do
    "The files were removed, but the engine did not start again."
  end

  defp prune_result_note({:work_failed, _reason}) do
    "The prune stopped before it finished. Some files may still be there."
  end

  defp prune_result_note(_reason) do
    "The engine could not be stopped. Nothing was removed."
  end

  # A failed restart or a failed delete may still have removed files.
  defp files_may_have_changed?({:restart_failed, _reason}), do: true
  defp files_may_have_changed?({:work_failed, _reason}), do: true
  defp files_may_have_changed?(_reason), do: false

  # `Storage.summary/0` answers from its own few-minute cache, so this is a
  # cheap read most of the time. A walk over a large store takes a while,
  # so keep one in flight and leave the previous numbers on screen.
  defp remeasure_storage(%{assigns: %{storage: %{loading: []}}} = socket) do
    assign_async(socket, :storage, fn -> {:ok, %{storage: Storage.summary()}} end)
  end

  defp remeasure_storage(socket), do: socket

  @impl true
  def render(assigns) do
    ~H"""
    <Shell.app gossip={@gossip}>
      <:rail>
        <Nav.rail_label>On this page</Nav.rail_label>
        <Nav.rail_link href="#engine">Engine views</Nav.rail_link>
        <Nav.rail_link href="#window">Local window</Nav.rail_link>
        <Nav.rail_link href="#ble">BLE transport</Nav.rail_link>
        <Nav.rail_link href="#storage">Storage</Nav.rail_link>
      </:rail>

      <section class="flex-1 overflow-y-auto">
        <div class="mx-auto max-w-2xl px-6 py-10">
          <h1 class="text-xl font-bold text-paper">Diagnostics</h1>
          <p class="mt-2 text-sm text-dim">
            Live health of the engine views the timeline reads from. Re-probes every {@reprobe_s}s while this page is open.
          </p>

          <h2
            id="engine"
            class="mt-8 border-b border-edge pb-2 text-sm font-semibold uppercase tracking-wide text-sub"
          >
            Engine views
          </h2>

          <p class="mt-3 text-sm text-dim">
            Sidecar:
            <span class={sidecar_class(@report.sidecar)}>{sidecar_label(@report.sidecar)}</span>
          </p>

          <ul class="mt-4 space-y-2">
            <li :for={p <- @report.probes} class="flex items-start gap-3 text-sm">
              <span class={level_class(p.level)}>{level_label(p.level)}</span>
              <span class="min-w-0">
                <span class="font-medium text-paper">{p.name}</span>
                <span class="text-dim">: {p.note}</span>
              </span>
            </li>
          </ul>

          <h2
            id="window"
            class="mt-8 border-b border-edge pb-2 text-sm font-semibold uppercase tracking-wide text-sub"
          >
            Local window
          </h2>

          <p :if={@report.window} class="mt-3 text-sm text-dim">
            {@report.window.per_feed} messages per feed · {@report.window.follows} follows · {@report.window.acc} accumulated · {@report.window.messages} in payload
          </p>
          <p :if={is_nil(@report.window)} class="mt-3 text-sm text-dim">
            Timeline is not running.
          </p>

          <h2
            id="ble"
            class="mt-8 border-b border-edge pb-2 text-sm font-semibold uppercase tracking-wide text-sub"
          >
            BLE transport
          </h2>

          <p id="ble-state" class="mt-3 text-sm text-dim">
            <span :if={@ble == :off} id="ble-off">Off</span>
            <span :if={@ble == :not_running} id="ble-not-running">
              Enabled, but not running.
            </span>
            <span :if={is_map(@ble)} id="ble-running">Running</span>
          </p>

          <div :if={is_map(@ble)} id="ble-status" class="mt-4 space-y-3 text-sm">
            <p class="text-dim">
              Outbound dials:
              <span id="ble-outbound" class="text-paper">
                {if @ble.outbound, do: "on", else: "off"}
              </span>
            </p>

            <div>
              <p class="text-dim">Links: {length(@ble.links)}</p>
              <ul :if={@ble.links != []} class="mt-1 space-y-1">
                <li :for={link <- @ble.links} class="flex items-baseline gap-2 text-paper">
                  <span class="font-mono text-xs text-sub">{key_short(link.key)}</span>
                  <span class="text-xs text-dim">{link.role}</span>
                </li>
              </ul>
            </div>

            <div>
              <p class="text-dim">Pending dials: {length(@ble.pending)}</p>
              <p :if={@ble.pending != []} class="mt-1 flex flex-wrap gap-2">
                <span :for={key <- @ble.pending} class="font-mono text-xs text-paper">
                  {key_short(key)}
                </span>
              </p>
            </div>

            <div>
              <p class="text-dim">Nearby keys: {length(@ble.nearby)}</p>
              <p :if={@ble.nearby != []} class="mt-1 flex flex-wrap gap-2">
                <span :for={key <- @ble.nearby} class="font-mono text-xs text-paper">
                  {key_short(key)}
                </span>
              </p>
            </div>
          </div>

          <h2
            id="storage"
            class="mt-8 border-b border-edge pb-2 text-sm font-semibold uppercase tracking-wide text-sub"
          >
            Storage
          </h2>

          <p :if={is_nil(@storage.result)} class="mt-3 text-sm text-dim">
            {if @storage.failed, do: "Could not measure this install.", else: "Measuring the disk…"}
          </p>

          <p :if={@storage.result} class="mt-3 text-sm text-dim">
            {storage_line(@storage.result)}
          </p>

          <ul :if={@storage.result} class="mt-3 space-y-1 text-sm">
            <li :for={area <- @storage.result.areas} class="flex items-baseline justify-between gap-3">
              <span class="min-w-0 truncate text-paper">{area.label}</span>
              <span class="shrink-0 text-dim">{Storage.format(area.bytes)} · {area.files} files</span>
            </li>
          </ul>

          <section
            id="storage-prune"
            class="mt-6 rounded-lg border border-edge bg-panel p-4"
          >
            <div class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
              <h2 class="text-sm font-semibold text-paper">Prune the store</h2>
              <span class="text-[11px] text-faint">Avatars are always kept</span>
            </div>
            <p class="mt-1 text-xs leading-snug text-muted">
              Remove old blobs that are not in use. If a post needs a removed blob, HighWire fetches it again from a peer that still has it.
            </p>
            <p :if={@prune_engine == :cycle} id="prune-cycle" class="mt-2 text-[11px] text-dim">
              Pruning stops the engine, deletes the files, then starts the engine again.
            </p>

            <form
              id="prune-filters"
              phx-change="prune-filter"
              class="mt-4 grid grid-cols-2 gap-3 sm:grid-cols-4"
            >
              <.prune_select
                name="viewed"
                label="Not viewed in"
                value={@prune.viewed}
                options={prune_viewed()}
              />
              <.prune_select
                name="age"
                label="Stored more than"
                value={@prune.age}
                options={prune_ages()}
              />
              <.prune_select
                name="kind"
                label="Type"
                value={@prune.kind}
                options={kind_options()}
              />
              <.prune_select
                name="size"
                label="Size"
                value={@prune.size}
                options={band_options()}
              />
            </form>

            <p :if={@prune_error} id="prune-error" class="mt-4 text-xs text-warn">
              {@prune_error}
            </p>

            <div
              :if={@prune_preview}
              id="prune-preview"
              class="mt-4 flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1 rounded-md border border-edge-soft bg-app px-3 py-2.5"
            >
              <p id="prune-remove" class="text-sm font-medium text-paper">
                Remove {files(@prune_preview.remove_files)} ({Storage.format(
                  @prune_preview.remove_bytes
                )})
              </p>
              <p id="prune-kept" class="text-xs text-dim">
                Kept: {kept_summary(@prune_preview)}
              </p>
            </div>

            <p
              :if={@prune_engine == :blocked}
              id="prune-running"
              class="mt-3 text-xs text-warn"
            >
              The engine belongs to another program. HighWire cannot stop it to prune the store.
            </p>

            <div
              :if={@prune_preview && !@prune_confirm?}
              class="mt-3 flex flex-wrap items-center gap-3"
            >
              <button
                type="button"
                phx-click="prune-start"
                disabled={
                  @prune_preview.remove_files == 0 or @prune_busy or @prune_engine == :blocked
                }
                class="rounded-md border border-edge bg-raised px-3 py-1.5 text-xs font-medium text-paper transition hover:bg-active disabled:cursor-not-allowed disabled:opacity-50"
              >
                {if @prune_busy, do: "Pruning…", else: "Prune #{files(@prune_preview.remove_files)}…"}
              </button>
              <span :if={@prune_busy} class="text-xs text-dim">
                Stopping the engine, removing files, starting the engine…
              </span>
            </div>

            <div
              :if={@prune_confirm?}
              id="prune-confirm"
              class="mt-3 rounded-md border border-edge bg-app p-3"
            >
              <p class="text-xs text-paper">
                Delete {files(@prune_preview.remove_files)} ({Storage.format(
                  @prune_preview.remove_bytes
                )})? Store files and image-cache copies are removed. This cannot be undone.
              </p>
              <div class="mt-2 flex flex-wrap gap-2">
                <button
                  type="button"
                  phx-click="prune-confirm"
                  class="rounded-md border border-edge bg-raised px-3 py-1.5 text-xs font-medium text-bad transition hover:bg-active"
                >
                  Delete {files(@prune_preview.remove_files)}
                </button>
                <button
                  type="button"
                  phx-click="prune-cancel"
                  class="rounded-md border border-edge px-3 py-1.5 text-xs text-sub transition hover:bg-raised hover:text-paper"
                >
                  Cancel
                </button>
              </div>
            </div>

            <p :if={@prune_note} id="prune-note" class="mt-3 text-xs text-muted">
              {@prune_note}
            </p>
          </section>

          <p class="mt-10 text-xs text-dim">HighWire {@version} · diagnostics</p>
        </div>
      </section>
    </Shell.app>
    """
  end

  defp prune_select(assigns) do
    ~H"""
    <label class="flex min-w-0 flex-col gap-1.5 text-[11px] font-medium uppercase tracking-wide text-faint">
      {@label}
      <select
        name={@name}
        class="w-full rounded-md border border-edge bg-input px-2 py-1.5 text-xs font-normal normal-case tracking-normal text-paper focus:border-focus focus:outline-none"
      >
        <option :for={{value, label} <- @options} value={value} selected={@value == value}>
          {label}
        </option>
      </select>
    </label>
    """
  end

  defp default_prune, do: %{viewed: "30", age: "30", kind: "all", size: "any"}

  defp prune_from(params) do
    %{
      viewed: allowed(Map.get(params, "viewed"), codes(@prune_viewed), "30"),
      age: allowed(Map.get(params, "age"), codes(@prune_ages), "30"),
      kind: allowed(Map.get(params, "kind"), Enum.map(@kinds, &Atom.to_string/1), "all"),
      size: allowed(Map.get(params, "size"), Enum.map(@bands, &Atom.to_string/1), "any")
    }
  end

  defp allowed(value, values, default), do: if(value in values, do: value, else: default)
  defp codes(pairs), do: Enum.map(pairs, &elem(&1, 0))

  defp prune_opts(prune) do
    %{
      viewed_days: days(prune.viewed),
      min_age_days: days(prune.age),
      kind: String.to_existing_atom(prune.kind),
      band: String.to_existing_atom(prune.size)
    }
  end

  defp days(value) when value in ["none", "any"], do: 0
  defp days(value), do: String.to_integer(value)

  defp files(count), do: "#{count} #{if count == 1, do: "file", else: "files"}"

  defp kept_summary(preview) do
    parts =
      [
        kept_part(preview.avatars, "avatar", "avatars"),
        kept_part(preview.viewed, "viewed", "viewed"),
        kept_part(preview.recent, "recent", "recent")
      ]
      |> Enum.reject(&is_nil/1)

    case parts do
      [] -> "none"
      _ -> Enum.join(parts, " · ")
    end
  end

  defp kept_part(0, _one, _many), do: nil
  defp kept_part(1, one, _many), do: "1 #{one}"
  defp kept_part(count, _one, many), do: "#{count} #{many}"

  defp prune_note(%{deleted: 0, failed: 0}), do: "Nothing was removed."

  defp prune_note(%{deleted: deleted, freed: freed, failed: 0}) do
    "Deleted #{files(deleted)}, freed #{Storage.format(freed)}."
  end

  defp prune_note(%{deleted: deleted, freed: freed, failed: failed}) do
    "Deleted #{files(deleted)}, freed #{Storage.format(freed)}; #{failed} could not be removed."
  end

  defp kinds, do: @kinds
  defp bands, do: @bands
  defp prune_viewed, do: @prune_viewed
  defp prune_ages, do: @prune_ages

  defp kind_label(:all), do: "Any"
  defp kind_label(:image), do: "Images"
  defp kind_label(:audio), do: "Audio"
  defp kind_label(:video), do: "Video"
  defp kind_label(:html), do: "HTML"
  defp kind_label(:file), do: "Files"

  defp band_label(:any), do: "Any"
  defp band_label(:small), do: "< 100 KB"
  defp band_label(:medium), do: "< 1 MB"
  defp band_label(:large), do: "> 1 MB"

  defp kind_options, do: Enum.map(kinds(), &{Atom.to_string(&1), kind_label(&1)})
  defp band_options, do: Enum.map(bands(), &{Atom.to_string(&1), band_label(&1)})

  defp storage_line(summary) do
    "#{Storage.format(summary.total)} on disk · measured #{Storage.age(summary.measured_at)}."
  end

  defp level_class(:ok), do: "shrink-0 text-ok"
  defp level_class(:warn), do: "shrink-0 text-warn"
  defp level_class(:fail), do: "shrink-0 text-bad"

  defp level_label(:ok), do: "OK"
  defp level_label(:warn), do: "WARN"
  defp level_label(:fail), do: "FAIL"

  defp sidecar_class(:ready), do: "text-ok"
  defp sidecar_class(:down), do: "text-bad"
  defp sidecar_class(_), do: "text-warn"

  defp sidecar_label(:ready), do: "ready"
  defp sidecar_label(:down), do: "down"
  defp sidecar_label(:disabled), do: "disabled"
  defp sidecar_label(other), do: to_string(other)
end
