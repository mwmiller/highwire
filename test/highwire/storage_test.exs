defmodule HighWire.StorageTest do
  use ExUnit.Case, async: true

  alias HighWire.Storage

  test "each area is measured under this install" do
    summary = Storage.summary()

    assert Enum.any?(summary.areas, &(&1.label == "Engine home"))
    assert Enum.all?(summary.areas, &(is_integer(&1.bytes) and is_integer(&1.files)))
    assert summary.total == Enum.reduce(summary.areas, 0, &(&1.bytes + &2))
  end

  test "sizes read the way bytes are read" do
    assert Storage.format(512) == "512 B"
    assert Storage.format(2048) == "2.0 KB"
    assert Storage.format(5 * 1024 * 1024) == "5.0 MB"
  end
end
