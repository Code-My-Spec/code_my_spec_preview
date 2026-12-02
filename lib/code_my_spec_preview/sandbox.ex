defmodule CodeMySpecPreview.Sandbox do
  @moduledoc """
  Wraps a build command in a throwaway bubblewrap sandbox (Linux).

  Configured under `config :code_my_spec_preview, :previews, sandbox: ...`:

    * `:none` runs the command as is. For development on a Mac, where
      bubblewrap doesn't exist. Never in production.
    * `{:bwrap, ro: [dirs]}`: a new namespace for everything except the
      network (`deps.get` needs it). The root is empty; `ro` dirs (the system,
      Erlang and Elixir) are mounted read-only and the build's own dirs
      read-write. It dies with the server's process.

  Memory and CPU limits are not set here; bubblewrap has no cgroup support.
  """

  # /etc/alternatives: Debian's cc, c++ and friends are links into it, and
  # deps with C code (brotli, for one) need cc.
  @system_ro ~w(/usr /bin /lib /lib64 /sbin /etc/alternatives /etc/ssl /etc/ca-certificates /etc/resolv.conf /etc/hosts /etc/passwd /etc/group)

  @doc """
  Returns the argv to run: `argv` itself, or `argv` inside bwrap.

  `mount`, a `{dir, at}` pair, mounts `dir` read-write at `at` and runs the
  command there (bwrap only; `:none` runs it in `dir`).
  """
  def wrap(argv, writable, readable \\ [], mount \\ nil) do
    case CodeMySpecPreview.Config.get(:sandbox) do
      :none ->
        argv

      {:bwrap, opts} ->
        opts =
          opts |> Keyword.update(:ro, readable, &(&1 ++ readable)) |> Keyword.put(:mount, mount)

        bwrap(argv, writable, opts)
    end
  end

  @doc "Whether `wrap/4` honours a mount: false without a sandbox."
  def mounts?, do: CodeMySpecPreview.Config.get(:sandbox) != :none

  @doc false
  def bwrap(argv, writable, opts) do
    ro = @system_ro ++ Keyword.get(opts, :ro, [])

    mount =
      case opts[:mount] do
        {dir, at} -> ["--bind", dir, at, "--chdir", at]
        nil -> []
      end

    ["bwrap", "--die-with-parent", "--unshare-all", "--share-net", "--new-session"] ++
      Enum.flat_map(ro, &["--ro-bind-try", &1, &1]) ++
      ["--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp"] ++
      Enum.flat_map(writable, &["--bind", &1, &1]) ++
      mount ++
      ["--" | argv]
  end
end
