// Served by the preview server into every preview page: after a successful
// build, swaps it into the running app or reloads the page, and shows the
// "Built with CodeMySpec" badge.
(() => {
  const meta = document.querySelector("meta[name='preview-release']")
  let shown = meta ? meta.content : null
  const events = new EventSource("/__preview/events")

  // On (re)connect the server says which release is current. If a build
  // finished while we were disconnected, it isn't the one on screen.
  events.addEventListener("hello", e => {
    if (e.data && shown !== null && e.data !== shown) location.reload()
  })

  // A build that changed only the app's own code comes with its bundle
  // (`app`): swap it into the running app (phoenix_browser's __host.js),
  // keeping its state. Anything else, or a failed swap, reloads the page.
  // Swaps run one after another, never overlapping.
  let swapping = Promise.resolve()
  events.addEventListener("built", e => {
    let built
    try { built = JSON.parse(e.data) } catch { return location.reload() }
    swapping = swapping.then(async () => {
      if (!built.app || !window.phoenixBrowser?.hotReload) return location.reload()
      try {
        const reply = await window.phoenixBrowser.hotReload({ app: built.app })
        shown = built.id
        console.info("[preview] hot reload", reply)
      } catch (error) {
        console.warn("[preview] hot reload failed, reloading", error)
        location.reload()
      }
    })
  })

  const badge = () => {
    const a = document.createElement("a")
    a.id = "cms-preview-badge"
    a.href = "https://codemyspec.com"
    a.target = "_blank"
    a.rel = "noopener"
    a.textContent = "Built with CodeMySpec"
    a.style.cssText = [
      "position:fixed", "right:12px", "bottom:12px", "z-index:2147483647",
      "padding:6px 10px", "border-radius:999px", "font:500 12px/1 system-ui,sans-serif",
      "background:#18181b", "color:#fafafa", "text-decoration:none",
      "box-shadow:0 2px 8px rgba(0,0,0,.2)", "opacity:.85", "transition:opacity .15s",
    ].join(";")
    a.onmouseenter = () => (a.style.opacity = "1")
    a.onmouseleave = () => (a.style.opacity = ".85")
    document.body.appendChild(a)
  }
  document.readyState === "loading" ? document.addEventListener("DOMContentLoaded", badge) : badge()
})()
