defmodule HighWire.Ble.Adapter do
  @moduledoc """
  The small interface between the BLE transport core and a BLE backend.

  A backend is a process started with `start_link/1`. Its owner (the
  `HighWire.Ble` process) gives it `owner:` and `public_key:` in the
  options. The backend sends these messages to its owner:

    * `{:ble_discovered, adapter, %{key: raw_key}}`
    * `{:ble_up, adapter, link, %{key: raw_key, role: :central, attempt: attempt}}`
    * `{:ble_up, adapter, link, %{key: raw_key, role: :peripheral}}`
    * `{:ble_failed, adapter, key, reason, attempt}`
    * `{:ble_data, adapter, link, binary}`
    * `{:ble_down, adapter, link, reason}`

  `link` is an opaque handle chosen by the backend. Data sent with
  `send_data/3` arrives at the other endpoint as `:ble_data`.

  `connect/4` gets a timeout in milliseconds and an `attempt` reference.
  The backend must echo `attempt` in the central `{:ble_up, ...}` message
  or in `{:ble_failed, ...}` before that timeout ends. The core ignores
  messages for an attempt that is no longer pending.
  """

  @type adapter :: pid()
  @type link :: term()
  @type key :: binary()

  @callback start_link(keyword()) :: GenServer.on_start()
  @callback scan(adapter()) :: :ok | {:error, term()}
  @callback advertise(adapter(), map()) :: :ok | {:error, term()}
  @callback connect(adapter(), key(), timeout(), term()) :: :ok | {:error, term()}
  @callback disconnect(adapter(), link()) :: :ok
  @callback send_data(adapter(), link(), binary()) :: :ok | {:error, term()}
end
