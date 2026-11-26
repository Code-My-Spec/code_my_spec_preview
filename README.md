# CodeMySpecPreview

Builds and serves previews of CodeMySpec apps. A preview runs the app's
`local/` LiveViews in the visitor's browser (LocalLiveView on Popcorn, with
Ecto on PGlite from [llv_pglite](https://github.com/Code-My-Spec/llv_pglite)),
so one server can host every app without running any of them.

- `POST /api/apps/:slug/builds` (bearer shared secret) clones the app's repo,
  compiles it, cooks the browser bundle and publishes it as a release. It
  returns the preview URL and warnings, or the compiler output.
- Every request on `<slug>.<domain>` is served from that app's current
  release by `CodeMySpecPreviewWeb.PreviewPlug`, cross-origin isolated, and
  reloads when a new build lands.

See `CodeMySpecPreview.Config` for settings. In dev, previews are at
`http://<slug>.localhost:4100` and builds may copy a local path:

    curl -X POST localhost:4100/api/apps/demo/builds \
      -H 'authorization: Bearer dev-preview-secret' \
      -H 'content-type: application/json' -d '{"path": "/path/to/app"}'


To start your Phoenix server:

* Run `mix setup` to install and setup dependencies
* Start Phoenix endpoint with `mix phx.server` or inside IEx with `iex -S mix phx.server`

Now you can visit [`localhost:4000`](http://localhost:4000) from your browser.

Ready to run in production? Please [check our deployment guides](https://phoenix.hexdocs.pm/deployment.html).

## Learn more

* Official website: https://www.phoenixframework.org/
* Guides: https://phoenix.hexdocs.pm/overview.html
* Docs: https://phoenix.hexdocs.pm
* Forum: https://elixirforum.com/c/phoenix-forum
* Source: https://github.com/phoenixframework/phoenix

## License

Apache-2.0.
