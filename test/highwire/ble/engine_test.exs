defmodule HighWire.Ble.EngineTest do
  use ExUnit.Case, async: true

  alias HighWire.Ble.Engine

  test "dial answers no_engine when there is no engine node" do
    assert {:error, :no_engine} = Engine.dial(1, <<0::256>>, node: nil)
  end

  test "dial answers no_engine when erpc cannot reach the node" do
    node = :"ble_missing_#{System.unique_integer([:positive])}@127.0.0.1"
    assert {:error, :no_engine} = Engine.dial(1, <<0::256>>, node: node, timeout: 100)
  end

  test "connected? is false without an engine node or an answer" do
    refute Engine.connected?(<<0::256>>, nil)

    refute Engine.connected?(
             <<0::256>>,
             :"ble_missing_#{System.unique_integer([:positive])}@127.0.0.1"
           )
  end

  test "inbound_connect reports a refused port" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)

    assert {:error, :econnrefused} = Engine.inbound_connect(port)
  end
end
