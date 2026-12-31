defmodule HighWire.Ble.PolicyTest do
  use ExUnit.Case, async: true

  alias HighWire.Ble.Policy

  defp known(keys), do: MapSet.new(keys)

  test "chooses only nearby known keys that are not connected" do
    policy = Policy.new()
    nearby = [<<"b">>, <<"a">>, <<"c">>, <<"d">>]
    known = known([<<"a">>, <<"b">>, <<"d">>])
    connected = known([<<"d">>])

    assert Policy.choose(policy, nearby, known, connected, 0) == [<<"a">>, <<"b">>]
  end

  test "caps dials in flight" do
    policy = Policy.new(max_dials: 2)
    known = known([<<"a">>, <<"b">>, <<"c">>])

    chosen = Policy.choose(policy, [<<"a">>, <<"b">>, <<"c">>], known, MapSet.new(), 0)
    assert length(chosen) == 2

    policy = Enum.reduce(chosen, policy, &Policy.dial_started(&2, &1))
    assert Policy.choose(policy, [<<"a">>, <<"b">>, <<"c">>], known, MapSet.new(), 0) == []
  end

  test "a failed key waits before it is chosen again, and the wait doubles to a cap" do
    policy = Policy.new(max_dials: 3, retry_base_ms: 1_000, retry_max_ms: 5_000)
    known = known([<<"a">>])

    policy = policy |> Policy.dial_started(<<"a">>) |> Policy.dial_failed(<<"a">>, 10_000)
    assert Policy.choose(policy, [<<"a">>], known, MapSet.new(), 10_500) == []
    assert Policy.choose(policy, [<<"a">>], known, MapSet.new(), 11_000) == [<<"a">>]

    policy = policy |> Policy.dial_failed(<<"a">>, 11_000)
    assert Policy.delay(policy, 2) == 2_000
    assert Policy.delay(policy, 10) == 5_000
    assert Policy.choose(policy, [<<"a">>], known, MapSet.new(), 13_000) == [<<"a">>]

    policy = policy |> Policy.dial_failed(<<"a">>, 13_000)
    assert Policy.choose(policy, [<<"a">>], known, MapSet.new(), 16_999) == []
    assert Policy.choose(policy, [<<"a">>], known, MapSet.new(), 17_000) == [<<"a">>]
  end

  test "a successful dial clears the backoff and the in-flight slot" do
    policy = Policy.new(retry_base_ms: 1_000)
    known = known([<<"a">>])

    policy =
      policy
      |> Policy.dial_started(<<"a">>)
      |> Policy.dial_failed(<<"a">>, 0)
      |> Policy.dial_started(<<"a">>)
      |> Policy.dial_ok(<<"a">>)

    refute Policy.inflight?(policy, <<"a">>)
    assert Policy.next_retry_at(policy, <<"a">>) == nil
    assert Policy.choose(policy, [<<"a">>], known, MapSet.new(), 0) == [<<"a">>]
  end
end
