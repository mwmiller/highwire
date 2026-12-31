defmodule HighWire.Ble.TestHelpers do
  @moduledoc "Small helpers shared by the BLE tests."

  @doc "Polls `fun` until it is truthy. Raises after `timeout` milliseconds."
  def wait_until(timeout, fun) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait_loop(deadline, fun, timeout)
  end

  defp wait_loop(deadline, fun, timeout) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise ExUnit.AssertionError,
          message: "wait_until timed out after #{timeout} ms"

      true ->
        Process.sleep(10)
        wait_loop(deadline, fun, timeout)
    end
  end

  @doc "Stops `pid` with `GenServer.stop/1`, ignoring a process that is already down."
  def stop_server(pid) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid, :normal)
      catch
        :exit, _reason -> :ok
      end
    end
  end

  @doc "An open loopback TCP pair `{server, client}`, both passive and binary."
  def socket_pair do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listen)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, server} = :gen_tcp.accept(listen)
    :gen_tcp.close(listen)
    {server, client}
  end
end
