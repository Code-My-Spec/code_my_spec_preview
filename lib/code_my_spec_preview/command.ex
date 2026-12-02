defmodule CodeMySpecPreview.Command do
  @moduledoc """
  Runs one build command with a deadline, inside the sandbox, with only the
  environment the build is given.

  The command starts from an empty environment (`env -i`), not this server's:
  a customer's `mix.exs` is arbitrary code, and the server's environment
  holds the API secret and the endpoint's signing key.
  """

  alias CodeMySpecPreview.Sandbox

  # Keep the end of long output: that's where the error is.
  @max_output 200_000

  @doc """
  Returns `{:ok, output}`, `{:error, {:exit, status, output}}` or
  `{:error, {:timeout, output}}`.

  Options: `:cd` (required), `:env` (map), `:timeout` (ms), `:writable` (dirs
  the sandbox may write, besides `:cd`), `:readable` (extra dirs it may read),
  `:mount_at` (mount `:cd` at this path in the sandbox, and run there).
  """
  def run([cmd | args], opts) do
    cd = Keyword.fetch!(opts, :cd)
    env = Keyword.get(opts, :env, %{})
    timeout = Keyword.get(opts, :timeout, 60_000)
    mount = if at = opts[:mount_at], do: {cd, at}
    writable = if(mount, do: [], else: [cd]) ++ Keyword.get(opts, :writable, [])
    readable = Keyword.get(opts, :readable, [])

    env_args = for {k, v} <- env, do: "#{k}=#{v}"

    [exe | argv] =
      Sandbox.wrap(["/usr/bin/env", "-i" | env_args] ++ [cmd | args], writable, readable, mount)

    port =
      Port.open({:spawn_executable, System.find_executable(exe) || exe}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: argv,
        cd: cd
      ])

    reaper = reaper(port)
    deadline = System.monotonic_time(:millisecond) + timeout

    try do
      collect(port, deadline, [])
    after
      send(reaper, :done)
    end
  end

  # If the caller is killed mid-command (an app deleted mid-build), the OS
  # process would outlive it: this kills it then.
  defp reaper(port) do
    owner = self()
    {:os_pid, pid} = Port.info(port, :os_pid)

    spawn(fn ->
      ref = Process.monitor(owner)

      receive do
        :done ->
          :ok

        {:DOWN, ^ref, _, _, _} ->
          System.cmd("kill", ["-KILL", to_string(pid)], stderr_to_stdout: true)
      end
    end)
  end

  defp collect(port, deadline, acc) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        collect(port, deadline, trim([acc, data]))

      {^port, {:exit_status, 0}} ->
        {:ok, IO.iodata_to_binary(acc)}

      {^port, {:exit_status, status}} ->
        {:error, {:exit, status, IO.iodata_to_binary(acc)}}
    after
      left ->
        kill(port)
        {:error, {:timeout, IO.iodata_to_binary(acc)}}
    end
  end

  defp trim(iodata) do
    if IO.iodata_length(iodata) > @max_output * 2 do
      bin = IO.iodata_to_binary(iodata)
      binary_part(bin, byte_size(bin) - @max_output, @max_output)
    else
      iodata
    end
  end

  # Closing the port doesn't stop the OS process. Under bwrap,
  # --die-with-parent takes the whole sandbox down with it.
  defp kill(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> System.cmd("kill", ["-KILL", to_string(pid)], stderr_to_stdout: true)
      nil -> :ok
    end

    Port.close(port)
  catch
    _, _ -> :ok
  end
end
