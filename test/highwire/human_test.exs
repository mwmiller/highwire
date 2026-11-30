defmodule HighWire.HumanTest do
  use ExUnit.Case, async: true

  alias HighWire.Human

  describe "bytes/1" do
    test "counts bytes up through gigabytes" do
      assert Human.bytes(0) == "0 B"
      assert Human.bytes(812) == "812 B"
      assert Human.bytes(4_096) == "4.0 KB"
      assert Human.bytes(1_572_864) == "1.5 MB"
      assert Human.bytes(3_221_225_472) == "3.0 GB"
    end
  end

  describe "duration/1" do
    test "seconds below a minute" do
      assert Human.duration(0) == "0s"
      assert Human.duration(45) == "45s"
    end

    test "a whole unit drops the empty smaller one" do
      assert Human.duration(60) == "1m"
      assert Human.duration(3_600) == "1h"
      assert Human.duration(86_400) == "1d"
    end

    test "the two units that carry meaning" do
      assert Human.duration(84) == "1m 24s"
      assert Human.duration(3_900) == "1h 5m"
      assert Human.duration(273_600) == "3d 4h"
    end

    test "a clock that has not started reads as zero, never as negative" do
      assert Human.duration(-12) == "0s"
    end
  end
end
