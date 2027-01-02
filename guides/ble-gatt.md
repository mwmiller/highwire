# BLE GATT service layout

HighWire's BLE transport uses one GATT service. Both devices run the
peripheral and central role at the same time: each advertises its own
service and scans for the service on nearby devices.

## UUIDs

| Role | UUID |
| --- | --- |
| Service | `5B1E0000-9C3A-4D7E-8F01-485759524500` |
| Identity characteristic | `5B1E0001-9C3A-4D7E-8F01-485759524500` |
| Stream characteristic | `5B1E0002-9C3A-4D7E-8F01-485759524500` |

## Characteristics

**Identity** (`read`)

The device's raw 32-byte Ed25519 public key. It is read-only.

**Stream** (`write`, `notify`)

The SSB byte stream between the two devices, after the hello write. The
helper caps each write and notification at 180 bytes, below the usual
CoreBluetooth payload limit. A connection with a smaller payload limit
carries less per packet; CoreBluetooth delivers each value as sent.
Payload values arrive in order; the byte stream is their concatenation,
with no extra framing.

## Connection flow

1. A device scans for peripherals that advertise the service UUID.
2. On discovery, it connects, reads the Identity characteristic, then
   disconnects. It reports the peer's 32-byte key to `HighWire.Ble`.
3. When `HighWire.Ble` decides to dial a peer, the central connects to
   the remembered peripheral and subscribes to Stream notifications.
4. After the central subscribes to Stream notifications, the first
   write on Stream is its own 32-byte public key ("hello"). The hello
   is one 32-byte characteristic value, separate from the SSB stream.
   The peripheral consumes it as the remote key, does not pass it on as
   data, and reports a peripheral link. Only a write of exactly 32
   bytes counts as hello; any other first write is ignored. Payload
   starts at the next write.
5. The central sends payload by writing to the peer's Stream
   characteristic. The peripheral sends payload as notifications on its
   own Stream characteristic.

Writes use the write-with-response mode, so the radio layer gives
backpressure and writes stay ordered.

## Read-only peers

Discovery needs only the Identity characteristic. After the read, or if
the read fails, the central disconnects. A peer that offers only
Identity can be discovered, but no Stream link is made to it: a dial
fails when Stream is missing or does not notify. On the peripheral
side, a central that subscribes but does not send a 32-byte hello
never gets a link, and its writes are ignored.

## Privacy

The advertisement carries only the service UUID and the local name
`HighWire`. The public key is not in the advertisement; a scanner reads
it from the Identity characteristic after connecting. The SSB Secret
Handshake still runs over the stream, so the BLE link itself does not
need to be trusted for authentication.
