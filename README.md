# CodeMySpecPreview

Builds and serves previews of CodeMySpec apps. A preview runs the app's
`local/` LiveViews in the visitor's browser (LocalLiveView on Popcorn, with
Ecto on PGlite from [llv_pglite](https://github.com/Code-My-Spec/llv_pglite)),
so one server can host every app without running any of them.

- `POST /api/apps/:slug/builds` (bearer shared secret) checks out the app's
  repo, compiles it, cooks the browser bundle and publishes it as a release.
  It returns the preview URL and warnings, or the failing step and its
  compiler output.
- `POST /api/apps/:slug/generate` (same secret) is called once when a project
  is created, with `{"app", "module", "repo_url", "token"}` (the token can
  write the repo). If the repo's `main` has no `mix.exs`, it runs `mix cms.new`
  in the sandbox, commits the app onto `main` as `CodeMySpec
  <bot@codemyspec.com>` and pushes it; then it builds as above. The answer is
  the build's, plus `"generated": true|false`; a failure's `step` may also be
  `generate` or `push`. The token is sent as a header, never stored.
- `DELETE /api/apps/:slug` (same secret) stops the app's builds and removes
  its checkout and releases. It answers 204, also for an unknown app.
- Every request on `<slug>.<domain>` is served from that app's current
  release by `CodeMySpecPreviewWeb.PreviewPlug`, cross-origin isolated, and
  the page reloads when a new build lands.

Builds per app run one at a time, and requests that arrive during a build
share the next one. Each app keeps its checkout, `deps` and `_build`, so only
its first build compiles everything (about 100s); after that a change
rebuilds in about 2s on Linux.

## Development

    mix setup
    mix phx.server

Previews are at `http://<slug>.localhost:4100`, and builds may copy a local
directory:

    curl -X POST localhost:4100/api/apps/demo/builds \
      -H 'authorization: Bearer dev-preview-secret' \
      -H 'content-type: application/json' -d '{"path": "/path/to/app"}'

Settings are documented in `CodeMySpecPreview.Config`.

## Production

The `Dockerfile` image runs the release and the builds it starts. It reads:

| Variable | |
|---|---|
| `SECRET_KEY_BASE`, `PHX_HOST` | as for any Phoenix release |
| `PREVIEW_API_SECRET` | the build API's bearer secret (required) |
| `PREVIEW_DOMAIN`, `PREVIEW_PUBLIC_URL` | previews at `<slug>.<domain>`; the URL has `{slug}` in it |
| `PREVIEW_WORK_DIR`, `PREVIEW_STORE_DIR` | default `/data/work`, `/data/store`; mount a volume at `/data` |
| `PREVIEW_SANDBOX` | `bwrap` (default) or `none` |
| `PREVIEW_GENERATOR_ARCHIVES` | Mix archives dir holding `cms_new`; the image installs it at `/opt/cms_new/archives` |

Every build command runs from an empty environment and, with `bwrap`, in a
bubblewrap sandbox that sees only the system, its own checkout and its home
directory. Inside Docker that needs both:

- on the host: `sysctl kernel.apparmor_restrict_unprivileged_userns=0`
  (Ubuntu 24.04 sets it to 1);
- on the container: `--security-opt seccomp=unconfined
  --security-opt apparmor=unconfined --security-opt systempaths=unconfined`.

The server runs as uid 1000 with no added capabilities. The sandbox sets no
memory or CPU limits.

## License

Apache-2.0.
