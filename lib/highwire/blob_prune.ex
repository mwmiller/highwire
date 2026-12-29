defmodule HighWire.BlobPrune do
  @moduledoc """
  Picks blobs to remove, and removes them on request.

  A preview protects, in order:

    * avatars — every blob the profile read model names as a feed's
      picture
    * blobs someone asked for inside the viewed window, from
      `HighWire.BlobAccess` (served at `/blob/<hex>` or wanted by a page)
    * blobs that arrived inside the minimum-age window

  The kind and size-band filters only narrow what may be removed; a
  blob outside them is kept, not deleted. A preview needs both the
  avatar list and the view history; when either cannot be read it
  answers `{:error, reason}` and no prune is offered.

  `delete/1` removes the files the preview named — the store file and
  any matching copy in the image cache — so nothing else is touched.
  """

  alias HighWire.{Blob, BlobAccess}
  alias HighWire.SSB.Profile

  @type opts :: %{
          viewed_days: non_neg_integer(),
          min_age_days: non_neg_integer(),
          kind: atom(),
          band: atom()
        }

  @doc """
  What a prune with `opts` would remove from `rows`, and what stays.

  `rows` are the blob index rows (`%{hex, ref, kind, size, mtime}`).
  """
  @spec preview([map()], opts()) ::
          {:ok,
           %{
             remove: [map()],
             remove_files: non_neg_integer(),
             remove_bytes: non_neg_integer(),
             avatars: non_neg_integer(),
             viewed: non_neg_integer(),
             recent: non_neg_integer()
           }}
          | {:error, :avatars_unavailable | :views_unavailable}
  def preview(rows, opts) when is_list(rows) and is_map(opts) do
    with {:ok, avatar_hexes} <- avatar_hexes(),
         {:ok, viewed} <- viewed_map(opts) do
      now = System.system_time(:second)
      viewed_since = now - opts.viewed_days * 86_400
      fresh_since = now - opts.min_age_days * 86_400

      acc = %{
        remove: [],
        remove_files: 0,
        remove_bytes: 0,
        avatars: 0,
        viewed: 0,
        recent: 0
      }

      preview =
        rows
        |> Enum.reduce(acc, fn row, acc ->
          cond do
            MapSet.member?(avatar_hexes, row.hex) ->
              keep(acc, :avatars)

            opts.viewed_days > 0 and viewed?(Map.get(viewed, row.hex), viewed_since) ->
              keep(acc, :viewed)

            opts.min_age_days > 0 and row.mtime > fresh_since ->
              keep(acc, :recent)

            selected?(row, opts) ->
              removable(acc, row)

            true ->
              acc
          end
        end)
        |> Map.update!(:remove, &Enum.reverse/1)

      {:ok, preview}
    end
  end

  @doc """
  Delete the store files and image-cache copies named by a preview's
  `remove` rows.

  Missing files count as gone; a file that cannot be removed counts as
  a failure. Returns the hex keys that are no longer needed so a caller
  can drop them from its list.
  """
  @spec delete([map()]) :: %{
          deleted: non_neg_integer(),
          freed: non_neg_integer(),
          failed: non_neg_integer(),
          gone: [binary()]
        }
  def delete(rows) when is_list(rows) do
    Enum.reduce(rows, %{deleted: 0, freed: 0, failed: 0, gone: []}, fn row, acc ->
      acc =
        Enum.reduce(files_of(row.hex), acc, fn {path, size}, acc ->
          case File.rm(path) do
            :ok -> %{acc | deleted: acc.deleted + 1, freed: acc.freed + size}
            {:error, :enoent} -> acc
            {:error, _reason} -> %{acc | failed: acc.failed + 1}
          end
        end)

      %{acc | gone: [row.hex | acc.gone]}
    end)
  end

  defp keep(acc, key), do: Map.update!(acc, key, &(&1 + 1))

  # A removable row counts the files actually on disk — the store file
  # and any cache copy — so the numbers match what delete removes.
  defp removable(acc, row) do
    case files_of(row.hex) do
      [] ->
        acc

      files ->
        bytes = Enum.reduce(files, 0, fn {_path, size}, sum -> sum + size end)

        %{
          acc
          | remove: [row | acc.remove],
            remove_files: acc.remove_files + length(files),
            remove_bytes: acc.remove_bytes + bytes
        }
    end
  end

  defp viewed?(last, since) when is_integer(last), do: last >= since
  defp viewed?(_last, _since), do: false

  defp selected?(row, opts) do
    (opts.kind == :all or row.kind == opts.kind) and
      (opts.band == :any or band_of(row.size) == opts.band)
  end

  defp band_of(size) when size < 100 * 1024, do: :small
  defp band_of(size) when size < 1024 * 1024, do: :medium
  defp band_of(_size), do: :large

  defp viewed_map(%{viewed_days: 0}), do: {:ok, %{}}

  defp viewed_map(_opts) do
    case BlobAccess.all() do
      {:ok, rows} -> {:ok, rows}
      {:error, _reason} -> {:error, :views_unavailable}
    end
  end

  defp avatar_hexes do
    case Profile.avatar_refs() do
      {:ok, refs} ->
        hexes =
          refs
          |> Enum.flat_map(fn ref ->
            case Blob.ref_to_hex(ref) do
              {:ok, hex} -> [hex]
              :error -> []
            end
          end)
          |> MapSet.new()

        {:ok, hexes}

      {:error, _reason} ->
        {:error, :avatars_unavailable}
    end
  end

  # Both places a blob's bytes can sit: the engine store and the image
  # cache. Only regular files that exist count.
  defp files_of(hex) do
    case Blob.store_path(hex) do
      nil ->
        []

      store ->
        [store, Blob.cache_path(hex)]
        |> Enum.flat_map(fn path ->
          case File.stat(path) do
            {:ok, %File.Stat{type: :regular, size: size}} -> [{path, size}]
            _ -> []
          end
        end)
    end
  end
end
