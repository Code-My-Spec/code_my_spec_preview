# Slugs restart at 1 each run, so a checkout left by an earlier run would be
# taken for this run's app.
File.rm_rf!(CodeMySpecPreview.Config.get(:work_dir))

ExUnit.start()
