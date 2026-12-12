#!/bin/sh
# Stands in for `mix cms.new PATH --app APP --module MODULE ...` in tests:
# writes a tiny app whose mix.exs fails (after the builder adds
# phoenix_browser to its deps), so the build after it stops fast.
path=$1
app=$3
if [ "$app" = "slow" ]; then
  # Stands still so a test can delete the app mid-build; exec keeps the pid.
  echo $$ > "$path.pid"
  exec sleep 60
fi
if [ "$app" = "broken" ]; then
  echo "** (Mix) generator failed for $app"
  exit 1
fi
if [ "$app" = "racy" ]; then
  # The project's agent pushes to main while the app is generated.
  url=$(git -C ../src remote get-url origin)
  git clone -q "$url" "$path.agent" && cd "$path.agent" &&
    echo "agent readme" > README.md && git add README.md &&
    git -c user.name=Agent -c user.email=agent@example.com -c commit.gpgsign=false commit -q -m "Agent README" &&
    git push -q origin HEAD:main && cd - >/dev/null && rm -rf "$path.agent"
fi
mkdir -p "$path/lib" "$path/.github/workflows" "$path/.git"
cat > "$path/mix.exs" <<'EOF'
defmodule Fake.MixProject do
  use Mix.Project
  def project, do: raise("fake app")
  defp deps do
    []
  end
end
EOF
# The Ash generator's stand-in runs with FAKE_STACK=ash.
echo "generated${FAKE_STACK:+ $FAKE_STACK}" > "$path/lib/$app.ex"
echo "generator readme" > "$path/README.md"
echo "generator ci" > "$path/.github/workflows/ci.yml"
echo "not a repo" > "$path/.git/marker"
