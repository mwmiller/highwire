defmodule HighWire.Ble.Fake.Radio do
  @moduledoc """
  An in-memory BLE medium for tests.

  It keeps the endpoints (one per fake adapter), their advertisements
  and scanning state, and the paired links. `connect/4` pairs the
  connecting endpoint (central) with an advertising endpoint
  (peripheral). `send_data/4` delivers data to the other endpoint. An
  optional `chunk_size` splits every send into BLE-sized chunks.
  """

  use GenServer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  def register(radio, id, adapter, owner, public_key),
    do: GenServer.call(radio, {:register, id, adapter, owner, public_key})

  def advertise(radio, id, advert), do: GenServer.call(radio, {:advertise, id, advert})
  def scan(radio, id), do: GenServer.call(radio, {:scan, id})
  def connect(radio, id, key, attempt), do: GenServer.call(radio, {:connect, id, key, attempt})

  def send_data(radio, id, link, data),
    do: GenServer.call(radio, {:send, id, link, data})

  def disconnect(radio, id, link), do: GenServer.call(radio, {:disconnect, id, link})

  @impl true
  def init(opts) do
    {:ok,
     %{
       endpoints: %{},
       links: %{},
       chunk_size: Keyword.get(opts, :chunk_size)
     }}
  end

  @impl true
  def handle_call({:register, id, adapter, owner, public_key}, _from, state) do
    endpoint = %{
      id: id,
      adapter: adapter,
      owner: owner,
      public_key: public_key,
      advert: nil,
      scanning: false
    }

    {:reply, :ok, put_in(state, [:endpoints, id], endpoint)}
  end

  def handle_call({:advertise, id, advert}, _from, state) do
    state = update_in(state.endpoints[id], &%{&1 | advert: advert})
    notify_scanners(state, id)
    {:reply, :ok, state}
  end

  def handle_call({:scan, id}, _from, state) do
    state = update_in(state.endpoints[id], &%{&1 | scanning: true})
    scanner = state.endpoints[id]
    state = Enum.reduce(state.endpoints, state, &discover(&1, scanner, &2))
    {:reply, :ok, state}
  end

  def handle_call({:connect, id, key, attempt}, _from, state) do
    central = Map.fetch!(state.endpoints, id)

    case target(state, id, key) do
      nil ->
        {:reply, {:error, :not_found}, state}

      peer ->
        if linked?(state, central, peer) do
          {:reply, {:error, :already_linked}, state}
        else
          {:reply, :ok, pair(state, central, peer, attempt)}
        end
    end
  end

  def handle_call({:send, id, link, data}, _from, state) do
    case Map.get(state.links, link) do
      %{from: ^id, peer_owner: peer_owner, peer_adapter: peer_adapter, peer_link: peer_link} ->
        Enum.each(chunks(data, state.chunk_size), fn chunk ->
          send(peer_owner, {:ble_data, peer_adapter, peer_link, chunk})
        end)

        {:reply, :ok, state}

      _ ->
        {:reply, {:error, :closed}, state}
    end
  end

  def handle_call({:disconnect, id, link}, _from, state) do
    case Map.get(state.links, link) do
      %{from: ^id, peer_link: peer_link, peer_owner: peer_owner, peer_adapter: peer_adapter} ->
        state = %{state | links: Map.delete(Map.delete(state.links, link), peer_link)}
        send(peer_owner, {:ble_down, peer_adapter, peer_link, :closed})
        notify_self_down(state, id, link)
        {:reply, :ok, state}

      _ ->
        {:reply, :ok, state}
    end
  end

  defp notify_self_down(state, id, link) do
    case Map.get(state.endpoints, id) do
      %{owner: owner, adapter: adapter} -> send(owner, {:ble_down, adapter, link, :closed})
      nil -> :ok
    end
  end

  defp target(state, id, key) do
    Enum.find_value(state.endpoints, fn
      {_endpoint_id, %{id: ^id}} ->
        nil

      {_endpoint_id, %{public_key: ^key, advert: advert} = endpoint} when not is_nil(advert) ->
        endpoint

      _ ->
        nil
    end)
  end

  defp linked?(state, a, b) do
    Enum.any?(state.links, fn {_link, side} ->
      (side.from == a.id and side.peer_adapter == b.adapter) or
        (side.from == b.id and side.peer_adapter == a.adapter)
    end)
  end

  defp pair(state, central, peripheral, attempt) do
    link_central = make_ref()
    link_peripheral = make_ref()

    central_side = %{
      from: central.id,
      peer_owner: peripheral.owner,
      peer_adapter: peripheral.adapter,
      peer_link: link_peripheral
    }

    peripheral_side = %{
      from: peripheral.id,
      peer_owner: central.owner,
      peer_adapter: central.adapter,
      peer_link: link_central
    }

    send(
      central.owner,
      {:ble_up, central.adapter, link_central,
       %{key: peripheral.public_key, role: :central, attempt: attempt}}
    )

    send(
      peripheral.owner,
      {:ble_up, peripheral.adapter, link_peripheral,
       %{key: central.public_key, role: :peripheral}}
    )

    %{
      state
      | links:
          state.links
          |> Map.put(link_central, central_side)
          |> Map.put(link_peripheral, peripheral_side)
    }
  end

  defp notify_scanners(state, from_id) do
    advert = state.endpoints[from_id].advert

    Enum.each(state.endpoints, fn
      {id, %{scanning: true} = scanner} when id != from_id ->
        send(scanner.owner, {:ble_discovered, scanner.adapter, advert})

      _ ->
        :ok
    end)
  end

  defp discover({other_id, %{advert: advert}}, scanner, state)
       when other_id != scanner.id and not is_nil(advert) do
    if scanner.scanning do
      send(scanner.owner, {:ble_discovered, scanner.adapter, advert})
    end

    state
  end

  defp discover(_entry, _scanner, state), do: state

  defp chunks(data, nil), do: [data]

  defp chunks(data, size) when byte_size(data) > size do
    chunk = binary_part(data, 0, size)
    rest = binary_part(data, size, byte_size(data) - size)
    [chunk | chunks(rest, size)]
  end

  defp chunks(data, _size), do: [data]
end
