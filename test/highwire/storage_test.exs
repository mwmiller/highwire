defmodule HighWire.StorageTest do
  use ExUnit.Case, async: true

  alias HighWire.Storage

  test "each area is measured under this install" do
    summary = Storage.summary()

    assert Enum.any?(summary.areas, &(&1.label == "Engine home"))
    assert Enum.all?(summary.areas, &(is_integer(&1.bytes) and is_integer(&1.files)))
    assert summary.total == Enum.reduce(summary.areas, 0, &(&1.bytes + &2))
    assert is_integer(summary.measured_at)
  end

  test "says how old a measurement is" do
    now = System.monotonic_time(:millisecond)

    assert Storage.age(now) == "just now"
    assert Storage.age(now - 60_000) == "1 minute ago"
    assert Storage.age(now - 5 * 60_000) == "5 minutes ago"
    assert Storage.age(now - 2 * 3_600_000) == "2 hours ago"
  end

  test "sizes read the way bytes are read" do
    assert Storage.format(512) == "512 B"
    assert Storage.format(2048) == "2.0 KB"
    assert Storage.format(5 * 1024 * 1024) == "5.0 MB"
  end
end
