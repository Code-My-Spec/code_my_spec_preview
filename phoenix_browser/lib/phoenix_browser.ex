defmodule PhoenixBrowser do
  @moduledoc """
  Runs a regular Phoenix app in the browser, with no server: the BEAM in
  WebAssembly (Popcorn), requests answered through a Service Worker, and the
  app's Ecto repos on PGlite saved to IndexedDB. Build with
  `mix phoenix_browser.build`.

  The app and endpoint are found at build time (`PhoenixBrowser.Target`);
  `config :phoenix_browser, otp_app: ..., endpoint: ...` overrides them.
  """

  @target PhoenixBrowser.Target

  def otp_app, do: Application.get_env(:phoenix_browser, :otp_app) || apply(@target, :otp_app, [])
  def endpoint, do: Application.get_env(:phoenix_browser, :endpoint) || apply(@target, :endpoint, [])
end
