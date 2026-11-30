defmodule HighWireWeb.Telemetry do
  @moduledoc """
  The figures the Phoenix dashboard reports.

  The default Phoenix set — every endpoint request, every route, every
  VM queue — says more about the framework than about this app. What
  matters here is what HighWire spends its time on: publishing to the
  engine, loading a feed page, folding the search index, and the engine
  calls in between. Each span is emitted where the app already waits, so
  a slow number on the dashboard names the step the reader felt.

  Endpoint timings and memory already have their own LiveDashboard pages.
  """

  use Supervisor
  import Telemetry.Metrics

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    children = [
      # Telemetry poller will execute the given period measurements
      # every 13_000ms. Learn more here: https://hexdocs.pm/telemetry_metrics
      #
      # 13 — prime seconds, like every recurring period in the client: no
      # heartbeat lines up with another, so their work does not stack.
      {:telemetry_poller, measurements: periodic_measurements(), period: 13_000}
      # Add reporters as children of your supervision tree.
      # {Telemetry.Metrics.ConsoleReporter, metrics: metrics()}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  def metrics do
    [
      # What a reader waits for, all on one tab.
      summary("highwire.timeline.publish.duration",
        unit: {:native, :millisecond},
        tags: [:result],
        description: "Time for the engine to accept a published message.",
        reporter_options: [nav: "HighWire"]
      ),
      summary("highwire.timeline.feed.duration",
        unit: {:native, :millisecond},
        tags: [:view, :result],
        description: "Time to load one page of a timeline view.",
        reporter_options: [nav: "HighWire"]
      ),
      summary("highwire.search.query.duration",
        unit: {:native, :millisecond},
        description: "Time to fold the whole search index for one query.",
        reporter_options: [nav: "HighWire"]
      ),
      summary("highwire.engine.call.duration",
        unit: {:native, :millisecond},
        tags: [:method, :result],
        description: "Time for one engine plugin call over distribution.",
        reporter_options: [nav: "HighWire"]
      )
    ]
  end

  defp periodic_measurements do
    [
      # A module, function and arguments to be invoked periodically.
      # This function must call :telemetry.execute/3 and a metric must be added above.
      # {HighWireWeb, :count_users, []}
    ]
  end
end
