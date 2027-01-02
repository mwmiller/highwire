defmodule HighWireWeb.SettingsLiveTest do
  use HighWireWeb.ConnCase

  import Phoenix.LiveViewTest

  defmodule BleAdapterStub do
    @behaviour HighWire.Ble.Adapter

    use GenServer

    @impl true
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    @impl true
    def scan(_pid), do: :ok
    @impl true
    def advertise(_pid, _advert), do: :ok
    @impl true
    def connect(_pid, _key, _timeout, _attempt), do: {:error, :not_found}
    @impl true
    def disconnect(_pid, _link), do: :ok
    @impl true
    def send_data(_pid, _link, _data), do: :ok

    @impl true
    def init(_opts), do: {:ok, %{}}
  end

  describe "settings page" do
    test "renders appearance and version", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/settings")

      assert html =~ "Settings"
      assert html =~ "Appearance"
      assert html =~ "Colour scheme"
      assert html =~ "Font size"
      assert html =~ "Font family"
      assert html =~ ~r/HighWire v?\d+\.\d+\.\d+ · MIT/
    end

    test "the network switcher has moved to the network page", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/settings")

      refute html =~ ~s(phx-click="switch_network")
      refute html =~ "Network set to:"
      refute html =~ "HighWire starts on Mainnet."
    end

    test "the rail jump-links every section", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/settings")

      assert html =~ ~s(href="#appearance")
      assert html =~ ~s(href="#notifications")
      assert html =~ ~s(href="#writing")
      assert html =~ ~s(href="#bluetooth")
      assert html =~ ~s(href="#information")
    end

    test "shows the Bluetooth switch as unavailable without an adapter", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/settings")

      assert html =~ ~s(id="bluetooth")
      assert html =~ "Use Bluetooth transport"
      assert html =~ "No Bluetooth adapter is available in this build."
    end

    test "toggling Bluetooth saves the setting and starts or stops the Ble child", %{conn: conn} do
      tmp = Path.join(System.tmp_dir!(), "hw-ble-settings-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)

      previous_home = Application.get_env(:highwire, :application_dir)
      previous_ble = Application.get_env(:highwire, :ble)
      previous_ssb = Application.get_env(:highwire, :ssb)

      on_exit(fn ->
        _ = HighWire.Ble.stop_child()
        _ = Supervisor.delete_child(HighWire.Supervisor, HighWire.Ble)
        restore_env(:application_dir, previous_home)
        restore_env(:ble, previous_ble)
        restore_env(:ssb, previous_ssb)
        File.rm_rf(tmp)
      end)

      Application.put_env(:highwire, :application_dir, tmp)
      {:ok, _id} = HighWire.SSB.Identities.create("Test")
      HighWire.Ble.Settings.clear()

      Application.put_env(
        :highwire,
        :ble,
        Keyword.merge(previous_ble || [],
          enabled: false,
          adapter: BleAdapterStub,
          adapter_opts: []
        )
      )

      Application.put_env(:highwire, :ssb, Keyword.merge(previous_ssb || [], enabled: true))

      {:ok, view, html} = live(conn, "/settings")
      assert html =~ "Use Bluetooth transport"
      assert html =~ ~s(id="ble-form")
      refute html =~ "No Bluetooth adapter is available in this build."

      render_change(view, "ble-toggle", %{"ble" => "on"})
      assert HighWire.Ble.enabled?()
      assert is_pid(Process.whereis(HighWire.Ble))

      render_change(view, "ble-toggle", %{})
      refute HighWire.Ble.enabled?()
      refute Process.whereis(HighWire.Ble)
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:highwire, key)
  defp restore_env(key, previous), do: Application.put_env(:highwire, key, previous)
end
