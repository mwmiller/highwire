defmodule HighWire.Ble.Fake do
  @moduledoc """
  In-memory BLE adapter for tests, backed by `HighWire.Ble.Fake.Radio`.

  Options: `radio:` (the radio pid), `id:` (this endpoint's name in the
  radio), plus the standard `owner:` and `public_key:` from the adapter
  contract.
  """

  @behaviour HighWire.Ble.Adapter

  use GenServer

  alias HighWire.Ble.Fake.Radio

  @impl HighWire.Ble.Adapter
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl HighWire.Ble.Adapter
  def scan(pid), do: GenServer.call(pid, :scan)

  @impl HighWire.Ble.Adapter
  def advertise(pid, advert), do: GenServer.call(pid, {:advertise, advert})

  @impl HighWire.Ble.Adapter
  def connect(pid, key, _timeout, attempt), do: GenServer.call(pid, {:connect, key, attempt})

  @impl HighWire.Ble.Adapter
  def disconnect(pid, link), do: GenServer.call(pid, {:disconnect, link})

  @impl HighWire.Ble.Adapter
  def send_data(pid, link, data), do: GenServer.call(pid, {:send_data, link, data})

  @impl true
  def init(opts) do
    radio = Keyword.fetch!(opts, :radio)
    id = Keyword.fetch!(opts, :id)
    owner = Keyword.fetch!(opts, :owner)
    public_key = Keyword.fetch!(opts, :public_key)
    :ok = Radio.register(radio, id, self(), owner, public_key)
    {:ok, %{radio: radio, id: id}}
  end

  @impl true
  def handle_call(:scan, _from, state) do
    {:reply, Radio.scan(state.radio, state.id), state}
  end

  def handle_call({:advertise, advert}, _from, state) do
    {:reply, Radio.advertise(state.radio, state.id, advert), state}
  end

  def handle_call({:connect, key, attempt}, _from, state) do
    {:reply, Radio.connect(state.radio, state.id, key, attempt), state}
  end

  def handle_call({:disconnect, link}, _from, state) do
    {:reply, Radio.disconnect(state.radio, state.id, link), state}
  end

  def handle_call({:send_data, link, data}, _from, state) do
    {:reply, Radio.send_data(state.radio, state.id, link, data), state}
  end
end
