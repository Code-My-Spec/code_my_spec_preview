#!/bin/sh
# Stands in for `mix cms.new PATH --app APP --module MODULE ...` in tests:
# writes a tiny app whose mix.exs fails, so the build after it stops fast.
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
mkdir -p "$path/lib" "$path/.github/workflows" "$path/.git"
echo 'raise "fake app"' > "$path/mix.exs"
echo "generated" > "$path/lib/$app.ex"
echo "generator ci" > "$path/.github/workflows/ci.yml"
echo "not a repo" > "$path/.git/marker"
