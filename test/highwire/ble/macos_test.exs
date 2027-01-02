defmodule HighWire.Ble.MacOSTest do
  use ExUnit.Case, async: true

  alias HighWire.Ble.MacOS

  @key "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="
  @fail_key "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI="

  setup do
    tmp = Path.join(System.tmp_dir!(), "hw-ble-macos-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    script = Path.join(tmp, "fake-helper")
    log = script <> ".log"
    File.write!(script, script_body(log))
    File.chmod!(script, 0o755)

    on_exit(fn -> File.rm_rf(tmp) end)

    {:ok, script: script, log: log}
  end

  test "maps helper events to adapter messages", %{script: script, log: log} do
    key = Base.decode64!(@key)
    pid = start_adapter!(script)

    assert :ok = MacOS.scan(pid)
    assert_receive {:ble_discovered, ^pid, %{key: ^key}}, 2_000

    assert :ok = MacOS.advertise(pid, %{key: key})
    assert_receive {:ble_up, ^pid, "p-1", %{key: ^key, role: :peripheral}}, 2_000

    attempt = make_ref()
    assert :ok = MacOS.connect(pid, key, 5_000, attempt)
    assert_receive {:ble_up, ^pid, "c-1", %{key: ^key, role: :central, attempt: ^attempt}}, 2_000

    assert :ok = MacOS.send_data(pid, "c-1", "hi")
    assert_receive {:ble_data, ^pid, "c-1", "hello"}, 2_000

    assert :ok = MacOS.disconnect(pid, "c-1")
    assert_receive {:ble_down, ^pid, "c-1", :closed}, 2_000

    commands = File.read!(log)
    assert commands =~ ~s("cmd":"scan")
    assert commands =~ ~s("cmd":"advertise")
    assert commands =~ ~s("key":"#{@key}")
    assert commands =~ ~s("cmd":"connect")
    assert commands =~ ~s("attempt":"1")
    assert commands =~ ~s("timeoutMs":5000)
    assert commands =~ ~s("cmd":"send")
    assert commands =~ ~s("data":"aGk=")
    assert commands =~ ~s("cmd":"disconnect")
  end

  test "a failed event carries the attempt reference", %{script: script} do
    pid = start_adapter!(script)
    key = Base.decode64!(@fail_key)
    attempt = make_ref()

    assert :ok = MacOS.connect(pid, key, 5_000, attempt)
    assert_receive {:ble_failed, ^pid, ^key, :timeout, ^attempt}, 2_000
  end

  test "start_link stops when the helper is missing" do
    Process.flag(:trap_exit, true)

    assert {:error, {:helper_not_found, _path}} =
             MacOS.start_link(
               helper: "/nonexistent/highwire-ble-macos",
               owner: self(),
               public_key: Base.decode64!(@key)
             )
  end

  defp start_adapter!(script) do
    {:ok, pid} =
      MacOS.start_link(
        helper: script,
        owner: self(),
        public_key: Base.decode64!(@key)
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  defp script_body(log) do
    """
    #!/bin/sh
    while IFS= read -r line; do
      printf '%s\\n' "$line" >> '#{log}'
      case "$line" in
        *'"cmd":"scan"'*)
          printf '%s\\n' '{"event":"discovered","key":"#{@key}"}'
          ;;
        *'"cmd":"advertise"'*)
          printf '%s\\n' '{"event":"up","link":"p-1","key":"#{@key}","role":"peripheral"}'
          ;;
        *'"cmd":"connect"'*)
          attempt=$(printf '%s\\n' "$line" | sed -n 's/.*"attempt":"\\([^"]*\\)".*/\\1/p')
          case "$line" in
            *'"key":"#{@fail_key}"'*)
              printf '{"event":"failed","key":"#{@fail_key}","attempt":"%s","reason":"timeout"}\\n' "$attempt"
              ;;
            *)
              printf '{"event":"up","link":"c-1","key":"#{@key}","role":"central","attempt":"%s"}\\n' "$attempt"
              ;;
          esac
          ;;
        *'"cmd":"send"'*)
          printf '%s\\n' '{"event":"data","link":"c-1","data":"aGVsbG8="}'
          ;;
        *'"cmd":"disconnect"'*)
          printf '%s\\n' '{"event":"down","link":"c-1","reason":"closed"}'
          ;;
      esac
    done
    """
  end
end
