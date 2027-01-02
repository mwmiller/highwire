defmodule HighWire.Ble.Settings do
  @moduledoc """
  The saved on/off choice for the BLE transport.

  The choice lives in `ble.json` under the app home, so it survives a
  restart while the `enabled` key in the app config stays the default for
  an install that has never saved one. Writes go to a temporary file and
  are renamed into place, so a half-written file is never read.
  """

  @path "ble.json"

  @doc "The file the saved choice lives in."
  @spec path() :: Path.t()
  def path, do: Path.join(HighWire.home_dir(), @path)

  @doc "The saved on/off choice, or nil when none was saved."
  @spec enabled() :: boolean() | nil
  def enabled do
    case File.read(path()) do
      {:ok, bin} ->
        case Jason.decode(bin) do
          {:ok, %{"enabled" => enabled}} when is_boolean(enabled) -> enabled
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc "Save the on/off choice."
  @spec put_enabled(boolean()) :: :ok | {:error, term()}
  def put_enabled(enabled) when is_boolean(enabled) do
    tmp = path() <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path())),
         {:ok, bin} <- Jason.encode(%{"enabled" => enabled}),
         :ok <- File.write(tmp, bin),
         :ok <- File.rename(tmp, path()) do
      :ok
    end
  end

  @doc "Forget the saved choice, so the config default applies again."
  @spec clear() :: :ok
  def clear do
    _ = File.rm(path())
    :ok
  end
end
