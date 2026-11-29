defmodule HighWireWeb.DiagnosticsLiveTest do
  use HighWireWeb.ConnCase

  import Phoenix.LiveViewTest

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
end
