defmodule HighWireWeb.Live.Tasks do
  @moduledoc """
  Runs a store call in a task beside a LiveView, and always sends an
  answer.

  A task that raises or throws would leave the page waiting on a message
  that never comes, so its control stays held with nothing to say. This
  turns the crash into `{:error, {:crashed, reason}}` and sends it like
  any other answer.
  """

  @doc """
  Starts `work` in a task and sends its answer to `view`.

  `reply` turns the answer into the message the page handles, so each
  page keeps its own message shape.
  """
  @spec start(pid(), (term() -> term()), (-> term())) :: {:ok, pid()}
  def start(view, reply, work) do
    Task.start(fn -> send(view, reply.(guarded(work))) end)
  end

  defp guarded(work) do
    try do
      work.()
    rescue
      error -> {:error, {:crashed, Exception.message(error)}}
    catch
      kind, reason -> {:error, {:crashed, {kind, reason}}}
    end
  end
end
