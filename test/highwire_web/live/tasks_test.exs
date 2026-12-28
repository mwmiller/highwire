defmodule HighWireWeb.Live.TasksTest do
  use ExUnit.Case, async: true

  alias HighWireWeb.Live.Tasks

  test "an answer reaches the view" do
    {:ok, _pid} = Tasks.start(self(), &{:done, &1}, fn -> :ok end)
    assert_receive {:done, :ok}
  end

  test "a raise reaches the view as a crash" do
    {:ok, _pid} = Tasks.start(self(), &{:done, &1}, fn -> raise "boom" end)
    assert_receive {:done, {:error, {:crashed, "boom"}}}
  end

  test "a throw reaches the view as a crash" do
    {:ok, _pid} = Tasks.start(self(), &{:done, &1}, fn -> throw(:nope) end)
    assert_receive {:done, {:error, {:crashed, {:throw, :nope}}}}
  end
end
