defmodule HighWire.Ble.LinkTest do
  use ExUnit.Case, async: true

  alias HighWire.Ble.Link
  import HighWire.Ble.TestHelpers, only: [socket_pair: 0, wait_until: 2]

  defmodule FailingAdapter do
    def send_data(pid, link, data) do
      send(pid, {:send_data, link, data})
      {:error, :closed}
    end

    def disconnect(pid, link) do
      send(pid, {:disconnect, link})
      :ok
    end
  end

  test "a failed adapter send stops the link and closes the socket" do
    {server, client} = socket_pair()

    {:ok, link} =
      Link.start_link(
        adapter: FailingAdapter,
        adapter_pid: self(),
        ble_link: :ble_link,
        socket: server
      )

    ref = Process.monitor(link)
    :ok = :gen_tcp.controlling_process(server, link)
    Link.activate(link)

    :ok = :gen_tcp.send(client, "hello")

    assert_receive {:send_data, :ble_link, "hello"}, 500
    assert_receive {:DOWN, ^ref, :process, ^link, :normal}, 500
    assert_receive {:disconnect, :ble_link}, 500
    assert wait_until(500, fn -> :erlang.port_info(server) == :undefined end) == :ok

    :gen_tcp.close(client)
  end
end
