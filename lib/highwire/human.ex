defmodule HighWire.Human do
  @moduledoc """
  Quantities as a reader reads them.

  Sizes and spans live here together so the pages that report them cannot
  drift apart: the import page says how much it has copied and how long it
  has been at it, the storage report says how much the install keeps, and
  both count the same way.

  Relative labels ("5m ago") are not here; those belong to
  `HighWireWeb.Components.Time`, whose wording the browser also maintains.
  """

  @doc """
  A byte count: `"812 B"`, `"4.2 KB"`, `"1.4 MB"`, `"3.0 GB"`.

  Powers of 1024, one decimal above a kilobyte — the units a disk reports.
  """
  @spec bytes(non_neg_integer()) :: String.t()
  def bytes(n) when is_integer(n) and n >= 0 do
    cond do
      n >= 1_073_741_824 -> "#{Float.round(n / 1_073_741_824, 1)} GB"
      n >= 1_048_576 -> "#{Float.round(n / 1_048_576, 1)} MB"
      n >= 1_024 -> "#{Float.round(n / 1_024, 1)} KB"
      true -> "#{n} B"
    end
  end

  @doc """
  A span of seconds: `"45s"`, `"1m 24s"`, `"2h 5m"`, `"3d 4h"`.

  The two largest units that matter, and a trailing zero part is left off
  — a whole minute is `"1m"`, not `"1m 0s"` — because the smaller unit
  carries nothing a reader wants. Negative input reads as zero: a clock
  that has not started has not run backwards.
  """
  @spec duration(integer()) :: String.t()
  def duration(seconds) when is_integer(seconds) do
    s = max(seconds, 0)

    cond do
      s < 60 -> "#{s}s"
      s < 3_600 -> pair(div(s, 60), "m", rem(s, 60), "s")
      s < 86_400 -> pair(div(s, 3_600), "h", rem(s, 3_600) |> div(60), "m")
      true -> pair(div(s, 86_400), "d", rem(s, 86_400) |> div(3_600), "h")
    end
  end

  defp pair(whole, unit, 0, _rest), do: "#{whole}#{unit}"
  defp pair(whole, unit, rest, rest_unit), do: "#{whole}#{unit} #{rest}#{rest_unit}"
end
