defmodule HighWireWeb.NetworkLiveTest do
  use HighWireWeb.ConnCase

  import Phoenix.LiveViewTest

  alias HighWire.SSB.Network
  alias HighWire.Timeline
  alias HighWireWeb.NetworkLive

  # Answers Client.call/4 without a network: a method name maps to the
  # reply the fixture was built with, so a test can play engine reports
  # to Timeline on demand.
  defmodule PollClient do
    @moduledoc false
    use GenServer

    # A caller that passes itself hears {:poll, name} for every RPC that
    # goes out, so a test can pin which calls a poll makes.
    def start(table, owner \\ nil) do
      {:ok, pid} = GenServer.start_link(__MODULE__, {table, owner})
      pid
    end

    @impl true
    def init({table, owner}), do: {:ok, {table, owner}}

    @impl true
    def handle_call({:call, name, _args}, _from, {table, owner} = state) do
      key = Enum.join(name, ".")
      if is_pid(owner), do: send(owner, {:poll, key})
      {:reply, lookup(table, key), state}
    end

    # The table is a map, or an Agent that holds one when a test changes
    # a reply between polls.
    defp lookup(table, key) when is_map(table),
      do: Map.get(table, key, {:error, :methodnotfound})

    defp lookup(agent, key),
      do: Agent.get(agent, &Map.get(&1, key, {:error, :methodnotfound}))
  end

  setup do
    # A stale overrides file from another run would move the pressed
    # profile out from under these assertions.
    File.rm(Network.path())
    :ok
  end

  describe "rail network link" do
    test "sits above the page's rail content and links to the network page", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/network")

      # The rail entry is the general way in; it stays above the page's
      # own anchors so a long index cannot push it out of reach.
      assert html =~ ~s(id="rail-network")
      assert html =~ ~s(href="/network")
      assert html =~ ~s(aria-label="Network")

      {network, _} = :binary.match(html, ~s(id="rail-network"))
      {page_index, _} = :binary.match(html, "On this page")
      assert network < page_index
    end
  end

  describe "network profile switcher" do
    test "renders both profiles with the current one pressed", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/network")

      assert html =~ "Which network"
      assert html =~ "Network set to:"
      assert html =~ "Development"
      assert html =~ "Mainnet"
      assert html =~ ~s(phx-click="switch_network")

      # Exactly one control per profile, the active one pressed — a
      # fresh overrides file leaves the development profile current.
      assert [_] = Regex.scan(~r/phx-value-network="mainnet"/, html)
      assert [_] = Regex.scan(~r/phx-value-network="dev"/, html)
      assert html =~ ~r/phx-value-network="dev"[^>]*aria-pressed="true"/
      assert html =~ ~r/phx-value-network="mainnet"[^>]*aria-pressed="false"/
    end

    test "switching while the engine is disabled fails with an explanation", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/network")

      view
      |> element("button[phx-value-network=mainnet]")
      |> render_click()

      # The disabled-engine answer can land before the first render, so
      # assert the settled outcome rather than the transient notice —
      # once the view has it, not a fixed span after the click.
      html = wait_for_switch_answer(view)
      assert html =~ "disabled in this configuration"
    end

    test "re-clicking the active profile is a no-op", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/network")

      html =
        view
        |> element("button[phx-value-network=dev]")
        |> render_click()

      refute html =~ "Switching to"
    end

    test "an engine HighWire did not start keeps its network and address book", %{conn: conn} do
      outside = external_engine_home()

      {:ok, _view, html} = live(conn, "/network")

      assert html =~ "This service runs outside HighWire"
      # No control offers a rewrite of a file HighWire does not own.
      refute html =~ ~s(phx-click="switch_network")
      refute html =~ ~s(phx-click="suppress-preview")
      refute File.exists?(Path.join(outside, ".ssberl"))
    end
  end

  describe "dialer controls (engine down)" do
    test "are present but disabled when the engine is not answering", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/network")

      assert html =~ "Dialer"
      assert html =~ "Turn auto-dial on"
      assert html =~ "Dial now"
      assert html =~ "auto-dial unknown"

      # A cache-seeded report has no live engine to command, so the
      # controls disable and the notice says the numbers are the cache's.
      assert html =~ "The local service is not answering"
      assert html =~ ~r/<button[^>]*phx-click="dialer-toggle"[^>]*disabled/
      assert html =~ ~r/<button[^>]*phx-click="dialer-trigger"[^>]*disabled/
    end
  end

  describe "known peers (engine down)" do
    test "sections still open on the cached report, each saying what it lacks", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/network")

      # The page no longer hides behind a nil report: it opens on the
      # peer cache, so every section stands and states what it knows.
      assert html =~ "The local service is not answering"
      assert html =~ "Connections ·"
      assert html =~ "No peers connected."
      assert html =~ "All known peers (history) · 0"
      assert html =~ "The address book is empty"
      assert html =~ "Recent dials"
    end

    test "the rail jump-links every section", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/network")

      for href <-
            ~w(which-network dialer join-a-pub add-a-peer constellation connections known-peers dials) do
        assert html =~ ~s(href="##{href}")
      end
    end
  end

  # A fresh identity's address book starts empty, so this is the only
  # control on the page that reaches out to a host the reader names.
  describe "join a pub" do
    test "offers an invite field and a join button", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/network")

      assert html =~ "Join a pub"
      assert html =~ ~s(id="invite-code")
      assert html =~ ~s(name="invite")
      assert html =~ "host:port:@key.ed25519~seed"
      assert html =~ ~s(phx-submit="redeem-invite")
      assert html =~ "Join a pub"
    end

    test "an empty field answers with a prompt rather than an error", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/network")

      view
      |> form("form[phx-submit=redeem-invite]", %{invite: "   "})
      |> render_submit()

      assert render(view) =~ "Paste an invite code to join a pub."
    end

    test "text that is not an invite says what one looks like", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/network")

      view
      |> form("form[phx-submit=redeem-invite]", %{invite: "not-an-invite"})
      |> render_submit()

      assert render(view) =~ "That is not a valid invite code"
      assert render(view) =~ "host:port:@key.ed25519~seed"
    end

    test "a room invite is named as a room, not refused as malformed", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/network")

      code =
        "net:room.example.org:31008~shs:#{Base.encode64(:enacl.randombytes(32))}" <>
          ":SSB+Room+PSK3TLYC2T86EHQCUHBUHASCASE18JBV24="

      view
      |> form("form[phx-submit=redeem-invite]", %{invite: code})
      |> render_submit()

      assert render(view) =~ "That is a room invite"
      assert render(view) =~ "joining a room needs a client that supports rooms"
      refute render(view) =~ "That is not a valid invite code"
      refute render(view) =~ "Joining room.example.org"
    end

    test "typing survives the periodic re-render", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/network")

      view
      |> form("form[phx-change=invite-type]", %{invite: "pub.example.org:8008:@key"})
      |> render_change()

      # The report is polled every few seconds; a field held only in the
      # DOM would lose its text to the next tick.
      assert render(view) =~ ~s(value="pub.example.org:8008:@key")
    end
  end

  # The invite is spent at the pub the moment `use` succeeds, so an
  # announce failure must not read as something to retry.
  describe "invite outcome wording" do
    test "a successful join names the pub it joined" do
      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

      {:noreply, socket} =
        NetworkLive.handle_info(
          {:invite_result, {:ok, %{host: "pub.example.org", port: 8008}}},
          socket
        )

      assert socket.assigns.invite_notice =~ "Joined pub.example.org:8008"
      refute socket.assigns.redeeming
    end

    test "an announce failure reads as joined-but-not-yet-listed" do
      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

      {:noreply, socket} =
        NetworkLive.handle_info({:invite_result, {:error, {:announce, :boom}}}, socket)

      assert socket.assigns.invite_notice =~ "could not announce"
    end

    test "an unreachable pub names the address as the thing to check" do
      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

      {:noreply, socket} =
        NetworkLive.handle_info({:invite_result, {:error, {:connect, :econnrefused}}}, socket)

      assert socket.assigns.invite_notice =~ "Could not reach the pub"
    end
  end

  # Adding an address is the weaker half of the same first connection:
  # it records where something lives and follows nobody.
  describe "add a peer by address" do
    test "offers an address field and an add button", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/network")

      assert html =~ "Add a peer"
      assert html =~ ~s(id="peer-address")
      assert html =~ ~s(name="peer")
      assert html =~ "net:host:port~shs:key"
      assert html =~ ~s(phx-submit="add-peer")
      assert html =~ "Add peer"
    end

    test "says adding an address does not follow the peer", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/network")

      assert html =~ "This does not follow the peer"
    end

    test "an empty field answers with a prompt", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/network")

      view
      |> form("form[phx-submit=add-peer]", %{peer: "  "})
      |> render_submit()

      assert render(view) =~ "Paste a peer address to add it."
    end

    test "text that is not an address says what one looks like", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/network")

      view
      |> form("form[phx-submit=add-peer]", %{peer: "not-an-address"})
      |> render_submit()

      assert render(view) =~ "That is not a valid address"
      assert render(view) =~ "net:host:port~shs:key"
    end

    test "typing survives the periodic re-render", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/network")

      view
      |> form("form[phx-change=peer-type]", %{peer: "net:pub.example.org:8008~shs:key"})
      |> render_change()

      assert render(view) =~ ~s(value="net:pub.example.org:8008~shs:key")
    end
  end

  describe "add-peer outcome wording" do
    test "a saved address names what the dialer does next" do
      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

      {:noreply, socket} = NetworkLive.handle_info({:peer_result, :ok}, socket)

      assert socket.assigns.peer_notice =~ "Address saved"
      refute socket.assigns.adding_peer
    end

    test "a failed announce names the reason" do
      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

      {:noreply, socket} =
        NetworkLive.handle_info({:peer_result, {:error, {:announce, :offline}}}, socket)

      assert socket.assigns.peer_notice =~ "offline"
    end
  end

  # The engine cannot run under test, so the report-present half of the
  # page is rendered directly: build the assigns a live session would
  # hold and call render/1. Same template, same helpers.
  describe "render with a live report" do
    test "shows connections, the address book, and recent dials" do
      html =
        render_with_report(%{
          "enabled" => true,
          "cap" => 8,
          "connections" => ["@alice.ed25519"],
          "lanCandidates" => 2,
          "autoconnectCandidates" => 5,
          "knownPeers" => [
            %{
              "address" => "net:192.168.1.10:8008~shs:bobkey",
              "source" => "pub",
              "autoconnect" => true
            },
            %{"address" => "net:10.0.0.2:8008~shs:carolkey", "autoconnect" => false}
          ],
          "dialTry" => [
            %{"addr" => "net:192.168.1.10:8008~shs:bobkey", "attempts" => 0, "lastTry" => 1},
            %{"addr" => "net:10.0.0.2:8008~shs:carolkey", "attempts" => 3, "lastTry" => 1}
          ]
        })

      # Dialer: on, with the off toggle offered.
      assert html =~ "auto-dial on"
      assert html =~ "Turn auto-dial off"
      assert html =~ "Dial now"
      refute html =~ ~r/<button[^>]*phx-click="dialer-toggle"[^>]*disabled/
      refute html =~ ~r/<button[^>]*phx-click="dialer-trigger"[^>]*disabled/

      # Connections: one row, address shortened to the 9-char id form.
      assert html =~ "Connections · 1 / 8"
      assert html =~ "alice.ed2"

      # Known peers: host:port shown, full address in the title,
      # source and auto/manual badges.
      assert html =~ "All known peers (history) · 2"
      assert html =~ "192.168.1.10:8008"
      assert html =~ ~s(title="net:192.168.1.10:8008~shs:bobkey")
      assert html =~ "pub"
      assert html =~ "auto"
      assert html =~ "manual"

      # Recent dials: ok vs failing counts.
      assert html =~ "Recent dials"
      assert html =~ "ok"
      assert html =~ "3 fails"
    end

    test "each known peer shows an identicon, its name, and where it lives" do
      report = %{
        "enabled" => true,
        "connections" => [],
        "dialTry" => [],
        "knownPeers" => [
          %{"address" => "net:192.168.1.10:8008~shs:bobkey", "autoconnect" => true}
        ]
      }

      bob = "@bobkey.ed25519"

      html =
        render_with_report(report, %{profiles: %{bob => %{name: "Bobs Pub", image: nil}}})

      # The alias — not the raw key — names the row, over the host:port;
      # the full address stays in the hover title.
      assert html =~ "Bobs Pub"
      assert html =~ "192.168.1.10:8008"
      assert html =~ ~s(title="net:192.168.1.10:8008~shs:bobkey")
      refute html =~ "bobkey.ed"

      # The identicon is keyed by the feed id the address carries, so it
      # is that peer's tile, not a placeholder.
      assert html =~ HighWire.Avatar.identicon_url(bob)

      # Without an alias the row falls back to the short id, not the
      # full base64 key.
      unaliased = render_with_report(report)
      assert unaliased =~ "bobkey.ed"
    end

    test "auto-dial off offers the on toggle" do
      html = render_with_report(%{"enabled" => false, "connections" => [], "dialTry" => []})

      assert html =~ "auto-dial off"
      assert html =~ "Turn auto-dial on"
      assert html =~ "Auto-dial is off. Turn it on to dial now."
    end

    # The page draws the shared network report, and the poll behind it
    # can still be showing the setting from before the click. The
    # setting the engine accepted holds until a report agrees.
    test "a setting just accepted outranks a report that predates it" do
      held = {true, System.monotonic_time(:millisecond) + 30_000}

      html =
        render_with_report(
          %{"enabled" => false, "connections" => [], "dialTry" => []},
          %{dial_setting: held}
        )

      assert html =~ "auto-dial on"
      assert html =~ "Turn auto-dial off"
      assert html =~ ~s(aria-pressed="true")
    end

    test "a hold that has run out leaves the report to answer" do
      stale = {true, System.monotonic_time(:millisecond) - 1}

      html =
        render_with_report(
          %{"enabled" => false, "connections" => [], "dialTry" => []},
          %{dial_setting: stale}
        )

      assert html =~ "auto-dial off"
      assert html =~ "Turn auto-dial on"
    end

    test "the enable answer holds the new setting" do
      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

      socket =
        %{
          socket
          | assigns: Map.merge(socket.assigns, %{active: false, report: %{"enabled" => false}})
        }

      {:noreply, socket} =
        NetworkLive.handle_info({:dialer_result, :enable, {:ok, %{}}}, socket)

      assert socket.assigns.dialing == false
      assert {true, _deadline} = socket.assigns.dial_setting
    end

    # The engine skips its passes while auto-dial is off, so the round
    # cannot run without it: the button disables rather than quietly
    # changing the setting, and a click on a stale page says why.
    test "dial now is disabled while auto-dial is off" do
      html = render_with_report(%{"enabled" => false, "connections" => [], "dialTry" => []})

      assert html =~ ~r/<button[^>]*phx-click="dialer-trigger"[^>]*disabled/
    end

    test "a dial round while auto-dial is off says to turn it on" do
      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

      socket =
        %{
          socket
          | assigns: Map.merge(socket.assigns, %{active: false, report: %{"enabled" => false}})
        }

      {:noreply, socket} = NetworkLive.handle_event("dialer-trigger", %{}, socket)

      assert socket.assigns.dialing == false
      assert socket.assigns.dial_notice == "Turn auto-dial on to dial now."
      assert socket.assigns.dial_setting == nil
    end

    test "a dial round on an enabled dialer leaves the switch alone" do
      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

      socket = %{socket | assigns: Map.merge(socket.assigns, %{active: false})}

      {:noreply, socket} =
        NetworkLive.handle_info({:dialer_result, :trigger, {:ok, %{}}}, socket)

      assert socket.assigns.dial_notice == "Dial round started."
      assert socket.assigns.dial_setting == nil
    end

    # The click's answer lands, then the immediate tick writes the
    # shared poll's older report over the assign. Without the hold the
    # button would snap back to its pre-click state until the poll's
    # own beat caught up — the failure the hold exists to prevent.
    test "a stale poll landing after the click does not undo it" do
      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

      socket = %{socket | assigns: Map.merge(socket.assigns, %{active: false})}

      {:noreply, socket} =
        NetworkLive.handle_info({:dialer_result, :enable, {:ok, %{}}}, socket)

      # What the tick's Timeline.network() hands back: the poll that ran
      # before the click.
      socket =
        %{socket | assigns: Map.put(socket.assigns, :report, %{"enabled" => false})}

      html =
        render_with_report(
          socket.assigns.report,
          %{dial_setting: socket.assigns.dial_setting}
        )

      assert html =~ "auto-dial on"
      assert html =~ "Turn auto-dial off"
      refute html =~ "Turn auto-dial on"
    end

    test "known peers beyond the cap are truncated with a count line" do
      peers =
        for i <- 1..52 do
          %{"address" => "net:10.0.0.#{i}:8008~shs:key#{i}", "autoconnect" => true}
        end

      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => [],
          "knownPeers" => peers,
          "dialTry" => []
        })

      assert html =~ "All known peers (history) · 52"
      assert html =~ "10.0.0.51:8008"
      assert html =~ "10.0.0.52:8008"
    end

    test "the address book opens on a page, and Show all lifts the cap" do
      peers =
        for i <- 1..120 do
          %{"address" => "net:10.0.0.#{i}:8008~shs:key#{i}", "autoconnect" => true}
        end

      html =
        render_with_report(
          %{"enabled" => true, "connections" => [], "knownPeers" => peers, "dialTry" => []},
          %{known_peers_cap: 100}
        )

      assert html =~ "Showing first 100 of 120."
      assert html =~ ~s(phx-click="show-all-peers")

      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
      assert socket.assigns.known_peers_cap == 100

      {:noreply, socket} = NetworkLive.handle_event("show-all-peers", %{}, socket)
      assert socket.assigns.known_peers_cap == :all
    end

    test "marks known peers that never answered as no reply" do
      peers = [%{"address" => "net:dead.example:8008~shs:key", "autoconnect" => true}]

      html =
        render_with_report(
          %{
            "enabled" => true,
            "connections" => [],
            "knownPeers" => peers,
            "dialTry" => []
          },
          %{
            peer_meta: %{
              "net:dead.example:8008~shs:key" => %{"dial_attempts" => 5, "dial_ok_at" => 0}
            }
          }
        )

      assert html =~ "no reply"
      assert html =~ "dialed 5 times"
    end

    test "does not badge a peer with fewer than the threshold of failures" do
      peers = [%{"address" => "net:transient.example:8008~shs:key", "autoconnect" => true}]

      html =
        render_with_report(
          %{
            "enabled" => true,
            "connections" => [],
            "knownPeers" => peers,
            "dialTry" => []
          },
          %{
            peer_meta: %{
              "net:transient.example:8008~shs:key" => %{"dial_attempts" => 1, "dial_ok_at" => 0}
            }
          }
        )

      refute html =~ "no reply"
    end

    test "does not badge a peer that has answered at least once" do
      peers = [%{"address" => "net:flap.example:8008~shs:key", "autoconnect" => true}]

      html =
        render_with_report(
          %{
            "enabled" => true,
            "connections" => [],
            "knownPeers" => peers,
            "dialTry" => []
          },
          %{
            peer_meta: %{
              "net:flap.example:8008~shs:key" => %{"dial_attempts" => 10, "dial_ok_at" => 1_000}
            }
          }
        )

      refute html =~ "no reply"
    end

    test "empty sections say so" do
      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => [],
          "knownPeers" => [],
          "dialTry" => []
        })

      assert html =~ "No peers connected."
      assert html =~ "The address book is empty"
      assert html =~ "Nothing dialed yet."
      assert html =~ "Quiet sky"
    end

    test "the constellation draws each rung of the connectivity ladder" do
      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => ["@alice.ed25519"],
          "knownPeers" => [
            %{"address" => "net:192.168.1.10:8008~shs:bobkey", "autoconnect" => true}
          ],
          "dialTry" => [
            %{"addr" => "net:10.0.0.2:8008~shs:carolkey", "attempts" => 3, "lastTry" => 1},
            %{"addr" => "net:10.0.0.3:8008~shs:davekey", "attempts" => 0, "lastTry" => 1}
          ]
        })

      assert html =~ ~s(id="constellation")
      # Only a session we hold is green; an address whose last handshake
      # worked is blue; one we are backing off after is an amber open
      # ring — still trying, so it carries less ink than a state we
      # have attained; a book entry with no dial record is plain grey.
      assert html =~ ~s(class="fill-dot-ok gossip-node-flare")
      assert html =~ ~s(class="fill-info")
      assert html =~ ~s(class="fill-none stroke-warn")
      assert html =~ ~s(r="3.5")
      assert html =~ "10.0.0.2:8008"
      assert html =~ "10.0.0.3:8008"
      assert html =~ "192.168.1.10:8008"
      assert html =~ ~s(role="img")
      assert html =~ "1 connected"
      refute html =~ "Quiet sky"
    end

    test "constellation nodes hold their positions across reordering" do
      peers =
        for i <- 1..5 do
          %{"address" => "net:10.0.0.#{i}:8008~shs:key#{i}", "autoconnect" => true}
        end

      sky = fn known ->
        html =
          render_with_report(%{
            "enabled" => true,
            "connections" => [],
            "dialTry" => [],
            "knownPeers" => known
          })

        [_, block] =
          Regex.run(~r/(<svg[^>]*viewBox="0 0 640 350"[^>]*>.*?<\/svg>)/s, html)

        Regex.scan(~r/cx="([\d.]+)" cy="([\d.]+)" r="3\.5"/, block)
        |> Enum.map(fn [_, x, y] -> {x, y} end)
        |> MapSet.new()
      end

      assert sky.(peers) == sky.(Enum.reverse(peers))
      assert MapSet.size(sky.(peers)) == 5
    end

    test "two keys hashing to nearly the same spot still draw as two dots" do
      # Two ids whose hash buckets sit within a few slices of each
      # other — the near-tie the spot-claiming pass exists to
      # separate. Found at run time, so the test rides whatever
      # phash2 does rather than pinning a particular pair.
      near =
        for i <- 1..300 do
          {:erlang.phash2("@near#{i}.ed25519", 10_000), "@near#{i}.ed25519"}
        end

      [{_b1, one}, {_b2, two}] =
        near
        |> Enum.sort()
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.find(fn [{b1, _}, {b2, _}] -> b2 - b1 <= 100 end)

      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => [one, two],
          "dialTry" => [],
          "knownPeers" => []
        })

      assert html =~ "connected · 2"

      [_, block] = Regex.run(~r/(<svg[^>]*viewBox="0 0 640 350"[^>]*>.*?<\/svg>)/s, html)

      # Unclaimed, these two land a pixel or two apart — five peers
      # reading as four dots. Now each keeps its own spot.
      assert [{x1, y1}, {x2, y2}] =
               Regex.scan(~r/cx="([\d.]+)" cy="([\d.]+)" r="5"/, block)
               |> Enum.map(fn [_, x, y] -> {String.to_float(x), String.to_float(y)} end)

      assert :math.sqrt((x2 - x1) * (x2 - x1) + (y2 - y1) * (y2 - y1)) >= 10.0
    end

    test "the constellation tethers autoconnect peers and leaves retries on the ring" do
      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => [],
          "dialTry" => [
            %{"addr" => "net:10.0.0.2:8008~shs:carolkey", "attempts" => 1, "lastTry" => 1}
          ],
          "knownPeers" => [
            %{"address" => "net:192.168.1.10:8008~shs:bobkey", "autoconnect" => true},
            %{"address" => "net:10.9.9.9:8008~shs:manualkey", "autoconnect" => false}
          ]
        })

      # A peer we are not connected to gets a mark on its rung and no
      # spoke — a sky full of spokes read as fireworks, not as a
      # network. Retrying peers are open rings, not solid dots, and
      # nothing is tethered out to them. Autoconnect entries in the
      # address book stay dashed; the manual entry floats untethered,
      # its address appearing only as a node tooltip and a list row.
      assert html =~ ~s(class="fill-none stroke-warn")
      refute html =~ ~r/<line[^>]*stroke-warn/s
      assert html =~ "stroke-dasharray"
      assert html =~ "10.9.9.9:8008"
      # Hit targets exist behind the clickable nodes.
      assert html =~ ~s(phx-click="sky-select")
    end

    test "a peer is drawn once, on the innermost rung it qualifies for" do
      carol = "net:10.0.0.2:8008~shs:carolkey"
      dave = "net:10.0.0.9:8008~shs:davekey"

      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => ["@carolkey.ed25519"],
          "dialTry" => [
            %{"addr" => carol, "attempts" => 0, "lastTry" => 1},
            %{"addr" => dave, "attempts" => 4, "lastTry" => 1}
          ],
          "knownPeers" => [
            %{"address" => carol, "autoconnect" => true},
            %{"address" => dave, "autoconnect" => true}
          ]
        })

      # Carol holds a session, so her dial row and her address-book row
      # are both dropped rather than drawn again on an outer rung; Dave
      # has dial history, so his book entry is dropped too.
      assert html =~ "connected · 1"
      assert html =~ "reached · 0"
      assert html =~ "retrying · 1"
      assert html =~ "never tried · 0"

      refute html =~ ~s(key="ok-#{carol}")
      refute html =~ ~s(key="known-#{carol}")
      refute html =~ ~s(key="known-#{dave}")
      assert html =~ ~s(key="retry-#{dave}")
    end

    test "the same identity at two addresses is still one dot" do
      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => [],
          "knownPeers" => [],
          "dialTry" => [
            %{"addr" => "net:10.0.0.2:8008~shs:carolkey", "attempts" => 1, "lastTry" => 2},
            %{"addr" => "net:10.0.0.7:8008~shs:carolkey", "attempts" => 5, "lastTry" => 1}
          ]
        })

      # The most recently tried address wins; the other is the same peer.
      assert html =~ "retrying · 1"
      assert html =~ ~s(key="retry-net:10.0.0.2:8008~shs:carolkey")
      refute html =~ ~s(key="retry-net:10.0.0.7:8008~shs:carolkey")
    end

    test "each ring names itself and counts what it carries" do
      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => ["peer-one"],
          "dialTry" => [
            %{"addr" => "net:10.0.0.2:8008~shs:carolkey", "attempts" => 2, "lastTry" => 1}
          ],
          "knownPeers" => []
        })

      assert html =~ "connected · 1"
      assert html =~ "reached · 0"
      assert html =~ "retrying · 1"
      assert html =~ "never tried · 0"
    end

    test "peer names are drawn but hidden until the node is hovered" do
      html = render_with_report(%{"enabled" => true, "connections" => ["peer-one"]})

      assert html =~ "sky-label"
      assert html =~ "opacity-0 transition-opacity group-hover:opacity-100"
      # A hidden name must not become an invisible hover zone.
      assert html =~ ~s(pointer-events="none")
    end

    test "selecting a peer highlights its node ring and list row" do
      report = %{
        "enabled" => true,
        "connections" => [],
        "dialTry" => [],
        "knownPeers" => [
          %{"address" => "net:192.168.1.10:8008~shs:bobkey", "autoconnect" => true}
        ]
      }

      unselected = render_with_report(report)
      refute unselected =~ "stroke-accent"
      refute unselected =~ ~s(data-target="net:)

      selected =
        render_with_report(report, %{selected: "net:192.168.1.10:8008~shs:bobkey"})

      assert selected =~ "stroke-accent"
      # The scroll hook carries the selection to the browser.
      assert selected =~ ~s(phx-hook="SkyScroll")
      assert selected =~ ~s(data-target="net:192.168.1.10:8008~shs:bobkey")
    end

    test "sky-select toggles the selection" do
      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
      addr = "net:192.168.1.10:8008~shs:bobkey"

      {:noreply, socket} =
        NetworkLive.handle_event("sky-select", %{"addr" => addr}, socket)

      assert socket.assigns.selected == addr

      # A second click on the same peer retires the selection.
      {:noreply, socket} =
        NetworkLive.handle_event("sky-select", %{"addr" => addr}, socket)

      assert socket.assigns.selected == nil
    end

    test "live nodes flare with the gossip pulse and link to profiles" do
      html =
        render_with_report(
          %{
            "enabled" => true,
            "connections" => ["@alice.ed25519"],
            "dialTry" => [],
            "knownPeers" => []
          },
          %{gossip: %{connected: 1, pulse: 4}}
        )

      assert html =~ "gossip-node-flare"
      assert html =~ ~s(key="4")
      assert html =~ "/profile?"
    end

    test "the rail jump-links every rendered section" do
      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => [],
          "knownPeers" => [],
          "dialTry" => []
        })

      assert html =~ ~s(href="#which-network")
      assert html =~ ~s(href="#dialer")
      assert html =~ ~s(href="#join-a-pub")
      assert html =~ ~s(href="#add-a-peer")
      assert html =~ ~s(href="#constellation")
      assert html =~ ~s(href="#connections")
      assert html =~ ~s(href="#known-peers")
      assert html =~ ~s(href="#dials")
    end
  end

  # The manifest is the engine's account of what it answers. Read once per
  # connection and reused, so a poll never asks again for a method the
  # engine has already said it does not serve.
  describe "the engine's method list" do
    test "is read once per connection, and again for a new one" do
      table = %{
        "manifest" => {:ok, %{"gossip" => %{"peers" => "async"}}},
        "gossip.peers" => {:ok, %{"enabled" => true, "connections" => [], "dialTry" => []}},
        "admin.peers.known" => {:ok, []}
      }

      up = PollClient.start(table, self())
      {:noreply, state} = Timeline.handle_info({:network, 1}, network_poll_state(up))

      assert_received {:poll, "manifest"}

      # The next poll of the same connection reuses what it read.
      {:noreply, state} = Timeline.handle_info({:network, 1}, state)
      refute_received {:poll, "manifest"}

      # A reconnect hands over a new client, whose engine has its own
      # method list, so that one is read again.
      down = PollClient.start(table, self())
      {:noreply, _state} = Timeline.handle_info({:network, 1}, %{state | client: down})
      assert_received {:poll, "manifest"}
    end

    test "a read that fails is tried again on the next poll" do
      {:ok, table} = Agent.start_link(fn -> %{"manifest" => {:error, :timeout}} end)

      up = PollClient.start(table, self())
      {:noreply, state} = Timeline.handle_info({:network, 1}, network_poll_state(up))
      assert state.network["seeded"]

      Agent.update(table, fn table ->
        table
        |> Map.put("manifest", {:ok, %{"admin" => %{"peers" => %{"connected" => "async"}}}})
        |> Map.put("admin.peers.connected", {:ok, [%{"id" => "@x=.ed25519"}]})
      end)

      flush_polls()
      {:noreply, state} = Timeline.handle_info({:network, 1}, state)

      assert_received {:poll, "manifest"}
      refute Map.has_key?(state.network, "partial")
    end
  end

  defp flush_polls do
    receive do
      {:poll, _} -> flush_polls()
    after
      0 -> :ok
    end
  end

  # The reached ring's reader (`reached_at/1`) looks a peer's recency up
  # under its *address*, and Timeline is what writes that entry. These
  # drive Timeline's network poll the way the running app does — once
  # while the session is open, once after the peer drops — and render the
  # report it hands over, so both halves of that seam are pinned: the
  # session lands under the address, and the ring reads it back there.
  describe "a peer that drops off the live ring falls outward to 'reached'" do
    test "the session Timeline filed under the address draws on the reached rung" do
      feed = "@reach=.ed25519"
      addr = "net:reach.example:8008~shs:reach="

      up =
        PollClient.start(%{
          "gossip.peers" => {:ok, %{"enabled" => true, "connections" => [feed], "dialTry" => []}},
          "admin.peers.known" => {:ok, [%{"address" => addr}]}
        })

      {:noreply, state} = Timeline.handle_info({:network, 1}, network_poll_state(up))

      # The peer drops. Nothing on the disconnect path clears the
      # address's session time, so the next report still carries a
      # handshake the ring can draw.
      down =
        PollClient.start(%{
          "gossip.peers" => {:ok, %{"enabled" => true, "connections" => [], "dialTry" => []}},
          "admin.peers.known" => {:ok, [%{"address" => addr}]}
        })

      {:noreply, state} = Timeline.handle_info({:network, 1}, %{state | client: down})
      report = Timeline.fetch_network(down, state.peer_meta)

      html = render_with_report(report)

      assert report["connections"] == []
      # The session we held is gone, so the peer falls to the outer ring
      # a working handshake still earns, rather than leaving the sky.
      assert html =~ "reached · 1"
      assert html =~ ~s(key="ok-#{addr}")
      # Its address-book row is dropped rather than stacked outside the
      # ring the peer is already drawn on.
      refute html =~ ~s(key="known-#{addr}")
      refute html =~ "never tried · 1"
    end

    test "recency filed only under the feed id draws nothing there — the key the ring never reads" do
      feed = "@forgotten=.ed25519"

      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => [],
          "dialTry" => [],
          "knownPeers" => [],
          "peer_meta" => %{feed => %{"last_connected_at" => 1_000, "last_activity_at" => 2_000}}
        })

      # The ring's cache is address-keyed by contract — `net:` addresses
      # only — so a session remembered under the feed id alone earns no
      # rung. That is the shape of the hole the writer files the address
      # into; without that entry this peer is simply not here.
      assert html =~ "reached · 0"
      refute html =~ ~s(key="ok-#{feed}")
    end
  end

  describe "a seeded report from the cache" do
    test "the reach time the cache holds draws each seeded peer at its own recency" do
      now = System.system_time(:millisecond)
      newest = "net:new.example:8008~shs:@new.ed25519"
      older = "net:old.example:8008~shs:@old.ed25519"

      # Ten hours back keeps the rounded opacity well away from a
      # rounding boundary, so a slow render cannot flip the last digit.
      meta = %{
        newest => %{"last_activity_at" => now},
        older => %{"last_connected_at" => now - :timer.hours(10)}
      }

      html = render_with_report(HighWire.PeersMeta.seed_report(meta), %{peer_meta: meta})

      assert html =~ "reached · 2"
      assert html =~ ~s(key="ok-#{newest}")
      assert html =~ ~s(key="ok-#{older}")
      # Fresh reach is full ink, hours back is not: the clock in the
      # cache is what the ring reads, so the two do not draw alike.
      assert html =~ ~s(opacity="1.0")
      assert html =~ ~s(opacity="0.73")
    end
  end

  describe "suppression control" do
    test "offers a preview and applies it with a confirm step" do
      html =
        render_with_report(%{
          "enabled" => true,
          "connections" => [],
          "knownPeers" => [%{"address" => "net:127.0.0.1:8020~shs:key", "autoconnect" => true}],
          "dialTry" => []
        })

      assert html =~ "Preview suppression"
      assert html =~ ~s(phx-click="suppress-preview")
      refute html =~ ~s(phx-click="suppress-apply")
    end

    test "previewing lists the counts it would suppress" do
      html =
        render_with_report(
          %{
            "enabled" => true,
            "connections" => [],
            "knownPeers" => [
              %{"address" => "net:127.0.0.1:8020~shs:key", "autoconnect" => true},
              %{"address" => "net:room.example:8008~shs:key", "autoconnect" => true}
            ],
            "dialTry" => []
          },
          %{
            suppress_preview: %{
              addrs: ["net:127.0.0.1:8020~shs:key"],
              counts: %{loopback: 1, total: 1, book: 2}
            }
          }
        )

      assert html =~ "Suppress 1 &amp; restart"
      assert html =~ "1 loopback"
      assert html =~ "1 to suppress"
      assert html =~ ~s(phx-click="suppress-apply")
      assert html =~ ~s(phx-click="suppress-cancel")
    end

    test "an empty preview says there is nothing to suppress" do
      html =
        render_with_report(
          %{
            "enabled" => true,
            "connections" => [],
            "knownPeers" => [
              %{"address" => "net:room.example:8008~shs:key", "autoconnect" => true}
            ],
            "dialTry" => []
          },
          %{suppress_preview: %{addrs: [], counts: %{total: 0}}}
        )

      assert html =~ "Nothing to suppress"
    end

    test "previewing classifies the address book on disk, writing nothing" do
      home = with_temp_home()

      File.write!(Path.join([home, ".ssberl", "conn.json"]), """
      {
          "net:127.0.0.1:8020~shs:key": {
              "autoconnect": true
          },
          "net:room.example:8008~shs:key2": {
              "autoconnect": true
          }
      }
      """)

      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
      socket = Phoenix.Component.assign(socket, :peer_meta, %{})

      {:noreply, socket} = NetworkLive.handle_event("suppress-preview", %{}, socket)

      assert %{addrs: ["net:127.0.0.1:8020~shs:key"], counts: counts} =
               socket.assigns.suppress_preview

      assert counts[:loopback] == 1

      # Preview only: the book is untouched.
      assert File.read!(Path.join([home, ".ssberl", "conn.json"])) =~ ~s("autoconnect": true)

      {:noreply, socket} = NetworkLive.handle_event("suppress-cancel", %{}, socket)
      assert socket.assigns.suppress_preview == nil
    end

    test "a book entry already suppressed is not listed again" do
      home = with_temp_home()

      File.write!(Path.join([home, ".ssberl", "conn.json"]), """
      {
          "net:127.0.0.1:8020~shs:key": {
              "autoconnect": false
          }
      }
      """)

      {:ok, socket} = NetworkLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
      socket = Phoenix.Component.assign(socket, :peer_meta, %{})

      {:noreply, socket} = NetworkLive.handle_event("suppress-preview", %{}, socket)

      assert %{addrs: [], counts: counts} = socket.assigns.suppress_preview
      assert counts[:total] == 0
    end
  end

  # Point :application_dir at a throwaway home for the one suite that
  # reads the address book off disk.
  # The switch answer is a message from a task, so the click's own render
  # can still show the attempt in flight. Wait the view out of that state
  # by reading its socket, so the settled notice is on screen when this
  # returns. The budget is generous because the suite runs concurrently.
  defp wait_for_switch_answer(view, tries \\ 500) do
    if tries > 0 and :sys.get_state(view.pid).socket.assigns.switching do
      Process.sleep(10)
      wait_for_switch_answer(view, tries - 1)
    else
      render(view)
    end
  end

  defp with_temp_home do
    home = Path.join(System.tmp_dir!(), "netlive_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(home, ".ssberl"))
    previous = Application.get_env(:highwire, :application_dir)
    Application.put_env(:highwire, :application_dir, home)

    on_exit(fn ->
      case previous do
        nil -> Application.delete_env(:highwire, :application_dir)
        dir -> Application.put_env(:highwire, :application_dir, dir)
      end

      File.rm_rf!(home)
    end)

    home
  end

  # The state Timeline's network poll runs on, with only the client and
  # peer meta varying — so a test can drive the poll as a plain function
  # call and read the meta it stamps.
  defp network_poll_state(client, peer_meta \\ %{}) do
    %{
      gen: 1,
      network_timer: nil,
      network: nil,
      client: client,
      peer_meta: peer_meta,
      net_dirty: false,
      messages: %{contacts: [], profiles: %{}, blob_rev: 0},
      status: :ok,
      suggestions: [],
      follows: [],
      blocked: [],
      active: %{},
      last_net_at: nil,
      last_gossip_at: nil
    }
  end

  # The assigns a connected session would hold, with only the report
  # swapped out — render_with_report/2 lets a test override anything.
  defp render_with_report(report, overrides \\ %{}) do
    assigns =
      Map.merge(
        %{
          __changed__: nil,
          page_title: "Network",
          status: :ok,
          profiles: %{},
          report: report,
          peer_meta: %{},
          active: true,
          tick_timer: nil,
          network: :dev,
          own_engine: true,
          net_status: :ready,
          switching: false,
          switch_notice: nil,
          polls: 0,
          dial_notice: nil,
          dialing: false,
          dial_setting: nil,
          known_peers_cap: 50,
          selected: nil,
          gossip: %{connected: 0, pulse: 0},
          suppress_preview: nil,
          suppress_notice: nil,
          suppressing: false,
          invite_code: "",
          redeeming: false,
          invite_notice: nil,
          peer_address: "",
          adding_peer: false,
          peer_notice: nil
        },
        overrides
      )

    NetworkLive.render(assigns) |> Phoenix.LiveViewTest.rendered_to_string()
  end
end
