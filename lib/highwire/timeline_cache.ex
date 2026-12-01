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

  The cache is only ever the public feed. The store keeps private
  messages sealed, and a decrypted one reaches a view as a paged reply
  rather than through this payload — but this file is plaintext, so a
  private row or message is dropped here as well, whatever the caller
  hands over. Nothing held in the clear is worth a warm start.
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
    payload = %{
      payload
      | feed: Enum.reject(feed, &private?/1),
        messages: Enum.reject(messages, &private?/1)
    }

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

  # A feed row holds its head message under `msg` and its newest replies
  # under `recent`; the flat list holds messages themselves. Any of them
  # marked private takes the row out of the cache.
  defp private?(%{msg: msg} = row) do
    private_message?(msg) or
      Enum.any?(List.wrap(Map.get(row, :recent)), &private_message?/1)
  end

  defp private?(msg), do: private_message?(msg)

  defp private_message?(%{"value" => value}) when is_map(value) do
    value["private"] == true or private_content?(value["content"])
  end

  defp private_message?(_), do: false

  # The shapes a decrypted message carries: the patched `private` flag on
  # the value, or the recipients it was sealed for inside its content.
  defp private_content?(%{"private" => true}), do: true
  defp private_content?(%{"recps" => recps}) when is_list(recps), do: recps != []
  defp private_content?(_), do: false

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
