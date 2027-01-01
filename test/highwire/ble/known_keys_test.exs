defmodule HighWire.Ble.KnownKeysTest do
  use ExUnit.Case, async: true

  alias HighWire.Ble
  alias HighWire.Ble.KnownKeys
  alias HighWire.Timeline
  import HighWire.Ble.TestHelpers, only: [stop_server: 1, wait_until: 2]

  defmodule StubAdapter do
    @behaviour HighWire.Ble.Adapter

    use GenServer

    @impl true
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    @impl true
    def scan(pid), do: GenServer.call(pid, :scan)
    @impl true
    def advertise(pid, _advert), do: GenServer.call(pid, :advertise)
    @impl true
    def connect(pid, key, _timeout, _attempt), do: GenServer.call(pid, {:connect, key})
    @impl true
    def disconnect(pid, link), do: GenServer.call(pid, {:disconnect, link})
    @impl true
    def send_data(_pid, _link, _data), do: :ok

    @impl true
    def init(opts) do
      state = %{
        owner: Keyword.fetch!(opts, :owner),
        test: Keyword.fetch!(opts, :test),
        keys: Keyword.get(opts, :discover_keys, [])
      }

      send(state.test, {:stub_adapter, self()})
      {:ok, state}
    end

    @impl true
    def handle_call(:scan, _from, state) do
      Enum.each(state.keys, fn key ->
        send(state.owner, {:ble_discovered, self(), %{key: key}})
      end)

      {:reply, :ok, state}
    end

    def handle_call(:advertise, _from, state), do: {:reply, :ok, state}

    def handle_call({:connect, key}, _from, state) do
      send(state.test, {:connect_attempt, key})
      {:reply, :ok, state}
    end

    def handle_call({:disconnect, _link}, _from, state), do: {:reply, :ok, state}
  end

  test "keys decode follows and skip self, blocked and bad ids" do
    follow = feed(1)
    blocked = feed(2)
    self_id = feed(3)

    contacts = %{
      self_id: self_id.id,
      follows: [self_id.id, follow.id, blocked.id, "@bad", 42],
      blocked: [blocked.id]
    }

    assert KnownKeys.keys(contacts) == MapSet.new([follow.public])
  end

  test "the default known keys are the contacts follows" do
    follow = feed(1)
    blocked = feed(2)
    stranger = feed(3)
    self_id = feed(4)

    contacts = %{
      self_id: self_id.id,
      follows: [self_id.id, follow.id, blocked.id],
      blocked: [blocked.id]
    }

    ble =
      start_ble!(
        known_keys: :contacts,
        contacts_source: fn -> contacts end,
        adapter_opts: [
          test: self(),
          discover_keys: [follow.public, blocked.public, stranger.public, self_id.public]
        ]
      )

    assert_receive {:connect_attempt, key}, 500
    assert key == follow.public
    refute_receive {:connect_attempt, _other}, 150
    assert :sys.get_state(ble).known == MapSet.new([follow.public])
  end

  test "refresh_known reads the source again and dials a new follow" do
    first = feed(1)
    second = feed(2)

    {:ok, source} = Agent.start_link(fn -> %{self_id: nil, follows: [first.id], blocked: []} end)
    on_exit(fn -> stop_server(source) end)

    ble =
      start_ble!(
        known_keys: :contacts,
        contacts_source: fn -> Agent.get(source, & &1) end,
        retry_base_ms: 5_000,
        retry_max_ms: 5_000,
        adapter_opts: [test: self(), discover_keys: [first.public, second.public]]
      )

    assert_receive {:connect_attempt, key}, 500
    assert key == first.public

    Agent.update(source, &%{&1 | follows: [second.id]})
    :ok = Ble.refresh_known(ble)

    wait_until(500, fn -> :sys.get_state(ble).known == MapSet.new([second.public]) end)
    assert_receive {:connect_attempt, key}, 500
    assert key == second.public
  end

  test "a Timeline update refreshes the known keys" do
    first = feed(1)
    second = feed(2)

    ble =
      start_ble!(
        known_keys: :contacts,
        contacts_source: fn -> %{self_id: nil, follows: [], blocked: []} end,
        retry_base_ms: 5_000,
        retry_max_ms: 5_000,
        adapter_opts: [test: self(), discover_keys: [first.public, second.public]]
      )

    refute_receive {:connect_attempt, _key}, 100

    Phoenix.PubSub.broadcast(
      HighWire.PubSub,
      Timeline.topic(),
      {Timeline, :updated, %{self_id: nil, follows: [second.id], blocked: []}}
    )

    wait_until(500, fn -> :sys.get_state(ble).known == MapSet.new([second.public]) end)
    assert_receive {:connect_attempt, key}, 500
    assert key == second.public
  end

  defp feed(byte) do
    public = :binary.copy(<<byte>>, 32)
    %{id: "@" <> Base.encode64(public) <> ".ed25519", public: public}
  end

  defp start_ble!(opts) do
    {:ok, ble} =
      Ble.start_link(
        Keyword.merge(
          [
            adapter: StubAdapter,
            adapter_opts: [test: self()],
            public_key: <<0>>,
            engine_node: :"ble_known_test@127.0.0.1",
            connect_timeout: 5_000,
            dial_timeout: 1_000
          ],
          opts
        )
      )

    on_exit(fn -> stop_server(ble) end)
    ble
  end
end
