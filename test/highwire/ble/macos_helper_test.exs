defmodule HighWire.Ble.MacOSHelperTest do
  use ExUnit.Case, async: false

  alias HighWire.Ble.MacOS
  import HighWire.Ble.TestHelpers, only: [wait_until: 2]

  helper =
    case :os.type() do
      {:unix, :darwin} ->
        case MacOS.helper_path() do
          path when is_binary(path) -> path
          _other -> nil
        end

      _other ->
        nil
    end

  if is_nil(helper) do
    @moduletag skip: "macOS BLE helper not built — run scripts/build-ble-macos.sh"
  end

  @helper helper
  @key "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="

  test "the built helper starts, speaks the JSON protocol and exits on shutdown" do
    key = Base.decode64!(@key)

    {:ok, adapter} =
      MacOS.start_link(
        helper: @helper,
        helper_args: ["--loopback"],
        owner: self(),
        public_key: key
      )

    on_exit(fn -> if Process.alive?(adapter), do: GenServer.stop(adapter) end)

    port = :sys.get_state(adapter).port
    {:os_pid, os_pid} = Port.info(port, :os_pid)

    assert :ok = MacOS.advertise(adapter, %{key: key})
    assert :ok = MacOS.scan(adapter)
    assert_receive {:ble_discovered, ^adapter, %{key: ^key}}, 2_000

    attempt = make_ref()
    assert :ok = MacOS.connect(adapter, key, 5_000, attempt)

    assert_receive {:ble_up, ^adapter, "loop-1", %{key: ^key, role: :central, attempt: ^attempt}},
                   2_000

    assert :ok = MacOS.send_data(adapter, "loop-1", "hello bridge")
    assert_receive {:ble_data, ^adapter, "loop-1", "hello bridge"}, 2_000

    assert :ok = MacOS.disconnect(adapter, "loop-1")
    assert_receive {:ble_down, ^adapter, "loop-1", :closed}, 2_000

    :ok = GenServer.stop(adapter)

    wait_until(2_000, fn -> not os_alive?(os_pid) end)
    refute os_alive?(os_pid)
  end

  defp os_alive?(os_pid) do
    case System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {_output, 0} -> true
      {_output, _status} -> false
    end
  end
end
