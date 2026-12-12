# This file is based on these images:
#
#   - https://hub.docker.com/r/hexpm/elixir/tags - for the builder image
#     E.g.: docker.io/hexpm/elixir:1.20.5-erlang-29.1.2-debian-trixie-20261123-slim
#   - https://hub.docker.com/_/debian/tags?name=trixie-20261123-slim - for the runner image
#     E.g.: docker.io/debian:trixie-20261123-slim
#
# Find builder and runner images on Docker Hub or on Hex's Build Server (Bob).
# We recommend using Bob's Web UI to find recent tags:
#
#   - https://bob.hex.pm/docker?repo=hexpm/elixir&os=debian&sort=elixir_version,erlang_version,os_version
#
# We suggest using the same Debian version for both the builder and runner images.
#
# We suggest Debian/Ubuntu instead of Alpine to avoid production compatibility issues
# (such as DNS resolution failures, and dynamically linked NIFs/precompiled binaries).
#
# For finding packages in Debian, search on https://packages.debian.org/.

ARG ELIXIR_VERSION=1.20.5
ARG OTP_VERSION=29.1.2
ARG DEBIAN_VERSION=trixie-20261123-slim

ARG BUILDER_IMAGE="docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
# The runner builds customer apps, so it needs Elixir too: same image.
ARG RUNNER_IMAGE="${BUILDER_IMAGE}"

FROM ${BUILDER_IMAGE} AS builder

# install build dependencies
RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential git \
  && rm -rf /var/lib/apt/lists/*

# prepare build dir
WORKDIR /app

# install hex + rebar
RUN mix local.hex --force \
  && mix local.rebar --force

# The generator behind POST /generate (`mix cms.new`). It goes outside
# /data, which is a volume; Config's
# :generator points the sandboxed build's MIX_ARCHIVES here. Pass a commit
# as CMS_NEW_REF to pin it (a branch is cached by Docker until --no-cache).
ARG CMS_NEW_REF=main
RUN MIX_ARCHIVES=/opt/cms_new/archives \
  mix archive.install github Code-My-Spec/cms_new ref ${CMS_NEW_REF} --force

# The Ash generator (`mix cms_ash.new`, a request with "stack": "ash"), beside
# cms_new. Its repo is private: build with a token that can read it as the
# BuildKit secret `github_token` (`--secret id=github_token,env=GITHUB_TOKEN`).
# The token is given to git through the environment of this one command, so
# no layer keeps it. Without the secret the image builds without it, and an
# Ash generate fails at step "generate".
ARG CMS_ASH_NEW_REF=main
RUN --mount=type=secret,id=github_token \
  if [ -s /run/secrets/github_token ]; then \
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.https://x-access-token:$(cat /run/secrets/github_token)@github.com/.insteadOf" \
    GIT_CONFIG_VALUE_0="https://github.com/" \
    MIX_ARCHIVES=/opt/cms_new/archives \
    mix archive.install github Code-My-Spec/cms_ash_new ref ${CMS_ASH_NEW_REF} --force; \
  else \
    echo "no github_token secret: cms_ash_new is not installed"; \
  fi

# set build ENV
ENV MIX_ENV="prod"

# install mix dependencies
COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config

# copy compile-time config files before we compile dependencies
# to ensure any relevant config change will trigger the dependencies
# to be re-compiled.
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

COPY priv priv

COPY lib lib

# Compile the release
RUN mix compile

# Changes to config/runtime.exs don't require recompiling the code
COPY config/runtime.exs config/

COPY rel rel
RUN mix release

# The final image runs the release and the builds it starts, so besides the
# release it has what a customer build needs: Elixir (from the base image),
# git, a C toolchain for NIFs, rsync, and bubblewrap for the sandbox.
FROM ${RUNNER_IMAGE} AS final

RUN apt-get update \
  && apt-get install -y --no-install-recommends \
    build-essential git rsync bubblewrap ca-certificates locales tini \
  && rm -rf /var/lib/apt/lists/*

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
  && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

# Checkouts, build caches and the release store. Mount a volume here: an
# app's first build compiles every dep, so losing /data makes every app cold.
# Hex and rebar for the builds, read-only to them (the sandbox mounts /usr
# read-only), so one app's build can't change what the next one runs. Each
# build's HOME is its own, under the work dir.
RUN MIX_HOME=/usr/local/lib/mix mix local.hex --force \
  && MIX_HOME=/usr/local/lib/mix mix local.rebar --force

RUN useradd --create-home --uid 1000 preview \
  && mkdir -p /data/work /data/store \
  && chown -R preview /data
VOLUME /data

WORKDIR "/app"
ENV MIX_ENV="prod"
COPY --from=builder --chown=preview:root /app/_build/${MIX_ENV}/rel/code_my_spec_preview ./
COPY --from=builder /opt/cms_new /opt/cms_new
# phoenix_browser, which every build adds to the app as a path dep.
COPY phoenix_browser /opt/phoenix_browser

USER preview

# Builds start child processes; tini reaps them.
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/app/bin/server"]
