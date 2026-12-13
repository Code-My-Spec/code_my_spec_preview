#!/bin/sh
# Stands in for `mix deps.get` when a generated app is locked before its push.
echo "locked" > mix.lock
