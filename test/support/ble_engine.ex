defmodule HighWire.BleEngineFixture do
  @moduledoc """
  Starts one extra erlbutt release node for BLE bridge tests.

  It mirrors the sidecar's spawn: same release, same config, loopback
  distribution, and its own SSB home and port. The test VM must already
  be distributed (starting the sidecar does that).
  """

  def engine_rel do
    System.get_env("ERLBUTT_REL") ||
      Path.expand("../../deps/erlbutt/_build/default/rel/ssb", __DIR__)
  end

  def available?, do: File.dir?(engine_rel())

  def start(opts) do
    root = Keyword.fetch!(opts, :root)
    port = Keyword.fetch!(opts, :port)
    node = Keyword.fetch!(opts, :node)
    rel = engine_rel()

    ssb_home = Path.join(root, "ssb")
    app_home = Path.join(root, "home")
    File.mkdir_p!(ssb_home)
    File.mkdir_p!(app_home)

    config_path = Path.join(app_home, "erlbutt")
    log = Path.join(app_home, "erlbutt.log")

    File.write!(
      config_path <> ".config",
      """
      [{kernel,
        [{logger,
          [{handler, default, logger_std_h,
            \#{level => info,
              formatter => {logger_formatter, \#{depth => 64}},
              config => \#{type => {file, "#{log}"},
                           max_no_bytes => 52428800,
                           max_no_files => 3,
                           compress_on_rotate => true}}}]}]},
       {ssb, [{ssb_log_level, info},
              {ssb_home, "#{ssb_home}"},
              {port, #{port}}]}].
      """
    )

    ebin =
      Path.wildcard(Path.join(rel, "lib/*/ebin"))
      |> Enum.flat_map(&["-pa", &1])

    eval =
      "case catch net_kernel:start([#{erl_atom(node)},longnames]) of " <>
        "{ok,_} -> erlang:set_cookie(node(),#{erl_atom(Node.get_cookie())}); " <>
        "Err -> io:format(\"BLE_ENGINE_DIST ~p~n\",[Err]) end, " <>
        "case catch lists:foreach(fun(A) -> {ok,_} = application:ensure_all_started(A) " <>
        "end, [ssb, admin, silkpurse, ssb_conv]) of " <>
        "ok -> io:format(\"BLE_ENGINE_READY~n\"); " <>
        "Other -> io:format(\"BLE_ENGINE_FAIL ~p~n\",[Other]) end, timer:sleep(infinity)."

    args =
      ["-noshell"] ++
        boot_args(rel) ++
        ebin ++
        [
          "-config",
          config_path,
          "-kernel",
          "inet_dist_use_interface",
          "{127,0,0,1}",
          "-eval",
          eval
        ]

    os_port =
      Port.open({:spawn_executable, engine_erl(rel)}, [
        :binary,
        :exit_status,
        {:cd, rel},
        {:env, [{~c"ERL_EPMD_ADDRESS", ~c"127.0.0.1"}]},
        {:args, args}
      ])

    os_pid =
      case :erlang.port_info(os_port, :os_pid) do
        {:os_pid, pid} -> pid
        _other -> nil
      end

    %{
      os_port: os_port,
      os_pid: os_pid,
      node: node,
      port: port,
      secret_path: Path.join([ssb_home, ".ssberl", "secret"])
    }
  end

  def stop(%{os_pid: os_pid, os_port: os_port}) do
    if is_integer(os_pid) do
      System.cmd("kill", ["-KILL", to_string(os_pid)], stderr_to_stdout: true)
    end

    if is_port(os_port) do
      try do
        Port.close(os_port)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  defp engine_erl(rel) do
    case Path.wildcard(Path.join(rel, "erts-*/bin/erl")) ++
           Path.wildcard(Path.join(rel, "erts-*/bin/erl.exe")) do
      [erl | _] -> erl
      [] -> System.find_executable("erl")
    end
  end

  defp boot_args(rel) do
    if Path.wildcard(Path.join(rel, "erts-*")) != [] do
      case Path.wildcard(Path.join(rel, "releases/*/start_clean.boot")) do
        [bootfile | _] -> ["-boot", String.trim_trailing(bootfile, ".boot")]
        [] -> []
      end
    else
      []
    end
  end

  defp erl_atom(atom) do
    escaped =
      atom
      |> Atom.to_string()
      |> String.replace("\\", "\\\\")
      |> String.replace("'", "\\'")

    "'" <> escaped <> "'"
  end
end
