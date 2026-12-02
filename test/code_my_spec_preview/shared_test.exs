defmodule CodeMySpecPreview.SharedTest do
  use ExUnit.Case, async: true

  alias CodeMySpecPreview.{Shared, Store}

  @moduletag :tmp_dir

  test "rewrite!/1 points references to big files at their shared URLs", %{tmp_dir: dist} do
    popcorn = Path.join(dist, "__popcorn")
    File.mkdir_p!(Path.join(popcorn, "otp/lib"))
    File.write!(Path.join(popcorn, "beam.wasm"), "wasm")
    File.write!(Path.join(popcorn, "beam.wasm.br"), "wasm br")
    File.write!(Path.join(popcorn, "otp/lib/stdlib.abc.tar"), "tar")

    File.write!(
      Path.join(popcorn, "beam.emu.mjs"),
      ~s[a=(new URL("beam.wasm",import.meta.url)).href;b=new URL("./other.js",import.meta.url)]
    )

    File.write!(Path.join(popcorn, "beam.emu.mjs.br"), "stale")

    File.write!(
      Path.join(popcorn, "otp/manifest.json"),
      Jason.encode!(%{
        "entrypoint" => "x",
        "bundles" => %{"stdlib" => %{"tar" => "lib/stdlib.abc.tar"}}
      })
    )

    assert Shared.rewrite!(dist) == :ok

    base = "http://localhost:4100/__shared/"
    wasm = Store.put_file!(Path.join(popcorn, "beam.wasm"))
    tar = Store.put_file!(Path.join(popcorn, "otp/lib/stdlib.abc.tar"))

    js = File.read!(Path.join(popcorn, "beam.emu.mjs"))
    assert js =~ ~s[(new URL("#{base}#{wasm}/beam.wasm")).href]
    assert js =~ ~s[new URL("./other.js",import.meta.url)]
    refute File.exists?(Path.join(popcorn, "beam.emu.mjs.br"))
    assert :zlib.gunzip(File.read!(Path.join(popcorn, "beam.emu.mjs.gz"))) == js

    manifest = Jason.decode!(File.read!(Path.join(popcorn, "otp/manifest.json")))
    assert manifest["bundles"]["stdlib"]["tar"] == "#{base}#{tar}/stdlib.abc.tar"
    assert manifest["entrypoint"] == "x"

    assert File.read!(Store.object_path(wasm) <> ".br") == "wasm br"
  end
end
