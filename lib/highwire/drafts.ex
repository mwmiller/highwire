defmodule HighWire.Drafts do
  @moduledoc """
  Composer text that outlives the page.

  A draft belongs to an identity and to one box: the feed composer, or
  the reply in a thread. Text typed into either is written down as it
  changes, so leaving the page, restarting the engine, or quitting the
  app does not take the words with it, and the box is filled back in
  the way the reader left it.

  Drafts live in the app home (`drafts/`), one file per identity, with
  the identity keyed by its digest: an SSB id carries `/`, and a file
  name cannot. They describe what this reader was typing, not anything
  the engine signs, so nothing here travels to the engine or the
  network.
  """

  use GenServer

  require Logger

  @doc """
  Whether drafts are kept at all.

  On by default; the test configuration turns it off so a case that
  types into a composer cannot leave text behind for the next one to
  restore.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, true)

  @doc "The box at the top of the feed."
  @spec compose_key() :: String.t()
  def compose_key, do: "compose"

  @doc "The reply box under the thread rooted at `key`."
  @spec reply_key(String.t()) :: String.t()
  def reply_key(key) when is_binary(key), do: "reply:" <> key

  @doc "One identity's draft for one box, or nil when none is kept."
  @spec get(String.t(), String.t()) :: map() | nil
  def get(identity, key) when is_binary(identity) and is_binary(key) do
    if enabled?(), do: call({:get, identity, key}, nil), else: nil
  end

  @doc """
  Keep `draft` for that box, or drop the box when the draft says
  nothing — an empty box is not worth coming back to.
  """
  @spec put(String.t(), String.t(), map()) :: :ok
  def put(identity, key, draft) when is_binary(identity) and is_binary(key) and is_map(draft) do
    if enabled?(), do: call({:put, identity, key, draft}, :ok), else: :ok
  end

  @doc "Forget one identity's draft for one box."
  @spec clear(String.t(), String.t()) :: :ok
  def clear(identity, key) when is_binary(identity) and is_binary(key) do
    if enabled?(), do: call({:clear, identity, key}, :ok), else: :ok
  end

  @doc "Where one identity's drafts live."
  @spec path(String.t()) :: Path.t()
  def path(identity) when is_binary(identity) do
    Path.join(dir(), digest(identity) <> ".json")
  end

  defp dir, do: Path.join(HighWire.home_dir(), "drafts")

  # The draft store is a convenience, never a reason a page fails to
  # mount or a publish is refused.
  defp call(message, fallback) do
    case Process.whereis(__MODULE__) do
      nil -> fallback
      pid -> GenServer.call(pid, message)
    end
  catch
    :exit, _ -> fallback
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts), do: {:ok, %{drafts: %{}}}

  @impl true
  def handle_call({:get, identity, key}, _from, state) do
    {drafts, state} = load(state, identity)
    {:reply, Map.get(drafts, key), state}
  end

  def handle_call({:put, identity, key, draft}, _from, state) do
    {drafts, state} = load(state, identity)
    drafts = if blank?(draft), do: Map.delete(drafts, key), else: Map.put(drafts, key, draft)

    {:reply, :ok, keep(state, identity, drafts)}
  end

  def handle_call({:clear, identity, key}, _from, state) do
    {drafts, state} = load(state, identity)
    {:reply, :ok, keep(state, identity, Map.delete(drafts, key))}
  end

  # An empty box and a box holding only whitespace are the same draft:
  # nothing worth restoring.
  defp blank?(draft) do
    body = Map.get(draft, "body", "")
    not is_binary(body) or String.trim(body) == ""
  end

  defp keep(state, identity, drafts) do
    write(identity, drafts)
    %{state | drafts: Map.put(state.drafts, identity, drafts)}
  end

  defp load(state, identity) do
    case Map.fetch(state.drafts, identity) do
      {:ok, drafts} ->
        {drafts, state}

      :error ->
        drafts = read(identity)
        {drafts, %{state | drafts: Map.put(state.drafts, identity, drafts)}}
    end
  end

  defp read(identity) do
    with {:ok, body} <- File.read(path(identity)),
         {:ok, %{} = drafts} <- Jason.decode(body) do
      drafts
    else
      _ -> %{}
    end
  end

  defp write(identity, drafts) do
    if drafts == %{} do
      _ = File.rm(path(identity))
    else
      with :ok <- File.mkdir_p(dir()),
           {:error, reason} <- File.write(path(identity), Jason.encode!(drafts)) do
        Logger.warning("drafts: could not keep a draft: #{inspect(reason)}")
      end
    end

    :ok
  end

  defp config, do: Application.get_env(:highwire, :drafts, [])

  defp digest(identity) do
    :crypto.hash(:sha256, identity) |> Base.encode16(case: :lower)
  end
end
