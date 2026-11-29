defmodule HighWire.Storage do
  @moduledoc """
  What this install takes up on disk.

  A local-first client keeps everything: the feed log, every blob it has
  replicated, and the indexes built over them. The disk is the account,
  so "how much" is worth being able to answer.

  Each area is measured by walking it once and caching the result for a
  few minutes — the numbers move only as messages arrive, and a walk over
  tens of thousands of content-addressed files is work. The areas never
  nest: the engine home is one area and it holds the blob store, so
  nothing is counted twice.
  """

  alias HighWire.Blob

  @fresh_ms 5 * 60 * 1000

  @doc """
  `%{total: bytes, areas: [%{label: label, path: path, bytes: n, files: n}]}`.
  """
  def summary do
    case :persistent_term.get({__MODULE__, :summary}, nil) do
      {at, summary} ->
        if System.monotonic_time(:millisecond) - at < @fresh_ms, do: summary, else: measure()

      _ ->
        measure()
    end
  rescue
    _ -> measure()
  end

  @doc "A byte count as a reader reads it."
  def format(bytes) when bytes < 1024, do: "#{bytes} B"
  def format(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} KB"

  def format(bytes) when bytes < 1024 * 1024 * 1024,
    do: "#{Float.round(bytes / (1024 * 1024), 1)} MB"

  def format(bytes), do: "#{Float.round(bytes / (1024 * 1024 * 1024), 1)} GB"

  defp measure do
    home = HighWire.home_dir()

    areas =
      [
        {"Engine home", HighWire.ssb_dir()},
        {"Image cache", Blob.cache_root()},
        {"Search index", Path.join(home, "search.dets")},
        {"Blob index", Path.join(home, "blob-index.dets")},
        {"Drafts", Path.join(home, "drafts")}
      ]
      |> Enum.map(fn {label, path} ->
        {bytes, files} = walk(path)
        %{label: label, path: path, bytes: bytes, files: files}
      end)

    summary = %{areas: areas, total: Enum.reduce(areas, 0, &(&1.bytes + &2))}
    :persistent_term.put({__MODULE__, :summary}, {System.monotonic_time(:millisecond), summary})
    summary
  end

  defp walk(path) do
    case File.ls(path) do
      {:ok, names} ->
        Enum.reduce(names, {0, 0}, fn name, acc -> add(Path.join(path, name), acc) end)

      _ ->
        {0, 0}
    end
  end

  # A regular file is its own size; a directory is its contents. Nothing
  # else on disk is this install's to count.
  defp add(path, {bytes, files}) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        {bytes + size, files + 1}

      {:ok, %File.Stat{type: :directory}} ->
        {dir_bytes, dir_files} = walk(path)
        {bytes + dir_bytes, files + dir_files}

      _ ->
        {bytes, files}
    end
  end
end
