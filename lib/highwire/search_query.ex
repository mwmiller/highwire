defmodule HighWire.SearchQuery do
  @moduledoc """
  A search string read once.

  `author:` (or `from:`) narrows to one feed, `channel:` to one channel,
  and every remaining word must appear in the post text or the author's
  feed id. The leading `@`, `~`, `#` or `/` a reader might type is not
  part of the name, and names compare without case.

  One reading serves both searches — the store-wide index, which folds
  the compiled query over every record, and the view's filter over the
  window on screen — so a query means the same thing on both sides.
  """

  defstruct author: nil, channel: nil, words: [], res: []

  @type t :: %__MODULE__{
          author: [String.t()] | nil,
          channel: String.t() | nil,
          words: [String.t()],
          res: [Regex.t()]
        }

  @doc """
  Read a query, compiling each word once. A field with an empty value is
  not a field: `author:` is a word of the query, colon and all.
  """
  @spec parse(String.t()) :: t()
  def parse(q) when is_binary(q) do
    {author, channel, words} =
      q
      |> String.split(~r/\s+/, trim: true)
      |> Enum.reduce({nil, nil, []}, &word/2)

    words = Enum.reverse(words)

    %__MODULE__{
      author: author,
      channel: channel,
      words: words,
      res: Enum.map(words, &Regex.compile!(Regex.escape(&1), "iu"))
    }
  end

  @doc """
  Whether a post answers this query.

  Every word must be found in the post's text or its author; a word in
  the author alone still answers, which is how a query can narrow to a
  person without a field.
  """
  @spec match?(t(), binary() | nil, binary() | nil, binary() | nil) :: boolean()
  def match?(%__MODULE__{} = q, author, text, channel) do
    author_ok?(q.author, author) and channel_ok?(q.channel, channel) and
      text_ok?(q.res, text, author)
  end

  @doc """
  Whether every word of the query appears in one of `names`.

  A contact row is about people, not text; its names are what a search
  can find it by.
  """
  @spec match_names?(t(), [binary()]) :: boolean()
  def match_names?(%__MODULE__{res: []}, _names), do: false

  def match_names?(%__MODULE__{res: res}, names) when is_list(names) do
    Enum.all?(res, fn re -> Enum.any?(names, &Regex.match?(re, &1)) end)
  end

  @doc """
  The same query with more feed ids answering its author field.

  `author:` is matched against feed ids, which say nothing to a reader
  who knows the person by name; the caller turns a name into the ids it
  belongs to and adds them here. A query without an author field is
  unchanged.
  """
  @spec with_author_ids(t(), [String.t()]) :: t()
  def with_author_ids(%__MODULE__{author: nil} = q, _ids), do: q

  def with_author_ids(%__MODULE__{author: ids} = q, extra) when is_list(extra),
    do: %{q | author: Enum.uniq(ids ++ extra)}

  @doc "A feed's id without the marker a reader may have typed, lowercased."
  @spec author_name(binary()) :: binary()
  def author_name(value) when is_binary(value) do
    value
    |> String.trim_leading("@")
    |> String.trim_leading("~")
    |> String.downcase()
  end

  @doc "A channel's name without the leading `#` or `/`, lowercased."
  @spec channel_name(binary()) :: binary()
  def channel_name(value) when is_binary(value) do
    value
    |> String.trim_leading("#")
    |> String.trim_leading("/")
    |> String.downcase()
  end

  defp word(text, acc) do
    case String.split(text, ":", parts: 2) do
      [field, value] when value != "" -> field(String.downcase(field), value, text, acc)
      _ -> keep(text, acc)
    end
  end

  defp field(name, value, _text, {_author, channel, words}) when name in ["author", "from"],
    do: {[author_name(value)], channel, words}

  defp field("channel", value, _text, {author, _channel, words}),
    do: {author, channel_name(value), words}

  # Anything else is a word of the query, colon and all.
  defp field(_name, _value, text, acc), do: keep(text, acc)

  defp keep(text, {author, channel, words}), do: {author, channel, [text | words]}

  defp author_ok?(nil, _author), do: true

  # The author field is folded on its way in (`author_name/1` strips the
  # marker and lowercases what is left), and `with_author_ids/2` adds the
  # ids a name resolved to as the store spells them. A feed id is a key,
  # so its case is part of it and the two sides need folding here as
  # well: folding only the post's author is why a name never found its
  # own posts.
  defp author_ok?(ids, author) when is_binary(author) do
    downcased = String.downcase(author)
    Enum.any?(ids, &String.contains?(downcased, String.downcase(&1)))
  end

  defp author_ok?(_ids, _author), do: false

  defp channel_ok?(nil, _channel), do: true
  defp channel_ok?(want, channel) when is_binary(channel), do: channel_name(channel) == want
  defp channel_ok?(_want, _channel), do: false

  defp text_ok?([], _text, _author), do: true

  defp text_ok?(res, text, author) do
    text = if is_binary(text), do: text, else: ""
    author = if is_binary(author), do: author, else: ""

    Enum.all?(res, &(Regex.match?(&1, text) or Regex.match?(&1, author)))
  end
end
