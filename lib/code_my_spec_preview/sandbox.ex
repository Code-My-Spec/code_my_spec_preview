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

  @doc "Returns the argv to run: `argv` itself, or `argv` inside bwrap."
  def wrap(argv, writable, readable \\ []) do
    case CodeMySpecPreview.Config.get(:sandbox) do
      :none ->
        argv

      {:bwrap, opts} ->
        bwrap(argv, writable, Keyword.update(opts, :ro, readable, &(&1 ++ readable)))
    end
  end

  @doc false
  def bwrap(argv, writable, opts) do
    ro = @system_ro ++ Keyword.get(opts, :ro, [])

    ["bwrap", "--die-with-parent", "--unshare-all", "--share-net", "--new-session"] ++
      Enum.flat_map(ro, &["--ro-bind-try", &1, &1]) ++
      ["--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp"] ++
      Enum.flat_map(writable, &["--bind", &1, &1]) ++
      ["--" | argv]
  end
end
