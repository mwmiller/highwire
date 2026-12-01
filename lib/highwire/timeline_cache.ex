defmodule HighWire.TimelineCache do
  @moduledoc """
  The last complete feed payload on disk, so a new session opens on the
  feed the last one closed instead of an empty page while the engine
  boots.

  The Timeline builds this payload at every finalize and broadcasts it;
  writing it beside the store means the first mount of the next session
  has rows, names and avatars to draw before the engine has answered.
  The cache is not a source of truth: the first payload the window
  builds replaces it wholesale, exactly as it replaces the empty page.

  A missing, unreadable or foreign file reads as nothing — that is the
  safe answer for a cache. The payload is tagged with a version, so a
  cached shape from another build is ignored rather than shown.
  """

  require Logger

  @version 1

  @doc "The cache file, under the app home."
  @spec path() :: String.t()
  def path, do: Path.join(HighWire.home_dir(), "timeline.cache")

  @doc """
  The last payload saved, or nil when there is nothing usable to show.
  """
  @spec load(String.t()) :: map() | nil
  def load(path \\ path()) do
    with {:ok, binary} <- File.read(path),
         {@version, %{feed: feed, messages: messages} = payload} <- decode(binary),
         true <- is_list(feed) and is_list(messages) do
      payload
    else
      _ -> nil
    end
  end

  @doc """
  Save a payload for the next session. Writes beside the file and
  renames over it, so a reader never sees half a payload.
  """
  @spec save(map(), String.t()) :: :ok
  def save(payload, path \\ path())

  def save(%{feed: feed, messages: messages} = payload, path)
      when is_list(feed) and is_list(messages) do
    binary = :erlang.term_to_binary({@version, payload}, [:compressed])
    tmp = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, binary),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      error -> complain(path, error)
    end
  rescue
    error -> complain(path, error)
  end

  def save(_payload, _path), do: :ok

  defp decode(binary) do
    :erlang.binary_to_term(binary, [:safe])
  rescue
    ArgumentError -> :error
  end

  # A failed write costs the next session its warm start, not this one.
  defp complain(path, error) do
    Logger.debug("timeline cache: cannot write #{inspect(path)}: #{inspect(error)}")
    :ok
  end
end
