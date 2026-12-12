# CodeMySpecPreview

Builds and serves previews of CodeMySpec apps. A preview runs the whole app,
a regular Phoenix app, in the visitor's browser: `phoenix_browser` builds it
for the BEAM on Popcorn (WebAssembly), answers its requests through a Service
Worker and puts its Ecto repos on PGlite saved to IndexedDB. One server hosts
every app without running any of them.

- `POST /api/apps/:slug/builds` (bearer shared secret) checks out the app's
  repo, adds `phoenix_browser` to its deps (in the checkout only), runs
  `MIX_ENV=prod mix phoenix_browser.build` and publishes the output as a
  release.
  It returns the preview URL and warnings, or the failing step and its
  compiler output.
- `POST /api/apps/:slug/generate` (same secret) is called once when a project
  is created, with `{"app", "module", "repo_url", "token"}` (the token can
  write the repo) and optionally `"stack"`, `"phoenix"` (the default) or
  `"ash"`. If the repo's `main` has no `mix.exs`, it runs `mix cms.new` (for
  Ash, `mix cms_ash.new`) in the sandbox, commits the app onto `main` as `CodeMySpec
  <bot@codemyspec.com>` and pushes it; then it builds as above. The answer is
  the build's, plus `"generated": true|false`; a failure's `step` may also be
  `generate` or `push`. The token is sent as a header, never stored.
- `DELETE /api/apps/:slug` (same secret) stops the app's builds and removes
  its checkout and releases. It answers 204, also for an unknown app.
- Every request on `<slug>.<domain>` is served from that app's current
  release by `CodeMySpecPreviewWeb.PreviewPlug`, cross-origin isolated: a
  file if the release has it, else the host page that boots the app. The
  page reloads when a new build lands.

Builds per app run one at a time, and requests that arrive during a build
share the next one. Each app keeps its checkout, `deps` and `_build`, so only
its first build compiles everything (about a minute); after that a change
rebuilds in about 10s.

## Development

    mix setup
    mix phx.server

Builds use `phoenix_browser/` from this repo (`PREVIEW_PHOENIX_BROWSER`
overrides it). Previews are at
`http://<slug>.localhost:4100` (`PORT` changes the port), and builds may copy
a local directory:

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
| `PREVIEW_GENERATOR_ARCHIVES` | Mix archives dir holding `cms_new` and `cms_ash_new`; the image installs them at `/opt/cms_new/archives` (`cms_ash_new` only when built with the `github_token` secret, see the `Dockerfile`) |
| `PREVIEW_SYNC_URL` | the sync platform; with it each app's data syncs between a person's devices (unset: it stays in the browser) |
| `PREVIEW_SYNC_URLS` | comma-separated platforms a build request may name with `"sync_url"`, so one server builds for development and production |
| `PREVIEW_PHOENIX_BROWSER` | the `phoenix_browser` dir builds add as a dep; the image copies this repo's to `/opt/phoenix_browser` |

Every build command runs from an empty environment and, with `bwrap`, in a
bubblewrap sandbox that sees only the system, its own checkout and its home
directory. Inside Docker that needs both:

- on the host: `sysctl kernel.apparmor_restrict_unprivileged_userns=0`
  (Ubuntu 24.04 sets it to 1);
- on the container: `--security-opt seccomp=unconfined
  --security-opt apparmor=unconfined --security-opt systempaths=unconfined`.

The full run line (keep every flag when replacing the container):

```sh
docker run -d --name cms-preview --restart unless-stopped \
  -p 127.0.0.1:4000:4000 -v cms-preview-data:/data \
  --security-opt seccomp=unconfined \
  --security-opt apparmor=unconfined \
  --security-opt systempaths=unconfined \
  --env-file preview.env \
  cms-preview:latest
```

`systempaths=unconfined` doesn't show under `SecurityOpt` in `docker inspect`
(it empties `MaskedPaths` instead), so a run line rebuilt from inspect output
tends to drop it. Then every build fails at checkout. Check the sandbox
after a swap; this must print `ok`:

```sh
docker exec -u preview cms-preview \
  bwrap --unshare-all --ro-bind / / --proc /proc --dev /dev true && echo ok
```

The server runs as uid 1000 with no added capabilities. The sandbox sets no
memory or CPU limits.

## License

Apache-2.0.
