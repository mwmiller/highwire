defmodule HighWireWeb.BlobControllerTest do
  @moduledoc """
  The avatar/image serving layer: `/blob/<hex>` resolves through
  HighWire's cache, then the engine's own blob store, then a neutral
  missing-blob placeholder — never an identicon — while
  `/identicon/<hex>` serves the deterministic Excon identicon for
  feeds without an avatar image. Everything lives under the test home
  (`~/.highwire-test`), so these tests never touch the real stores.
  """
  use HighWireWeb.ConnCase, async: true

  alias HighWire.Blob

  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "cached-bytes">>
  @jpeg <<0xFF, 0xD8, 0xFF, 0xE0, "from-store">>

  setup do
    hex = :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)
    cache = Path.join(Blob.cache_root(), hex)
    gen = Path.join([Blob.cache_root(), "gen", hex])
    store = Blob.store_path(hex)

    on_exit(fn ->
      File.rm(cache)
      File.rm(gen)
      if store, do: File.rm(store)
    end)

    %{hex: hex, cache: cache, gen: gen, store: store}
  end

  test "serves bytes already in HighWire's cache", %{conn: conn, hex: hex, cache: cache} do
    File.mkdir_p!(Path.dirname(cache))
    File.write!(cache, @png)

    conn = get(conn, "/blob/#{hex}")

    assert response(conn, 200) == @png
    assert media_type(conn) == "image/png"
    # keyed by the hash of its bytes, so the file is immutable: cached hard
    assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
  end

  test "a hit in the engine's own store is served directly, without copying", %{
    conn: conn,
    hex: hex,
    cache: cache,
    store: store
  } do
    File.mkdir_p!(Path.dirname(store))
    File.write!(store, @jpeg)
    refute File.exists?(cache)

    conn = get(conn, "/blob/#{hex}")
    assert response(conn, 200) == @jpeg
    assert media_type(conn) == "image/jpeg"
    # the store is the source of truth — nothing is duplicated into the cache
    refute File.exists?(cache)

    # once the store stops holding it, the placeholder takes over
    File.rm!(store)
    conn = get(build_conn(), "/blob/#{hex}")
    assert media_type(conn) == "image/svg+xml"
  end

  test "a zero-byte store file falls through to the placeholder", %{
    conn: conn,
    hex: hex,
    cache: cache,
    store: store
  } do
    File.mkdir_p!(Path.dirname(store))
    File.write!(store, "")

    conn = get(conn, "/blob/#{hex}")

    assert media_type(conn) == "image/svg+xml"
    assert response(conn, 200) =~ "<svg"
    refute File.exists?(cache)
  end

  test "a missing blob serves the neutral placeholder, never an identicon", %{
    conn: conn,
    hex: hex,
    cache: cache,
    gen: gen
  } do
    conn = get(conn, "/blob/#{hex}")

    assert media_type(conn) == "image/svg+xml"
    body = response(conn, 200)
    # the missing-blob glyph carries a dashed frame and follows the
    # stored theme cookie (dark when unset); Excon identicons carry neither
    assert body =~ "stroke-dasharray"
    assert body =~ "#212429"
    refute body =~ "prefers-color-scheme"
    # the placeholder waits on bytes that have not arrived, so its window
    # is short — the real blob takes over the URL as soon as it lands
    assert get_resp_header(conn, "cache-control") == ["private, no-cache"]
    refute File.exists?(cache)
    refute File.exists?(gen)

    # the stored light theme gets the light variant
    light = get(build_conn() |> put_req_header("cookie", "theme=light"), "/blob/#{hex}")
    assert response(light, 200) =~ "#e4e4e7"
    refute response(light, 200) =~ "#212429"

    # static bytes: the next request answers identically
    conn = get(build_conn(), "/blob/#{hex}")
    assert response(conn, 200) == body
  end

  test "a stale Excon placeholder under gen/ is removed on sight", %{
    conn: conn,
    hex: hex,
    gen: gen
  } do
    File.mkdir_p!(Path.dirname(gen))
    File.write!(gen, "<svg>old-identicon-keyed-by-blob</svg>")

    conn = get(conn, "/blob/#{hex}")

    assert response(conn, 200) =~ "stroke-dasharray"
    refute File.exists?(gen)
  end

  test "content type follows the file's magic bytes", %{conn: conn} do
    gif = <<0x47, 0x49, 0x46, 0x38, 0x37, 0x61, "rest">>
    gif_hex = :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)
    gif_cache = Path.join(Blob.cache_root(), gif_hex)
    File.mkdir_p!(Path.dirname(gif_cache))
    File.write!(gif_cache, gif)
    on_exit(fn -> File.rm(gif_cache) end)

    conn = get(conn, "/blob/#{gif_hex}")
    assert media_type(conn) == "image/gif"
    assert response(conn, 200) == gif
  end

  test "a recording is served as a recording, so a player can play it", %{
    conn: conn,
    hex: hex,
    cache: cache
  } do
    File.mkdir_p!(Path.dirname(cache))
    File.write!(cache, <<0xFF, 0xFB, "frame">>)

    conn = get(conn, "/blob/#{hex}")

    assert media_type(conn) == "audio/mpeg"
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
  end

  test "an AVIF is served as a picture, its brand read from the box head", %{
    conn: conn,
    hex: hex,
    cache: cache
  } do
    File.mkdir_p!(Path.dirname(cache))
    # size(4) + "ftyp" + "avif" + minor + compatible brands carrying mif1
    avif = <<24::32, "ftyp", "avif", 0::32, "miaf", "mif1">>
    File.write!(cache, avif)

    conn = get(conn, "/blob/#{hex}")

    assert media_type(conn) == "image/avif"
    assert response(conn, 200) == avif
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
  end

  test "a player asking for part of a blob is answered with that part", %{
    conn: conn,
    hex: hex,
    cache: cache
  } do
    File.mkdir_p!(Path.dirname(cache))
    File.write!(cache, "0123456789")

    conn =
      conn
      |> put_req_header("range", "bytes=2-5")
      |> get("/blob/#{hex}")

    assert response(conn, 206) == "2345"
    assert get_resp_header(conn, "content-range") == ["bytes 2-5/10"]
    assert get_resp_header(conn, "accept-ranges") == ["bytes"]
  end

  test "an open-ended range runs to the end of the blob", %{
    conn: conn,
    hex: hex,
    cache: cache
  } do
    File.mkdir_p!(Path.dirname(cache))
    File.write!(cache, "0123456789")

    conn =
      conn
      |> put_req_header("range", "bytes=6-")
      |> get("/blob/#{hex}")

    assert response(conn, 206) == "6789"
    assert get_resp_header(conn, "content-range") == ["bytes 6-9/10"]
  end

  test "a range nobody can satisfy falls back to the whole blob", %{
    conn: conn,
    hex: hex,
    cache: cache
  } do
    File.mkdir_p!(Path.dirname(cache))
    File.write!(cache, "0123456789")

    conn =
      conn
      |> put_req_header("range", "bytes=50-60")
      |> get("/blob/#{hex}")

    assert response(conn, 200) == "0123456789"
  end

  test "keys that are not 64 hex characters never reach the stores", %{conn: conn} do
    for bad <- ["not-hex", String.duplicate("a", 63), String.duplicate("a", 65)] do
      conn = get(conn, "/blob/#{bad}")
      assert response(conn, 404) == "not found"
    end
  end

  test "an svg blob is sandboxed, so a linked document cannot script", %{
    conn: conn,
    hex: hex,
    cache: cache
  } do
    # Blob bytes are a peer's, and SVG is a document: served same-origin
    # it would run script in the app's origin the moment a post links it.
    File.mkdir_p!(Path.dirname(cache))

    File.write!(
      cache,
      ~s{<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>}
    )

    conn = get(conn, "/blob/#{hex}")

    assert response(conn, 200) =~ "<svg"
    assert media_type(conn) == "image/svg+xml"
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "sandbox"
  end

  test "an html blob is sandboxed, so a linked page cannot script", %{
    conn: conn,
    hex: hex,
    cache: cache
  } do
    File.mkdir_p!(Path.dirname(cache))
    File.write!(cache, "<!DOCTYPE html><html><body><script>alert(1)</script></body></html>")

    conn = get(conn, "/blob/#{hex}")

    assert response(conn, 200) =~ "<!DOCTYPE html>"
    assert media_type(conn) == "text/html"
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "sandbox"
    refute csp =~ "allow-scripts"
  end

  test "raster blobs carry nosniff too", %{conn: conn, hex: hex, cache: cache} do
    File.mkdir_p!(Path.dirname(cache))
    File.write!(cache, @png)

    conn = get(conn, "/blob/#{hex}")

    assert media_type(conn) == "image/png"
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    # A raster image is not a script-bearing document; no sandbox needed.
    assert get_resp_header(conn, "content-security-policy") == []
  end

  test "identicon: deterministic framed svg, cached immutably", %{conn: conn} do
    id = "@" <> String.duplicate("A", 43) <> "=.ed25519"
    key = Base.encode16(id, case: :lower)
    path = Path.join([Blob.cache_root(), "ident", key])
    on_exit(fn -> File.rm(path) end)

    conn = get(conn, "/identicon/#{key}")

    assert response(conn, 200) =~ "<svg"
    assert media_type(conn) == "image/svg+xml"
    assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
    assert File.regular?(path)

    # same key, same bytes — the response is safe to cache forever
    conn = get(build_conn(), "/identicon/#{key}")
    assert response(conn, 200) =~ "<svg"
  end

  test "identicon keys that are not even-length hex 404", %{conn: conn} do
    for bad <- ["zz", "abc", String.duplicate("f", 514)] do
      assert get(conn, "/identicon/#{bad}") |> response(404) == "not found"
    end
  end

  # The content-type header carries a charset; compare the media type.
  defp media_type(conn),
    do: conn |> Plug.Conn.get_resp_header("content-type") |> hd() |> String.split(";") |> hd()

  describe "POST /blob" do
    test "refuses anything that is not an image", %{conn: conn} do
      assert %{"error" => message} =
               upload(conn, "application/pdf", "a pdf") |> json_response(415)

      assert message =~ "only images"
    end

    test "refuses an upload past the engine's own 5 MiB blob cap", %{conn: conn} do
      body = :binary.copy(<<0>>, 5 * 1024 * 1024 + 1)

      assert %{"error" => message} = upload(conn, "image/png", body) |> json_response(413)
      assert message =~ "5 MB"
    end

    test "refuses an empty body", %{conn: conn} do
      assert %{"error" => message} = upload(conn, "image/png", "") |> json_response(422)
      assert message =~ "empty"
    end

    test "answers 503 while the engine is not running", %{conn: conn} do
      # The test home has no sidecar: the bytes are validated, read, and
      # then there is nothing to hand them to.
      assert %{"error" => message} = upload(conn, "image/png", @png) |> json_response(503)
      assert message =~ "not connected"
    end

    defp upload(conn, type, body) do
      conn
      |> put_req_header("content-type", type)
      |> put_req_header("x-csrf-token", Plug.CSRFProtection.get_csrf_token())
      |> post("/blob", body)
    end
  end
end
