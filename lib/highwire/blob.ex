defmodule HighWire.Blob do
  @moduledoc """
  SSB blob references (`&<base64>.sha256`) → the hex key the blob
  stores are laid out by, and the local URL that serves them.

  `/blob/<hex>` is answered from HighWire's own data: the engine's
  blob store (`blobs/<HH>/<rest>` in its `.ssberl` — erlbutt's layout),
  then the `images/` cache, then a generated placeholder. The old
  JS-client store (`~/.ssb`) is not consulted: everything on screen
  was imported or replicated into these directories.

  A blob carries no name, so what it is comes from its bytes: the
  signature says whether it is a picture, a recording, a film or
  something else, and both the route and the renderer ask.
  """

  # 32 digest bytes → 43 base64 data chars + optional '=' padding.
  @blob_ref ~r/&[A-Za-z0-9+\/]{43}={0,2}\.sha256/

  @doc """
  The URL that serves the blob behind `ref`, or nil when the reference
  is not a valid sha256 blob id (callers fall back to the color tile).
  """
  @spec url(term()) :: binary() | nil
  def url(ref) when is_binary(ref) do
    case ref_to_hex(ref) do
      {:ok, hex} -> "/blob/" <> hex
      :error -> nil
    end
  end

  def url(_), do: nil

  @doc """
  `&<base64>.sha256` → lowercase hex of the 32 digest bytes.
  """
  @spec ref_to_hex(binary()) :: {:ok, binary()} | :error
  def ref_to_hex("&" <> rest) do
    case String.split(rest, ".sha256", parts: 2) do
      [b64, ""] -> decode(b64)
      _ -> :error
    end
  end

  def ref_to_hex(_), do: :error

  @doc """
  Every valid blob reference in `text`, in order and without duplicates.
  Covers image targets, link targets and bare refs alike: any blob a
  post names is a blob the reader may want to see.
  """
  @spec refs_in(binary()) :: [binary()]
  def refs_in(text) when is_binary(text) do
    @blob_ref
    |> Regex.scan(text)
    |> List.flatten()
    |> Enum.filter(&match?({:ok, _}, ref_to_hex(&1)))
    |> Enum.uniq()
  end

  def refs_in(_), do: []

  @doc """
  The SSB reference (`&<base64>.sha256`) for these bytes — the string a
  post carries in `![alt](…)`.

  The same string is the id `blobs.add` is opened with, because erlbutt's
  own `hash_id/1` is `"&" ++ base64(sha256(Blob)) ++ ".sha256"` and the
  engine verifies the streamed bytes against the id it was given. So a
  blob the store accepted is exactly the blob the post points at, or the
  add fails loudly instead.
  """
  @spec ref(binary()) :: binary()
  def ref(bytes) when is_binary(bytes) do
    "&" <> Base.encode64(:crypto.hash(:sha256, bytes)) <> ".sha256"
  end

  @doc """
  The SSB reference for a digest written as hex — the store names the
  digest, not the bytes, so nothing has to be hashed here.
  """
  @spec ref_from_hex(binary()) :: binary()
  def ref_from_hex(hex) when is_binary(hex) do
    "&" <> Base.encode64(Base.decode16!(hex, case: :lower)) <> ".sha256"
  end

  @doc """
  The engine's blob store root.

  The engine keeps it at `blobs/` in its `.ssberl`, so this follows
  `HIGHWIRE_SSB_HOME`. A store kept somewhere else is named outright
  by `HIGHWIRE_BLOB_STORE`; a `~` in either is expanded like a shell
  would.
  """
  def store_root do
    :highwire
    |> Application.get_env(:blob_store, Path.join(HighWire.ssb_dir(), "blobs"))
    |> Path.expand()
  end

  @doc "HighWire's image cache: generated placeholders and legacy copies."
  def cache_root, do: Path.join(HighWire.home_dir(), "images")

  @doc "The image-cache path for a hex key."
  def cache_path(hex) when is_binary(hex), do: Path.join(cache_root(), hex)

  @doc """
  The engine-store path for a hex key.

  erlbutt addresses blobs by the minimal uppercase hex of the digest
  (`integer_to_binary(hash, 16)` — no leading zero nibbles, letters
  upper), split two characters for the directory. A key that shortens
  below that split cannot exist on disk and answers nil, matching the
  engine's own not_found.
  """
  def store_path(hex) do
    hex = hex |> String.upcase() |> String.replace_leading("0", "")

    case hex do
      <<dir::binary-size(2), rest::binary>> -> Path.join([store_root(), dir, rest])
      _too_short -> nil
    end
  end

  @doc "True when the blob behind `ref` is already on disk (cache or store)."
  def local?(ref) do
    case ref_to_hex(ref) do
      {:ok, hex} ->
        File.regular?(Path.join(cache_root(), hex)) or store_file?(hex)

      :error ->
        # not a servable ref at all — nothing to want
        true
    end
  end

  @doc """
  Where the bytes behind `ref` sit on disk, when they are already here.

  The cache is asked first — that is where an attached picture lands —
  and the content-addressed store answers for anything the sidecar
  pulled. `{:error, :enoent}` covers both a ref that is not a ref and
  bytes that have not arrived: the caller knows which blob it asked
  for, so it can say which one is missing.
  """
  @spec file(binary()) :: {:ok, Path.t()} | {:error, :enoent}
  def file(ref) when is_binary(ref) do
    case ref_to_hex(ref) do
      {:ok, hex} ->
        cached = Path.join(cache_root(), hex)

        cond do
          File.regular?(cached) -> {:ok, cached}
          store_file?(hex) -> {:ok, store_path(hex)}
          true -> {:error, :enoent}
        end

      :error ->
        {:error, :enoent}
    end
  end

  def file(_ref), do: {:error, :enoent}

  @doc """
  What kind of media a blob holds, from its first bytes.

  A blob carries no name and no extension: the bytes are the only thing
  that says what it is. The renderer asks here, so a post carrying an
  audio file can be a player rather than a picture that cannot load.
  `:missing` when the bytes have not arrived yet.
  """
  @spec media_type(binary()) :: :image | :audio | :video | :html | :file | :missing
  def media_type(ref) when is_binary(ref) do
    case ref_to_hex(ref) do
      {:ok, hex} -> kind_of(hex)
      :error -> :missing
    end
  end

  def media_type(_), do: :missing

  @doc """
  The MIME type of a blob file, from its first bytes.

  Blobs have no extension to go by, and a browser will not sniff for
  itself, so the type that goes out is the type the signature gives.
  """
  @spec content_type(Path.t()) :: {:ok, binary()} | {:error, :unreadable}
  def content_type(path) do
    # 48 bytes: the ISOBMFF head runs size(4) + "ftyp"(4) + brand(4) +
    # minor version(4), and the compatible brands that can carry `avif`
    # start at byte 16 — the first eight of them fit here.
    case File.open(path, [:read], &IO.binread(&1, 48)) do
      {:ok, head} -> {:ok, mime(head)}
      {:error, _} -> {:error, :unreadable}
    end
  end

  @doc """
  What kind of media the file at `path` holds, from its first bytes —
  the same answer `media_type/1` gives for a ref, for a caller that
  already has the path.
  """
  @spec file_kind(Path.t()) :: :image | :audio | :video | :html | :file
  def file_kind(path), do: kind(content_type(path))

  @doc false
  def store_file?(hex) do
    case store_path(hex) do
      nil -> false
      path -> File.regular?(path)
    end
  end

  # A ref names a sha256, so anything that does not decode to 32 bytes is
  # not a ref — the decoder accepts both alphabets and either padding.
  defp decode(b64) do
    case HighWire.Base64.decode(b64) do
      {:ok, bin} when byte_size(bin) == 32 -> {:ok, Base.encode16(bin, case: :lower)}
      _ -> :error
    end
  end

  # The same order the blob route serves: HighWire's own cache first,
  # then the engine's blob store.
  defp local_path(hex) do
    cache = Path.join(cache_root(), hex)

    cond do
      File.regular?(cache) ->
        cache

      is_binary(store = store_path(hex)) and stored?(store) ->
        store

      true ->
        nil
    end
  end

  defp stored?(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size > 0
      _ -> false
    end
  end

  defp kind_of(hex) do
    case local_path(hex) do
      nil -> :missing
      path -> kind(content_type(path))
    end
  end

  defp kind({:ok, "image/" <> _}), do: :image
  defp kind({:ok, "audio/" <> _}), do: :audio
  defp kind({:ok, "video/" <> _}), do: :video
  defp kind({:ok, "text/html"}), do: :html
  defp kind(_), do: :file

  # Magic bytes. An MPEG audio frame starts with eleven set bits, which
  # is why the frame check takes the second byte whole: its top three
  # bits set is the sync.
  defp mime(<<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>), do: "image/png"
  defp mime(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  defp mime(<<"GIF87a", _::binary>>), do: "image/gif"
  defp mime(<<"GIF89a", _::binary>>), do: "image/gif"
  defp mime(<<"RIFF", _::binary-size(4), "WEBP", _::binary>>), do: "image/webp"
  defp mime(<<"<svg", _::binary>>), do: "image/svg+xml"
  defp mime(<<"ID3", _::binary>>), do: "audio/mpeg"
  defp mime(<<0xFF, second, _::binary>>) when second >= 0xE0, do: "audio/mpeg"
  defp mime(<<"OggS", _::binary>>), do: "audio/ogg"
  defp mime(<<"fLaC", _::binary>>), do: "audio/flac"
  defp mime(<<"RIFF", _::binary-size(4), "WAVE", _::binary>>), do: "audio/wav"

  # ISOBMFF — the box format AVIF, HEIC, MP4 and M4A all share. The
  # signature is never at byte 0: four bytes of box size come first,
  # then "ftyp", then the brand that says what the file is. `avif` is a
  # still image and `avis` an image sequence; encoders that file AVIF
  # under a structural brand (`mif1`, `msf1`, `miaf`) name `avif` only
  # among the compatible brands behind the minor version, so those are
  # looked for there too. The HEIC family names a picture no browser
  # here can draw, so it stays a file: an image that will not render is
  # pulled from the post outright, while a file link still opens.
  defp mime(<<_::32, "ftyp", brand::binary-size(4), _::binary>>) when brand in ["avif", "avis"],
    do: "image/avif"

  defp mime(<<_::32, "ftyp", brand::binary-size(4), _::binary-size(4), compatible::binary>>)
       when brand in ["mif1", "msf1", "miaf"] do
    if compatible_brand?(compatible), do: "image/avif", else: "application/octet-stream"
  end

  defp mime(<<_::32, "ftyp", brand::binary-size(4), _::binary>>)
       when brand in ["heic", "heix", "heim", "heis", "hevc", "hevx"],
       do: "application/octet-stream"

  defp mime(<<_::32, "ftyp", "M4A ", _::binary>>), do: "audio/mp4"
  defp mime(<<_::32, "ftyp", "qt", _::binary>>), do: "video/quicktime"
  defp mime(<<_::32, "ftyp", _brand::binary-size(4), _::binary>>), do: "video/mp4"
  defp mime(<<0x1A, 0x45, 0xDF, 0xA3, _::binary>>), do: "video/webm"
  defp mime(<<"%PDF-", _::binary>>), do: "application/pdf"

  # An HTML document says so at the top: a byte order mark and whitespace
  # may come first, and the tag or doctype may be in any case.
  defp mime(head) do
    if Regex.match?(~r/\A(?:\xEF\xBB\xBF)?\s*<(?:!doctype\s+html\b|html[\s>])/i, head),
      do: "text/html",
      else: "application/octet-stream"
  end

  # A compatible brand sits every four bytes from byte 16; the head
  # read carries the first eight of them.
  defp compatible_brand?(<<"avif", _::binary>>), do: true
  defp compatible_brand?(<<"avis", _::binary>>), do: true
  defp compatible_brand?(<<_::binary-size(4), rest::binary>>), do: compatible_brand?(rest)
  defp compatible_brand?(_head), do: false
end
