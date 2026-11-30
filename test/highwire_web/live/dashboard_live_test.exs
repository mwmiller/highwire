defmodule HighWireWeb.DashboardLiveTest do
  use HighWireWeb.ConnCase

  import Phoenix.LiveViewTest

  test "opens on the install", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/dashboard/highwire"}}} = live(conn, "/dashboard")
  end

  test "reports this install on the HighWire dashboard page", %{conn: conn} do
    {:ok, view, html} = live(conn, "/dashboard/highwire")

    assert html =~ "This install"
    assert has_element?(view, ".hw-card", "Feeds followed")
    assert has_element?(view, ".hw-card", "Searches since start")
    assert html =~ "--bg-panel: #15171b"
  end

  test "carries the app theme onto the stock dashboard pages", %{conn: conn} do
    # The metrics page sends a reader to its first tab, which is ours.
    assert {:error, {:live_redirect, %{to: to}}} = live(conn, "/dashboard/metrics")
    {:ok, _view, html} = live(conn, to)

    assert html =~ "--bg-panel: #15171b"
    assert html =~ "data-theme"
    assert html =~ "HighWire dashboard"
  end
end
