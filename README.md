# HighWire

A local-first Secure Scuttlebutt client. A Phoenix application served
on loopback, packaged as a desktop app with Tauri, driving a local
**erlbutt** engine over muxrpc on loopback — one engine process per
`HIGHWIRE_HOME`.

HighWire does not sign messages itself: publishing goes through
erlbutt's `publish` method, which owns canonical JSON and signing.

## Download

Grab an installer from the
[latest release](https://github.com/mwmiller/highwire/releases/latest):

| Platform | Artifact |
| --- | --- |
| macOS (Apple Silicon) | `HighWire_<v>_aarch64.dmg` |
| Debian/Ubuntu | `HighWire_<v>_amd64.deb` |
| Fedora/openSUSE | `HighWire-<v>-1.x86_64.rpm` |
| Other Linux | `HighWire_<v>_amd64.AppImage` |
| Linux ARM64 | `_arm64.deb` / `.aarch64.rpm` / `_aarch64.AppImage` |
| Windows | `HighWire_<v>_x64-setup.exe` |

The macOS app bundle is signed with a Developer ID and notarized; the
`.dmg` wrapper is notarized and stapled too, so it opens without a
Gatekeeper override. All artifacts are produced by the tag-triggered
release workflow (`.github/workflows/release.yml`).

An installed app updates itself from the release's signed manifest, under
**HighWire → Check for Updates…**, so downloading an installer is the
first move, not a habit.

## Status

**Application**

- Posting, threads, likes, follows, profiles, private messages, images
  and blobs, full-text search, channels, and pub invites work against
  the engine.
- Profile activity renders newest-first (ordering is done in the UI).
- An install can hold several identities — every feed it can sign as —
  kept in a local registry with the active one mirrored into the
  engine's secret. The identity page switches between them (restarting
  the engine underneath), creates new ones, disables and re-enables
  them, exports a private key, and permanently deletes only from the
  disabled list. The store itself is shared: switching identity never
  moves feeds, blobs, or history.
- The Network page (`/network`) is the general place to manage
  dialing: the network profile switcher, the dialer's enable/disable
  and dial-now controls, joining a pub by redeeming an invite code or
  adding a peer by its address alone, the live connections, the
  `conn.json` address book, and the recent dial attempts. When the
  engine build predates `gossip.peers`, the page falls back to the
  admin namespace — dialer status, connected peers, the address book —
  and marks the report partial. The native menu's Go items (Timeline
  ⌘1, Network ⌘2, Dashboard ⌘D, My Profile ⌘⇧P) and Preferences ⌘,
  navigate the webview; the window remembers its size and position
  across launches.

**Engine**

- erlbutt is a git dep in `mix.exs`, pinned to a tag on HighWire's
  mirror (`github.com/mwmiller/erlbutt`, tag `hw-<upstream short sha>`)
  and locked to that commit in `mix.lock`. Upstream `main` reaches the
  mirror, and a tag, before the pin moves, so the committed revision is
  always under a ref this project controls. `mix deps.get` fetches it;
  `mix engine.build` compiles it into dev's release. `mix setup` does both.
- Release builds embed erlbutt built unmodified from that checkout as a
  complete OTP release under `priv/erlbutt`, booted as a sidecar when the
  app starts.
- First-run import of an existing JS-client `~/.ssb` store (secret,
  flume `log.offset` history, blobs) arrives on its own gated page:
  the offer lists what was found and asks — Import it or Start
  fresh — then shows the converter's progress and, if it fails, the
  reason with a retry. `~/.ssb` is only read, never written.
- Publish round-trip — sign, store, read back — verified against a
  bundled-engine build.

**Build and packaging**

- Tag push runs four native builds on free public runners — macOS
  (arm64), Linux (x86_64 + ARM64), Windows — each bundling
  its own Burrito backend, then publishes the installers to the
  GitHub release for that tag. The workflow is also runnable by hand
  (workflow_dispatch) as a build-only dry run.
- The engine's `enacl` sodium NIF is dlopen'd, so the bundlers never
  see it; the release copies libsodium next to the NIF and repoints the
  NIF at its own directory, keeping the engine self-contained on Linux
  and macOS whatever the host provides. On Windows the same copy is
  enough — OTP resolves a NIF's dependencies from the NIF's own
  directory — and the workflow fails the build if the DLL is missing.

## Search

The timeline's search box matches words against post text and the
author, and narrows a query with two fields:

| Field | Narrows to |
| --- | --- |
| `author:` or `from:` | posts by one feed |
| `channel:` | posts filed under one channel |

```text
author:@matt garden
channel:#music tour
channel:music
```

`author:` and `from:` are the same field. Its value matches anywhere in
a feed id or the person's display name, so a short name is enough; a
leading `@` or `~` is optional, and case is ignored. `channel:` compares
the whole channel name rather than part of it; a leading `#` or `/` is
optional, and case is ignored. Giving either field more than once uses
the last value.

Every word left in the query must appear in the post text or the
author's feed id, so `garden tour` finds only the posts carrying both.

A field the search does not know falls back to plain words instead of
refusing: `topic:#music` searches for that literal text, as does a field
with nothing after the colon.

## Data and identity

Data lives in `~/.highwire` (override with `HIGHWIRE_HOME`) — as the
destination of a complete first-run import. On first launch HighWire
detects an existing `~/.ssb` (Patchwork, Poncho Wonky, and other
JS-client installs) and offers to take it over: your secret, the
entire flume `log.offset` history, and every blob. Decline and it
starts fresh instead. `~/.ssb` is never written to.

After the cutover, retire (rename) the old client before HighWire
publishes with that identity — per erlbutt's rule, two writers on one
feed is a permanent fork.

The engine connects to the mainnet SSB network
(`1KHLiKZvAvjbY1ziZEHMXawbCEIM6qwjCDm3VYRan/s=`).

## Development

```sh
mix setup          # deps, then builds the erlbutt engine
mix phx.server     # http://127.0.0.1:24042
mix precommit      # format, credo, compile --warnings-as-errors, test
```

`mix engine.update` fetches the pinned tag and rebuilds the engine.
Following upstream takes three steps: push the new erlbutt `main` to the
mirror, tag it there, then name that tag in `mix.exs`. Point
`ERLBUTT_REL` at another release to run against a working engine
checkout instead.

The engine's repo lives at `<HIGHWIRE_HOME>/.ssberl` — secret,
`conn.json`, `ssb.cfg`, feeds, DETS and blobs. To run against an SSB
home that already exists, set `HIGHWIRE_SSB_HOME` to it: everything
under its `.ssberl` is read and written there, while HighWire's own
files (the identity registry, its indexes, the image cache, logs) stay
in `HIGHWIRE_HOME`.

HighWire runs the engine only for its own app home. A home named from
outside belongs to the engine already writing it, so HighWire attaches
to that engine and starts nothing — one repo, one writer.
`HIGHWIRE_ENGINE=spawn` starts an engine on such a home anyway, and
`HIGHWIRE_ENGINE=attach` attaches even on the app home.

`HIGHWIRE_BLOB_STORE` overrides just the blob store, for a setup that
keeps blobs outside the engine home.

On macOS, remove `~/Library/Application Support/.burrito/highwire_erts-*/`
before reinstalling a local rebuild at the same version. Burrito keeps
the unpacked release there under a directory named by app version and
Erlang version, so it reuses the old unpacked code for a same-version
rebuild. A new version unpacks into its own directory.

## License

MIT (see `LICENSE`). See `THIRD_PARTY.md` for the erlbutt/GPL notice.
