defmodule PhoenixBrowser.Sync.Seal do
  @moduledoc """
  Encrypts changes before they go to the hosted log and decrypts what comes
  back, in the browser, with the space's keys (which the platform hands to a
  browser that may use the space).

  The work is the browser's own Web Crypto: one call per batch.
  """
  @compile {:no_warn_undefined, Popcorn.JS}

  @helpers """
  const bytes = (b64) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0))
  const b64 = (buffer) => { let s = ""; for (const b of new Uint8Array(buffer)) s += String.fromCharCode(b); return btoa(s) }
  const text = new TextEncoder()
  const importKey = (raw, use) => crypto.subtle.importKey("raw", bytes(raw), "AES-GCM", false, [use])
  """

  @seal """
  async ({entries, key, version}) => {
    #{@helpers}
    const k = await importKey(key, "encrypt")
    const out = []
    for (const e of JSON.parse(entries)) {
      const iv = crypto.getRandomValues(new Uint8Array(12))
      const plain = text.encode(JSON.stringify({name: e.name, args: e.args}))
      const ct = await crypto.subtle.encrypt({name: "AES-GCM", iv, additionalData: text.encode(e.hlc)}, k, plain)
      out.push({hlc: e.hlc, origin: e.origin, name: "enc", args: {v: version, iv: b64(iv), ct: b64(ct)}})
    }
    return JSON.stringify(out)
  }
  """

  @open """
  async ({entries, keys}) => {
    #{@helpers}
    const raw = JSON.parse(keys), imported = {}, out = []
    for (const e of JSON.parse(entries)) {
      if (e.name !== "enc") { out.push(e); continue }
      const v = String(e.args.v)
      if (!raw[v]) return "key"
      imported[v] ||= await importKey(raw[v], "decrypt")
      const plain = await crypto.subtle.decrypt({name: "AES-GCM", iv: bytes(e.args.iv), additionalData: text.encode(e.hlc)}, imported[v], bytes(e.args.ct))
      const {name, args} = JSON.parse(new TextDecoder().decode(plain))
      out.push({hlc: e.hlc, origin: e.origin, name, args})
    }
    return JSON.stringify(out)
  }
  """

  @doc "Seals wire entries with the current key of `keys`. `{:ok, entries} | :error`"
  def seal([], _keys), do: {:ok, []}

  def seal(entries, %{"current" => version, "keys" => keys}) do
    args = %{
      entries: JSON.encode!(entries),
      key: Map.fetch!(keys, Integer.to_string(version)),
      version: version
    }

    with {:ok, json} when is_binary(json) <- Popcorn.JS.run(@seal, args, timeout: 20_000),
         {:ok, sealed} <- JSON.decode(json) do
      {:ok, sealed}
    else
      _ -> :error
    end
  end

  def seal(_entries, _no_keys), do: :error

  @doc """
  Opens the sealed entries among `entries`. `{:ok, entries}`, `{:error, :key}`
  when one needs a key version `keys` doesn't have, or `:error`.
  """
  def open(entries, keys) when is_list(entries) do
    if Enum.any?(entries, &(is_map(&1) and &1["name"] == "enc")) do
      with %{"keys" => raw} <- keys,
           {:ok, json} when is_binary(json) and json != "key" <-
             Popcorn.JS.run(@open, %{entries: JSON.encode!(entries), keys: JSON.encode!(raw)},
               timeout: 20_000
             ),
           {:ok, opened} <- JSON.decode(json) do
        {:ok, opened}
      else
        {:ok, "key"} -> {:error, :key}
        nil -> {:error, :key}
        _ -> :error
      end
    else
      {:ok, entries}
    end
  end

  def open(_entries, _keys), do: :error
end
