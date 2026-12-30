// We import the CSS which is extracted to its own file by esbuild.
// Remove this line if you add a your own CSS build pipeline (e.g postcss).
//
// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "./vendor/some-package.js"
//
// Alternatively, you can `npm install some-package` and import
// them using a path starting with the package name:
//
//     import "some-package"
//

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import topbar from "../vendor/topbar"

let csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")

// Infinite-scroll sentinel: observes the feed footer and asks the server
// for the next page. Pushes via onReply so a disconnect during the push
// cannot surface as an unhandled rejection.
let InfiniteScroll = {
  mounted() {
    this.observer = new IntersectionObserver(
      (entries) => {
        if (entries.some((e) => e.isIntersecting)) {
          try {
            this.pushEvent("load-more", {}, () => {})
          } catch (_) {}
        }
      },
      {rootMargin: "600px"}
    )
    this.observer.observe(this.el)
  },
  destroyed() {
    if (this.observer) this.observer.disconnect()
  }
}

// The rail's back and forward controls walk the browser's own history rather
// than a list the app keeps, so they agree with the swipe and the keyboard.
// LiveView records where each entry sits in that stack (history.state.position)
// and announces every move with phx:navigate; history.length cannot say
// whether there is a page behind the reader or ahead, because it never shrinks.
const historyStack = (() => {
  const KEY = "highwire.history.deepest"

  const position = () => {
    const state = window.history.state
    return (state && state.position) || 0
  }

  const remember = () => {
    try {
      window.sessionStorage.setItem(KEY, String(deepest))
    } catch (_) {}
  }

  const recall = () => {
    try {
      return Number(window.sessionStorage.getItem(KEY)) || 0
    } catch (_) {
      return 0
    }
  }

  // Where this tab had got to before and where it is now: a reload keeps the
  // entry it was on, and the pages around it, so the deeper of the two is how
  // far the reader has been.
  let deepest = Math.max(recall(), position())

  return {
    position,
    deepest: () => deepest,
    // A push is the only move that throws away what was ahead, so it is the
    // only one that can bring the deep point back to where the reader is.
    pushed() {
      deepest = position()
      remember()
    },
    // Any other landing — a step back, a step forward, a first read — is
    // somewhere the reader has already been.
    landed() {
      deepest = Math.max(deepest, position())
      remember()
    },
    back: () => window.history.back(),
    forward: () => window.history.forward()
  }
})()

// The controls are painted from the history: back goes quiet on the first page
// of the tab, forward goes quiet at the far end of what the reader has seen.
const refreshHistoryNav = () => {
  const nav = document.querySelector("#rail-history")
  if (!nav) return

  const back = nav.querySelector("[data-history='back']")
  const forward = nav.querySelector("[data-history='forward']")
  if (!back || !forward) return

  const at = historyStack.position()
  back.disabled = at <= 0
  forward.disabled = at >= historyStack.deepest()
}

// One pair of listeners for the document, rather than one per rail: a live
// redirect replaces the rail, and the hook that owns the new one mounts after
// the push it would have to hear about, so a listener living inside the hook
// would miss the very navigation that moved the reader.
window.addEventListener("phx:navigate", (e) => {
  if (e.detail.pop) {
    historyStack.landed()
  } else {
    historyStack.pushed()
  }

  refreshHistoryNav()
})

window.addEventListener("popstate", () => {
  historyStack.landed()
  refreshHistoryNav()
})

// The desktop menu's Timeline, Network, Settings and Profile items name a
// page instead of loading it: the webview hands over the path and LiveView's
// own redirect swaps the page in place, so the rail, the history and what
// the pages hold above them stay put. Dashboard is a fresh document — it
// runs in its own live session.
const listenForMenu = () => {
  if (!window.__TAURI__) return

  window.__TAURI__.event
    .listen("app://navigate", ({payload: path}) => {
      if (typeof path !== "string") return
      liveSocket.historyRedirect(new CustomEvent("menu:navigate"), path, "push", null)
    })
    .catch(() => {})
}

// The two controls themselves: the rail re-renders under them as pages come
// and go, so they are found again on every mount and every patch.
let HistoryNav = {
  mounted() {
    this.back = this.el.querySelector("[data-history='back']")
    this.forward = this.el.querySelector("[data-history='forward']")

    this.onBack = () => historyStack.back()
    this.onForward = () => historyStack.forward()

    this.back.addEventListener("click", this.onBack)
    this.forward.addEventListener("click", this.onForward)

    refreshHistoryNav()
  },
  updated() {
    refreshHistoryNav()
  },
  destroyed() {
    this.back.removeEventListener("click", this.onBack)
    this.forward.removeEventListener("click", this.onForward)
  }
}

// The move list follows the board: whatever ply is showing is kept in view, so
// a game long enough to overflow is followed rather than hunted for.
let FollowMoves = {
  mounted() {
    this.reveal()
  },
  updated() {
    this.reveal()
  },
  reveal() {
    const active = this.el.querySelector("[data-active='true']")
    if (active) active.scrollIntoView({block: "nearest"})
  }
}

// Reading a game back is a keyboard walk: the transport buttons are the same
// seek, so the keys push the event they click. Keys are left alone while a
// field has focus — the scrubber under the board is a range input, and the
// browser moves it itself.
let ReplayKeys = {
  mounted() {
    this.onKey = event => {
      if (event.defaultPrevented || event.metaKey || event.ctrlKey || event.altKey) return

      const el = event.target
      if (el instanceof HTMLElement && (el.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName))) {
        return
      }

      const to = {ArrowLeft: "prev", ArrowRight: "next", Home: "first", End: "live"}[event.key]
      if (!to) return

      event.preventDefault()
      this.pushEvent("replay", {to: to})
    }

    window.addEventListener("keydown", this.onKey)
  },
  destroyed() {
    window.removeEventListener("keydown", this.onKey)
  }
}

// Client-side preferences (Patchwork's settings page, packaged for the
// browser). Every pref is one localStorage key applied to the document —
// data-* attributes or inline styles on <html> — and the root-layout
// script re-applies the stored values before first paint. Buttons carry
// data-pref-key + data-pref-value; checkboxes carry data-pref-key +
// data-pref-on/off. aria-pressed / checked are the source of truth for
// the active choice, so state survives LiveView patches.
const PREF_DEFAULTS = {theme: "dark", participating: "off", spellcheck: "on"}

function storedPref(key) {
  try {
    const v = localStorage.getItem(key)
    if (v !== null) return v
  } catch (_) {}
  return Object.prototype.hasOwnProperty.call(PREF_DEFAULTS, key) ? PREF_DEFAULTS[key] : ""
}

// Resolves a stored mode ("system" | "light" | "dark") to the concrete
// data-theme value <html> should carry.
function resolveTheme(mode) {
  if (mode === "system") {
    return window.matchMedia("(prefers-color-scheme: light)").matches ? "light" : "dark"
  }
  return mode
}

// The missing-blob placeholder is an SVG served as an <img>: it cannot read
// the page theme, so a cookie carries it to the server. Blob images are
// re-requested on a change so placeholders repaint in the new theme; real
// blobs are cached immutably and cost no network.
function setThemeCookie(theme) {
  try {
    document.cookie = "theme=" + theme + "; path=/; max-age=31536000; SameSite=Lax"
  } catch (_) {}
}

function reloadBlobImages() {
  document.querySelectorAll('img[src*="/blob/"]').forEach((img) => {
    const src = img.getAttribute("src")
    if (src) img.src = src
  })
}

// The page paints itself, but the native window frame belongs to the OS
// unless the window is told otherwise. Follow the stored theme there too:
// the appearance paints the frame, and the window background is what the
// macOS title bar tints from, so both take the theme's app surface.
function syncWindowTheme(theme) {
  if (!window.__TAURI__) return
  const win = window.__TAURI__.window.getCurrentWindow()
  const light = theme === "light"
  win.setTheme(light ? "light" : "dark").catch(() => {})
  win.setBackgroundColor(light ? "#f4f4f5" : "#0e1013").catch(() => {})
}

function applyPref(key, value) {
  const root = document.documentElement
  switch (key) {
    case "theme": {
      const theme = resolveTheme(value)
      root.dataset.theme = theme
      setThemeCookie(theme)
      reloadBlobImages()
      syncWindowTheme(theme)
      break
    }
    case "font-size":
      root.style.fontSize = value
      break
    case "font-family":
      root.style.fontFamily = value
      break
    case "participating":
      root.dataset.participating = value === "on" ? "on" : "off"
      break
    case "spellcheck":
      root.dataset.spellcheck = value === "off" ? "off" : "on"
      applySpellcheck()
      break
  }
}

// Spellchecking is an element attribute, not a style: stamp every
// editable element from the stored pref (the composer inherits it the
// moment it renders; phx:page-loading-stop catches navigations).
function applySpellcheck() {
  const on = storedPref("spellcheck") !== "off"
  document.querySelectorAll("textarea, [contenteditable]").forEach((el) => {
    el.spellcheck = on
  })
}

function syncPrefButtons() {
  document.querySelectorAll("[data-pref-key]").forEach((el) => {
    const stored = storedPref(el.dataset.prefKey)
    if (el.type === "checkbox") {
      el.checked = stored === (el.dataset.prefOn || "on")
    } else {
      el.setAttribute("aria-pressed", String(stored === (el.dataset.prefValue || "")))
    }
  })
}

// "System" mode follows the OS while the app is open, not just at load:
// re-apply data-theme (and the Settings pressed states) when the OS flips.
try {
  window.matchMedia("(prefers-color-scheme: light)").addEventListener("change", () => {
    if (storedPref("theme") !== "system") return
    applyPref("theme", "system")
    syncPrefButtons()
  })
} catch (_) {}

// Settings page preference controls. Entirely client-side: values are
// persisted to localStorage and applied to <html> the moment a control
// changes (the root-layout script re-applies them before first paint).
let Prefs = {
  mounted() {
    this.onClick = (e) => {
      const btn = e.target.closest("[data-pref-key][data-pref-value]")
      if (!btn || !this.el.contains(btn)) return
      const key = btn.dataset.prefKey
      try {
        localStorage.setItem(key, btn.dataset.prefValue)
      } catch (_) {}
      applyPref(key, btn.dataset.prefValue)
      syncPrefButtons()
    }
    this.onChange = (e) => {
      const box = e.target.closest("input[type=checkbox][data-pref-key]")
      if (!box || !this.el.contains(box)) return
      const key = box.dataset.prefKey
      const value = box.checked ? (box.dataset.prefOn || "on") : (box.dataset.prefOff || "off")
      try {
        localStorage.setItem(key, value)
      } catch (_) {}
      applyPref(key, value)
      syncPrefButtons()
    }
    this.el.addEventListener("click", this.onClick)
    this.el.addEventListener("change", this.onChange)
    syncPrefButtons()
  },
  destroyed() {
    this.el.removeEventListener("click", this.onClick)
    this.el.removeEventListener("change", this.onChange)
  }
}

applySpellcheck()
syncWindowTheme(document.documentElement.dataset.theme)
document.addEventListener("phx:page-loading-stop", () => applySpellcheck())

// Post rows: clicking anywhere except a link or button opens the post
// viewer (pushEvent, not a link, because markdown bodies contain their
// own links that must keep their behaviour).
let OpenPost = {
  mounted() {
    this.open = () => {
      const key = this.el.dataset.key
      if (!key) return
      try {
        const pushed = this.pushEvent("open-post", {key}, () => {})
        if (pushed && typeof pushed.catch === "function") pushed.catch(() => {})
      } catch (_) {}
    }

    this.onClick = (e) => {
      if (e.target.closest("a, button")) return
      this.open()
    }

    // The row itself is the focusable link. Enter on a nested link or
    // button belongs to that control, not to the row around it.
    this.onKeyDown = (e) => {
      if (e.target !== this.el || e.key !== "Enter") return
      e.preventDefault()
      this.open()
    }

    this.el.addEventListener("click", this.onClick)
    this.el.addEventListener("keydown", this.onKeyDown)
  },
  destroyed() {
    this.el.removeEventListener("click", this.onClick)
    this.el.removeEventListener("keydown", this.onKeyDown)
  }
}

// Downsized markdown images open over the page on click. `.md-body img` is
// capped at 16rem tall and the reading column, so most pictures arrive shrunk;
// one already at its natural size is left alone. Delegated from the document
// in the capture phase: markdown surfaces are everywhere (timeline, thread,
// profile), live navigation rebuilds them, and the capture phase runs before
// the post row's own click-to-open — which must not fire for the same click.
const shrunk = (img) =>
  img.naturalWidth > img.clientWidth + 1 || img.naturalHeight > img.clientHeight + 1

// Only the path carries the blob id: the renderer cache-busts image URLs with
// ?v=<n>, and an author's link to the same blob has no query.
function urlPath(url) {
  try {
    return new URL(url, document.baseURI).pathname
  } catch (_) {
    return url
  }
}

// The cursor is the only hint before the click, and it can only be honest
// once the bytes are in and the layout has settled, so mark the ones that
// are actually being shrunk. A stale mark costs nothing: the click decides
// for itself. Re-measured rather than marked once, because both the set of
// images and the size they get change underneath us: LiveView rebuilds rows
// it has already drawn (an added class does not survive the patch), and
// narrowing the window re-wraps bodies. `load` is in the capture phase
// because it does not bubble — a lazy image arrives with no patch at all.
function markZoomable() {
  document.querySelectorAll(".md-body img").forEach((img) => {
    img.classList.toggle("zoomable", img.complete && shrunk(img))
  })
}

document.addEventListener("load", (e) => {
  const img = e.target
  if (img instanceof HTMLImageElement && img.closest(".md-body") && shrunk(img)) {
    img.classList.add("zoomable")
  }
}, true)

markZoomable()
document.addEventListener("phx:page-loading-stop", markZoomable)
window.addEventListener("phx:update", markZoomable)

let zoomFrame = null
window.addEventListener("resize", () => {
  cancelAnimationFrame(zoomFrame)
  zoomFrame = requestAnimationFrame(markZoomable)
})

let zoomed = null

// Escape closes the picture and nothing else: the app's own Escape (clearing
// search, walking back from a post) stands aside while it is up.
function onZoomKey(e) {
  if (e.key !== "Escape") return
  e.preventDefault()
  closeZoom()
}

function closeZoom() {
  if (!zoomed) return
  const {overlay, opener} = zoomed
  zoomed = null
  document.removeEventListener("keydown", onZoomKey)
  overlay.remove()
  document.body.classList.remove("zoom-open")
  // The image itself is not focusable; a link around it is, and that link
  // is what the viewer stood in for.
  const back = opener.closest("a[href]") || opener
  if (back.isConnected) back.focus({preventScroll: true})
}

function openZoom(img) {
  const overlay = document.createElement("div")
  overlay.id = "image-zoom"
  overlay.tabIndex = -1
  overlay.setAttribute("role", "dialog")
  overlay.setAttribute("aria-modal", "true")

  const full = document.createElement("img")
  full.src = img.currentSrc || img.src
  full.alt = img.alt || ""
  overlay.appendChild(full)

  overlay.addEventListener("click", closeZoom)
  zoomed = {overlay, opener: img}
  document.body.appendChild(overlay)
  document.body.classList.add("zoom-open")
  document.addEventListener("keydown", onZoomKey)
  overlay.focus({preventScroll: true})
}

document.addEventListener("click", (e) => {
  const img = e.target instanceof Element ? e.target.closest(".md-body img") : null
  if (!img || zoomed || !shrunk(img)) return

  // A picture in a post row belongs to the post: the click falls through to
  // the row, which opens the post, rather than opening the picture itself.
  if (img.closest('[phx-hook="OpenPost"]')) return

  // A link around the image is the author's own target — a bigger blob, a
  // page — so the link keeps the click; only a link back to the image itself
  // is taken over, which is what a self-link wants anyway.
  const link = img.closest("a[href]")
  if (link && urlPath(link.href) !== urlPath(img.currentSrc || img.src)) return

  e.preventDefault()
  e.stopPropagation()
  openZoom(img)
}, true)

let TabActivity = {
  mounted() {
    this.active = null
    this.push = (active) => {
      if (this.active === active) return
      this.active = active
      try {
        let pushed = this.pushEvent(active ? "tab-active" : "tab-inactive", {}, () => {})
        if (pushed && typeof pushed.catch === "function") pushed.catch(() => {})
      } catch (_) {}
    }
    this.check = () => this.push(document.visibilityState === "visible" && document.hasFocus())
    document.addEventListener("visibilitychange", this.check)
    window.addEventListener("focus", this.check)
    window.addEventListener("blur", this.check)
    this.check()
  },
  destroyed() {
    document.removeEventListener("visibilitychange", this.check)
    window.removeEventListener("focus", this.check)
    window.removeEventListener("blur", this.check)
  }
}

// A message opened from the feed lands on that message, not the head of
// its thread. The message carries a hook (see PostLive) whose mounted is
// the arrival: the first pass is an instant jump, and the later ones only
// re-adjust — an image above the message takes its space when it finally
// loads, which moves the message out from under the first scroll — and
// they stay quiet once the message is already on screen.
const FOCUS_PASSES = [0, 250, 800, 1600]

// The arrival travels inside the thread's own scroller, never the
// window, and goes no further than the end of the thread. Centering a
// message near the end would otherwise pull the viewport past the
// thread and leave it staring at the composer below it: the landing
// aims at the centered position but stops where the thread's last
// message meets the bottom of the scroller, so what follows the thread
// stays below the fold. The end of the thread is the message carrying
// data-thread-end (the last reply, or the root when there is none).
function landScroll(el, smooth) {
  const scroller = el.closest("section")
  const end = document.querySelector("[data-thread-end]")
  const behavior = smooth ? "smooth" : "auto"

  if (!scroller || !end) {
    el.scrollIntoView({block: "center", behavior})
    return
  }

  const view = scroller.getBoundingClientRect()
  const box = el.getBoundingClientRect()
  const tail = end.getBoundingClientRect()

  const center = scroller.scrollTop + (box.top - view.top) - (view.height - box.height) / 2
  const threadEnd = scroller.scrollTop + (tail.bottom - view.bottom)
  const top = Math.max(0, Math.min(center, threadEnd))

  if (top !== scroller.scrollTop) scroller.scrollTo({top, behavior})
}

// Brings the message identified by `id` into view. Scoped to one hook
// instance so a new message mounting does not restart or steal the
// timers of a message that is already landing.
function landOnMessage(id) {
  const timers = []
  let mark = null

  const clear = () => {
    timers.forEach(clearTimeout)
    timers.length = 0
    if (mark) {
      mark.el.classList.remove("msg-focus")
      mark = null
    }
  }

  const cancelled = {current: false}

  const tryScroll = () => {
    if (cancelled.current) return

    const el = document.getElementById(id)
    if (!el) {
      const replyEl = document.getElementById("msg-reply-" + id.replace(/^msg-/, ""))
      if (replyEl) {
        const box = replyEl.getBoundingClientRect()
        if (box.top < window.innerHeight && box.bottom > 0) {
          landScroll(replyEl, false)
        }
      }
      return
    }

    const box = el.getBoundingClientRect()
    if (box.top < window.innerHeight && box.bottom > 0) {
      landScroll(el, false)
      return
    }

    landScroll(el, true)
  }

  // First pass is immediate; later passes re-try only if the first did
  // not already land the message on screen.
  FOCUS_PASSES.forEach((delay, pass) => {
    timers.push(setTimeout(() => {
      if (cancelled.current) return
      tryScroll()
    }, delay))
  })

  // Once the message is actually on screen, stop retrying and mark it.
  const onceOnScreen = () => {
    const el = document.getElementById(id)
    if (!el) return
    const box = el.getBoundingClientRect()
    if (box.top < window.innerHeight && box.bottom > 0) {
      clear()
      el.classList.add("msg-focus")
      mark = {el, timer: setTimeout(clear, 2600)}
    }
  }

  onceOnScreen()
  timers.push(setTimeout(onceOnScreen, 100))
  timers.push(setTimeout(onceOnScreen, 400))

  return () => {
    cancelled.current = true
    clear()
  }
}

// The one control this page adds of its own: the message named in the
// path, brought into view the moment it is in the document.
const LandOn = {
  mounted() {
    this.land = landOnMessage(this.el.id)
  },
  destroyed() {
    if (this.land) {
      this.land()
      this.land = null
    }
  }
}

// Picking the message a reply answers: the composer sits under the
// thread, so the press brings the box into view and puts the caret in
// it. The picked key rides on the element, so picking a different reply
// runs this again even though the composer stayed mounted.
//
// A target that is already there when the page arrives — an opened reply
// link, or a restored draft's branch — is where the reader is starting,
// not something they just pressed. The server marks those arrivals with
// data-focus="false": the mark is taken as handled so later renders
// leave it alone, but the composer neither scrolls nor takes focus, which
// would fight the landing on the named reply and open the keyboard on a
// phone before anything has been read.
const ReplyTarget = {
  mounted() {
    this.focusComposer()
  },
  updated() {
    this.focusComposer()
  },
  focusComposer() {
    const key = this.el.dataset.target
    if (!key || key === this.picked) return
    this.picked = key
    if (this.el.dataset.focus !== "true") return
    const box = document.getElementById("reply-body")
    if (!box) return
    const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches
    box.focus({preventScroll: true})
    box.scrollIntoView({block: "center", behavior: reduced ? "auto" : "smooth"})
  }
}

// The constellation's selected peer: when the server-side selection
// changes, bring the matching list row into view. The row is found by
// its data-sky-key (same string the SVG nodes carry), scoped to the
// two lists so a node never scrolls to itself.
let SkyScroll = {
  mounted() {
    this.maybeScroll()
  },
  updated() {
    this.maybeScroll()
  },
  maybeScroll() {
    const key = this.el.dataset.target
    if (!key) return
    const escaped = window.CSS && CSS.escape ? CSS.escape(key) : key.replace(/"/g, '\\"')
    const row = this.el.ownerDocument.querySelector(
      `#dial-rows [data-sky-key="${escaped}"], #known-peer-rows [data-sky-key="${escaped}"]`
    )
    if (row) {
      const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches
      row.scrollIntoView({block: "nearest", behavior: reduced ? "auto" : "smooth"})
    }
  }
}

// Feed scroll position: opening a post tears the timeline down, and
// coming back used to drop the reader at the top of a fresh mount.
// Save on a rAF-throttled scroll; restore on mount and keep retrying
// while the stored offset doesn't stick — the first render can be
// shorter than the final content, and a user scroll always wins.
const FEED_SCROLL_KEY = "highwire:feed-scroll"

let FeedScroll = {
  mounted() {
    this.stored = 0
    try {
      this.stored = Number(sessionStorage.getItem(FEED_SCROLL_KEY)) || 0
    } catch (_) {}
    this.restored = this.stored <= 0
    this.restoring = false
    this.frame = 0

    this.onScroll = () => {
      if (this.restoring) return
      this.restored = true
      cancelAnimationFrame(this.frame)
      this.frame = requestAnimationFrame(() => {
        try {
          sessionStorage.setItem(FEED_SCROLL_KEY, String(Math.round(this.el.scrollTop)))
        } catch (_) {}
      })
    }

    this.el.addEventListener("scroll", this.onScroll, {passive: true})
    this.apply()
  },

  updated() {
    if (!this.restored) this.apply()
  },

  apply() {
    this.restoring = true
    this.el.scrollTop = this.stored
    requestAnimationFrame(() => {
      this.restoring = false
      if (this.el.scrollTop >= this.stored) this.restored = true
    })
  },

  destroyed() {
    cancelAnimationFrame(this.frame)
    this.el.removeEventListener("scroll", this.onScroll)
    // A departure mid-restore holds a clamped offset; keep the stored
    // one rather than overwriting the position with its shadow.
    const keep = this.restoring ? this.stored : this.el.scrollTop
    try {
      sessionStorage.setItem(FEED_SCROLL_KEY, String(Math.round(keep)))
    } catch (_) {}
  }
}

// Clamp toggle: a post body renders clamped to four lines so one long
// post cannot take over the feed, but the server cannot know whether a
// given body actually overflows — that depends on column width and on
// what the markdown turned out to be. So the server renders every toggle
// hidden, and this measures the rendered bodies and reveals only the
// ones that clamp (plus anything already expanded, so "show less" stays
// reachable). A body clamps only when a rendered line or media box ends
// below its box: scrollHeight counts child margins in some engines and
// reports overflow on a body that fits, which showed "Show more" on a
// short post whose expansion only added that margin space. Reads are
// batched ahead of writes so a pass costs one layout for the whole feed
// rather than one per row.
//
// Acked via phx:update rather than the hook's own updated(): the hook
// sits on the whole column, whose attributes rarely change, so updated()
// does not fire for the child-only patches that add rows.
let ClampRows = {
  mounted() {
    this.onUpdate = () => this.sync()
    // Narrowing the window re-wraps bodies and can newly clamp them; no
    // server patch announces that.
    this.onResize = () => {
      cancelAnimationFrame(this.frame)
      this.frame = requestAnimationFrame(() => this.sync())
    }
    window.addEventListener("phx:update", this.onUpdate)
    window.addEventListener("resize", this.onResize)
    this.sync()
  },
  destroyed() {
    window.removeEventListener("phx:update", this.onUpdate)
    window.removeEventListener("resize", this.onResize)
    cancelAnimationFrame(this.frame)
  },
  sync() {
    const bodies = this.el.querySelectorAll("[data-clamp-body]")
    const clamped = []
    for (const body of bodies) {
      clamped.push(this.clamped(body))
    }
    bodies.forEach((body, i) => {
      const btn = body.parentElement.querySelector("[data-clamp-toggle]")
      if (!btn) return
      const expanded = btn.dataset.expanded === "true"
      btn.hidden = !(clamped[i] || expanded)
    })
  },
  clamped(body) {
    if (!body.classList.contains("line-clamp-4")) return false
    const limit = body.getBoundingClientRect().bottom + 1
    const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT)
    let node
    while ((node = walker.nextNode())) {
      if (!node.textContent.trim()) continue
      const range = document.createRange()
      range.selectNodeContents(node)
      for (const rect of range.getClientRects()) {
        if (rect.height > 0 && rect.bottom > limit) return true
      }
    }
    for (const el of body.querySelectorAll("img, video, audio, iframe, svg, pre, table")) {
      if (el.getBoundingClientRect().bottom > limit) return true
    }
    return false
  }
}

// Replace [start, end) of a composer draft with `text` and tell the
// server's copy of the draft right away: the textarea's phx-debounce
// would otherwise leave the server behind whatever the browser just
// spliced in. Both the mention popup and the image attach go through
// here, so neither can forget the push.
function spliceDraft(hook, el, start, end, text) {
  const value = el.value.slice(0, start) + text + el.value.slice(end)
  const caret = start + text.length

  el.value = value
  el.setSelectionRange(caret, caret)

  // The host input picks its own event: the timeline composer drafts
  // via "compose-draft", the thread reply box via "reply-draft".
  try {
    hook.pushEvent(el.dataset.draftEvent || "compose-draft", {body: value}, () => {})
  } catch (_) {}
}

// Composer mentions: typing @ or ~ before a word opens the popup the
// server renders from mention-query. Picking splices the feed id into
// the draft here in the browser — string indices stay UTF-16-safe
// locally — and pushes the new body via compose-draft so the server's
// draft matches immediately (the textarea's phx-debounce would lag).
let Mentions = {
  mounted() {
    this.query = null

    this.onInput = () => this.scan()
    this.onBlur = () => this.close()
    this.onKeyDown = (e) => this.keydown(e)

    this.el.addEventListener("input", this.onInput)
    this.el.addEventListener("click", this.onInput)
    this.el.addEventListener("blur", this.onBlur)
    this.el.addEventListener("keydown", this.onKeyDown)

    // Keep focus — and the caret — in the textarea when a popup row
    // is clicked: mousedown would blur us and close the list first.
    this.onMouseDown = (e) => {
      if (e.target.closest("[data-mention-option]")) e.preventDefault()
    }
    this.onClick = (e) => {
      const opt = e.target.closest("[data-mention-option]")
      if (!opt) return
      e.preventDefault()
      const idx = this.options().indexOf(opt)
      if (idx >= 0) this.pick(idx)
    }

    document.addEventListener("mousedown", this.onMouseDown)
    document.addEventListener("click", this.onClick)
  },

  destroyed() {
    this.el.removeEventListener("input", this.onInput)
    this.el.removeEventListener("click", this.onInput)
    this.el.removeEventListener("blur", this.onBlur)
    this.el.removeEventListener("keydown", this.onKeyDown)
    document.removeEventListener("mousedown", this.onMouseDown)
    document.removeEventListener("click", this.onClick)
  },

  // The @ or ~ token ending at the caret: which sigil opened it, where
  // the token starts, and what has been typed after it.
  token() {
    const caret = this.el.selectionStart ?? 0
    const before = this.el.value.slice(0, caret)
    const m = /(?:^|\s)([@~])([^\s@~]*)$/.exec(before)
    if (!m) return null
    return {sigil: m[1], q: m[2], start: before.length - m[2].length - 1, end: caret}
  },

  scan() {
    const t = this.token()
    if (!t) {
      this.close()
      return
    }
    if (t.q === this.query) return
    this.query = t.q
    try {
      this.pushEvent("mention-query", {q: t.q}, () => {})
    } catch (_) {}
  },

  close() {
    if (this.query === null) return
    this.query = null
    try {
      this.pushEvent("mention-close", {}, () => {})
    } catch (_) {}
  },

  options() {
    return Array.from(document.querySelectorAll("#mention-list [data-mention-option]"))
  },

  activeIndex(opts) {
    const active = document.querySelector("#mention-list [data-mention-option][data-active]")
    return active ? opts.indexOf(active) : -1
  },

  setActive(opts, idx) {
    opts.forEach((o, i) => {
      if (i === idx) {
        o.setAttribute("data-active", "")
        o.classList.add("bg-active")
      } else {
        o.removeAttribute("data-active")
        o.classList.remove("bg-active")
      }
    })
  },

  keydown(e) {
    if (e.key === "Escape") {
      if (this.query !== null) {
        e.preventDefault()
        this.close()
      }
      return
    }

    // Moving the caret out of the token retires the popup.
    if (["ArrowLeft", "ArrowRight", "Home", "End"].includes(e.key)) {
      if (!this.token()) this.close()
      return
    }

    const opts = this.options()
    if (opts.length === 0) return

    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault()
      let idx = this.activeIndex(opts)
      if (e.key === "ArrowDown") idx = idx < 0 ? 0 : (idx + 1) % opts.length
      else idx = idx <= 0 ? opts.length - 1 : idx - 1
      this.setActive(opts, idx)
    } else if (e.key === "Enter" || e.key === "Tab") {
      e.preventDefault()
      const idx = this.activeIndex(opts)
      this.pick(idx >= 0 ? idx : 0)
    }
  },

  pick(idx) {
    const t = this.token()
    const opts = this.options()
    if (!t || idx < 0 || idx >= opts.length) {
      this.close()
      return
    }

    const opt = opts[idx]
    const id = opt.dataset.id
    const name = opt.dataset.name || id

    // The draft takes markdown with the sigil inside the brackets —
    // [~Name](@id) — so the rendered mention reads ~Name, wholly linked
    // to the identity view. `~` is how people are named here, whichever
    // sigil opened the popup.
    const mention = "[~" + this.escapeMd(name) + "](" + id + ") "

    spliceDraft(this, this.el, t.start, t.end, mention)
    this.close()
  },

  // Link text: brackets or backslashes in a display name would break
  // out of the […] markdown.
  escapeMd(s) {
    return s.replace(/([\\[\]])/g, "\\$1")
  }
}

// Composer image attach. Paste (a screenshot, an image copied out of a
// browser), drop (a file from Finder), or the file button — all three end
// in the same place: the bytes go to POST /blob, which hands them to the
// engine's blob store and answers with the SSB reference, and the
// markdown for them is spliced into the draft at the caret. Images only:
// this is the picture path, and a post the reader can see is the point.
const attachZones = new Set()

const isImage = file => file.type.startsWith("image/")

const imageFiles = source => Array.from((source && source.files) || []).filter(isImage)

const hasFileDrag = transfer => !!transfer && Array.from(transfer.types || []).includes("Files")

let Attach = {
  mounted() {
    attachZones.add(this)
    this.busy = false

    this.onPaste = e => {
      const images = imageFiles(e.clipboardData)
      if (images.length === 0) return
      e.preventDefault()
      this.send(images)
    }

    // The whole composer answers a dragged file rather than just the
    // textarea, and dragover has to be cancelled for the drop to be
    // allowed at all.
    this.onDragOver = e => {
      if (!hasFileDrag(e.dataTransfer)) return
      e.preventDefault()
      e.dataTransfer.dropEffect = "copy"
      this.el.classList.add("attach-over")
    }

    this.onDragLeave = e => {
      if (e.target === this.el) this.el.classList.remove("attach-over")
    }

    this.onDrop = e => {
      if (!hasFileDrag(e.dataTransfer)) return
      e.preventDefault()
      // The document keeps its own copy of this for near misses; without
      // stopping here the file would be added twice.
      e.stopPropagation()
      this.el.classList.remove("attach-over")
      this.send(imageFiles(e.dataTransfer))
    }

    this.el.addEventListener("paste", this.onPaste)
    this.el.addEventListener("dragover", this.onDragOver)
    this.el.addEventListener("dragleave", this.onDragLeave)
    this.el.addEventListener("drop", this.onDrop)

    // Also handle drops/pastes directly on the textarea for better UX
    this.textarea = this.el.querySelector("textarea")
    if (this.textarea) {
      this.textareaOnPaste = e => {
        const images = imageFiles(e.clipboardData)
        if (images.length === 0) return
        e.preventDefault()
        e.stopPropagation()
        this.send(images)
      }
      this.textareaOnDragOver = e => {
        if (!hasFileDrag(e.dataTransfer)) return
        e.preventDefault()
        e.stopPropagation()
        e.dataTransfer.dropEffect = "copy"
        this.el.classList.add("attach-over")
      }
      this.textareaOnDrop = e => {
        if (!hasFileDrag(e.dataTransfer)) return
        e.preventDefault()
        e.stopPropagation()
        this.el.classList.remove("attach-over")
        this.send(imageFiles(e.dataTransfer))
      }
      this.textarea.addEventListener("paste", this.textareaOnPaste)
      this.textarea.addEventListener("dragover", this.textareaOnDragOver)
      this.textarea.addEventListener("drop", this.textareaOnDrop)
    }

    // Delegated from the form, not bound to the input: a draft patch
    // re-renders the form's children, and a listener on the old input
    // node would go with it.
    this.onChange = e => {
      if (!e.target.matches("[data-attach-input]")) return
      const images = imageFiles(e.target)
      e.target.value = ""
      this.send(images)
    }
    this.el.addEventListener("change", this.onChange)
  },

  destroyed() {
    attachZones.delete(this)
    this.el.removeEventListener("paste", this.onPaste)
    this.el.removeEventListener("dragover", this.onDragOver)
    this.el.removeEventListener("dragleave", this.onDragLeave)
    this.el.removeEventListener("drop", this.onDrop)
    this.el.removeEventListener("change", this.onChange)
    if (this.textarea) {
      if (this.textareaOnPaste) this.textarea.removeEventListener("paste", this.textareaOnPaste)
      if (this.textareaOnDragOver) this.textarea.removeEventListener("dragover", this.textareaOnDragOver)
      if (this.textareaOnDrop) this.textarea.removeEventListener("drop", this.textareaOnDrop)
    }
  },

  async send(files) {
    if (!files || files.length === 0) return

    if (this.busy) {
      this.say("One image at a time, please.", true)
      return
    }

    for (const file of files) {
      this.busy = true
      this.say("Adding " + file.name + "…")
      try {
        this.insert(file, await this.upload(file))
        this.say("Added " + file.name + ".")
      } catch (err) {
        this.say(err.message || "Could not add that image.", true)
      } finally {
        this.busy = false
      }
    }
  },

  async upload(file) {
    const token = document.querySelector("meta[name='csrf-token']")
    const res = await fetch("/blob", {
      method: "POST",
      credentials: "same-origin",
      headers: {
        "content-type": file.type || "application/octet-stream",
        "x-csrf-token": token ? token.content : ""
      },
      body: file
    })
    const data = await res.json().catch(() => ({}))
    if (!res.ok) throw new Error(data.error || "Upload failed (" + res.status + ")")
    return data.ref
  },

  insert(file, ref) {
    const textarea = this.el.querySelector("textarea")
    if (!textarea || !ref) return

    // The file name is the only thing here that describes the image, so
    // it becomes the alt text (minus its extension).
    const alt = file.name.replace(/\.[^.]+$/, "").replace(/([\\[\]])/g, "\\$1")
    const markdown = "![" + alt + "](" + ref + ")\n"

    // A caret only means something while the composer has focus; a file
    // picked from the button otherwise lands ahead of everything.
    const focused = document.activeElement === textarea
    const caret = focused ? textarea.selectionStart ?? textarea.value.length : textarea.value.length

    spliceDraft(this, textarea, caret, caret, markdown)
    textarea.focus()
  },

  // Looked up per call: a draft patch re-renders the form's children, so
  // a node held from mount can be a detached one by the time it matters.
  say(message, bad) {
    const status = this.el.querySelector("[data-attach-status]")
    if (!status) return
    status.textContent = message || ""
    status.className = "mt-1 text-xs " + (bad ? "text-bad" : "text-faint")
  }
}

// Profile avatar attach. The chosen file goes to POST /blob — the same
// picture path the composer's Attach uses — and the answer's reference
// is handed to the LiveView, which previews it and publishes it with the
// next save of the name and bio. Images only, and one file at a time:
// the button is a control, not a queue.
let AvatarAttach = {
  mounted() {
    this.busy = false

    this.onChange = e => {
      const input = e.target
      if (!input.matches("[data-avatar-input]")) return
      const files = imageFiles(input)
      input.value = ""
      this.send(files)
    }

    this.el.addEventListener("change", this.onChange)
  },

  destroyed() {
    this.el.removeEventListener("change", this.onChange)
  },

  async send(files) {
    if (files.length === 0 || this.busy) return
    this.busy = true
    this.pushEventTo(this.el, "avatar-uploading", {})

    try {
      const ref = await this.upload(files[0])
      this.pushEventTo(this.el, "avatar-picked", {ref: ref})
    } catch (err) {
      this.pushEventTo(this.el, "avatar-failed", {})
    } finally {
      this.busy = false
    }
  },

  async upload(file) {
    const token = document.querySelector("meta[name='csrf-token']")
    const res = await fetch("/blob", {
      method: "POST",
      credentials: "same-origin",
      headers: {
        "content-type": file.type || "application/octet-stream",
        "x-csrf-token": token ? token.content : ""
      },
      body: file
    })
    const data = await res.json().catch(() => ({}))
    if (!res.ok || !data.ref) {
      throw new Error(data.error || "Upload failed (" + res.status + ")")
    }
    return data.ref
  }
}

// A file dropped just off the composer would otherwise navigate the tab
// to the image and strand the draft, so the whole document takes file
// drops and hands them to the composer. Only file drags: dragging text
// or a link into the draft keeps the browser's own behaviour.
document.addEventListener("dragover", e => {
  if (hasFileDrag(e.dataTransfer)) e.preventDefault()
})

document.addEventListener("drop", e => {
  if (!hasFileDrag(e.dataTransfer)) return
  e.preventDefault()
  const zone = attachZones.values().next().value
  if (zone) zone.send(imageFiles(e.dataTransfer))
})

// Relative-time labels: the server renders the initial text plus the
// data-ts it came from; this rewrites the text from that stamp so the
// labels stay accurate with zero server re-renders. Mirrors
// HighWireWeb.Components.Time.rel_time/1, including the "%b %d, %Y"
// UTC date the server prints once a label passes a week.
const relAge = ts => {
  const diff = Date.now() - ts
  if (diff < 60_000) return "just now"
  if (diff < 3_600_000) return Math.floor(diff / 60_000) + "m ago"
  if (diff < 86_400_000) return Math.floor(diff / 3_600_000) + "h ago"
  if (diff < 604_800_000) return Math.floor(diff / 86_400_000) + "d ago"
  return new Date(ts).toLocaleDateString("en-US", {
    timeZone: "UTC",
    month: "short",
    day: "2-digit",
    year: "numeric"
  })
}

const ageLabels = () => {
  document.querySelectorAll("time[data-ts]").forEach(el => {
    const ts = Number(el.dataset.ts)
    if (!ts) return
    const text = relAge(ts)
    if (el.textContent !== text) el.textContent = text
  })
}

ageLabels()
setInterval(ageLabels, 15_000)
// Background tabs throttle timers, so refresh the moment one returns.
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) ageLabels()
})

// Slash puts the caret in the feed search box unless the user is
// already typing somewhere; Escape empties it and leaves. The
// dispatched input event bubbles to the form's phx-change, so the
// server's @q resets with the value instead of keeping stale results.
const feedSearchInput = () => document.querySelector("#feed-search input")

// A focused search box keeps its DOM value through a LiveView patch, so a
// tab switch that leaves search clears the visible text from here.
let FeedSearch = {
  mounted() {
    this.handleEvent("clear-search", () => {
      this.el.value = ""
      this.el.blur()
    })
  }
}

document.addEventListener("keydown", e => {
  if (e.key === "/" && !e.metaKey && !e.ctrlKey && !e.altKey) {
    const t = e.target
    if (t && (t.tagName === "INPUT" || t.tagName === "TEXTAREA" || t.isContentEditable)) return
    const input = feedSearchInput()
    if (!input) return
    e.preventDefault()
    input.focus()
    input.select()
    return
  }

  if (e.key === "Escape") {
    // A picture opened over the page owns the key: closing it is the whole
    // answer, and it must not also walk back to the timeline.
    if (document.getElementById("image-zoom")) return

    const input = feedSearchInput()
    if (input && document.activeElement === input) {
      input.value = ""
      input.dispatchEvent(new Event("input", {bubbles: true}))
      input.blur()
      return
    }

    // On a post, Escape walks back to the timeline through the app
    // icon in the top bar — the one Timeline link the frame keeps —
    // unless a text field holds the key (the reply box's mention popup
    // handles its own Escape on the way past) or that popup is still
    // rendered.
    if (!window.location.pathname.startsWith("/post/")) return
    const t = e.target
    if (t && (t.tagName === "INPUT" || t.tagName === "TEXTAREA" || t.isContentEditable)) return
    if (document.getElementById("mention-list")) return
    const back = document.getElementById("rail-timeline")
    if (!back) return
    e.preventDefault()
    back.click()
  }
})

// The webview never grants new windows, so a target="_blank" click
// dies silently. External URLs go to the shell, which opens the
// system browser; same-origin links (LiveView navigation) and plain
// browser previews keep their native behavior. Blob links are the
// exception: the webview has no download handler, so a file blob
// (anything that is not a picture, a recording or a film) could never
// be opened in it, and the system browser takes those too.
const externalUrl = href => {
  try {
    const url = new URL(href, window.location.href)
    if (url.protocol !== "http:" && url.protocol !== "https:" && url.protocol !== "mailto:") {
      return null
    }
    if (url.origin === window.location.origin && !url.pathname.startsWith("/blob/")) return null
    return url.href
  } catch (_) {}
  return null
}

const openExternally = e => {
  if (!window.__TAURI__) return
  const target = e.target instanceof Element ? e.target.closest("a[href]") : null
  if (!target) return
  const url = externalUrl(target.getAttribute("href"))
  if (!url) return
  e.preventDefault()
  window.__TAURI__.core.invoke("open_external", {url}).catch(() => {})
}

document.addEventListener("click", openExternally)
// Middle-click asks for a new window too; treat it the same way.
document.addEventListener("auxclick", e => {
  if (e.button === 1) openExternally(e)
})

// The updater is asked only when the reader asks: HighWire works offline,
// so nothing in it reaches GitHub on its own. The desktop menu's "Check for
// Updates…" emits `updates://check`, and the card is the answer — the check
// under way, an offer when a release exists, a line when the version in use
// is the latest, a line when GitHub cannot be reached, and the download's
// progress. The card lives on every page, and pages replace each other as
// the reader moves: the answer is held here, beside the pages, so it appears
// on whichever card is in the document and survives the trip between them.
const updateCard = {
  key: "highwire.update.card",
  // The answers a later document can still act on. A check or an install
  // under way is a promise in the document that started it, so it is not
  // among them: the next document starts with no card rather than one
  // nothing will ever answer.
  answers: ["offer", "latest", "failed", "error"],
  el: null,
  refs: null,
  state: null,
  registered: {},

  attach(el) {
    if (this.el === el) return this.render()

    this.el = el
    this.refs = null

    // Delegated from the card itself rather than bound to the two buttons:
    // the nodes inside are read again on every render, so a patch that
    // replaces a button cannot leave it without a handler.
    el.addEventListener("click", event => {
      if (event.target.closest("[data-update-install]")) this.install()
      else if (event.target.closest("[data-update-later]")) this.dismiss()
    })

    this.listen()

    // Reload and the menu's Dashboard item build a new document, so the
    // last answer is read back from the window's own store.
    if (!this.state) this.restore()

    this.render()
  },

  detach(el) {
    if (this.el !== el) return
    this.el = null
    this.refs = null
  },

  // Held in sessionStorage rather than local storage: the card is for this
  // session's window and says nothing after it closes.
  save() {
    try {
      if (this.state && this.answers.includes(this.state.kind)) {
        sessionStorage.setItem(this.key, JSON.stringify(this.state))
      } else {
        sessionStorage.removeItem(this.key)
      }
    } catch (_) {}
  },

  restore() {
    try {
      const saved = JSON.parse(sessionStorage.getItem(this.key) || "null")
      if (saved && this.answers.includes(saved.kind)) this.state = saved
      else sessionStorage.removeItem(this.key)
    } catch (_) {}
  },

  // Every answer goes through here, so what the card says is what a later
  // document is handed back.
  show(state) {
    this.state = state
    this.save()
    this.render()
  },

  // One listener each for the window's life, registered the first time a card
  // is in the page. Asked from the menu, the check answers into whatever card
  // the page holds. The percents are heard from the window's start, so a
  // download begun on one page, or carried across a reload, moves the line
  // without being subscribed again; they are dropped whenever no install is
  // under way.
  listen() {
    if (!window.__TAURI__) return

    const events = window.__TAURI__.event

    // A name is claimed before its listener is asked for, so a page change
    // never registers it twice, and one whose subscribe fails is free to be
    // tried again on the next card.
    const once = (name, onEvent) => {
      if (this.registered[name]) return
      this.registered[name] = true
      events.listen(name, onEvent).catch(() => delete this.registered[name])
    }

    once("updates://check", () => this.check())
    once("updates://progress", ({payload}) => this.progressed(payload))
  },

  async check() {
    // A download already under way owns the card: a check would replace its
    // progress with a fresh offer and re-enable Install, starting a second
    // download, so the menu's check waits until the install finishes.
    if (this.state?.kind === "checking" || this.state?.kind === "installing") return

    this.show({kind: "checking"})

    try {
      const version = await window.__TAURI__.core.invoke("check_update")

      if (version) {
        this.show({kind: "offer", version})
      } else {
        const current = await window.__TAURI__.app.getVersion().catch(() => null)
        this.show({kind: "latest", version: current})
      }
    } catch (_) {
      this.show({kind: "error"})
    }
  },

  async install() {
    this.show({kind: "installing", status: "Downloading…"})

    try {
      await window.__TAURI__.core.invoke("install_update")
      this.show({kind: "installing", status: "Installed. Reopening HighWire…"})
    } catch (_) {
      this.show({kind: "failed"})
    }
  },

  // One event per percent, so the line moves without the window having to
  // guess whether a silent download is stuck. A percent that arrives after an
  // attempt has ended lands on a card that is no longer installing and is
  // ignored.
  progressed(percent) {
    if (typeof percent !== "number" || this.state?.kind !== "installing") return
    this.show({kind: "installing", status: `Downloading… ${percent}%`})
  },

  dismiss() {
    this.show(null)
  },

  render() {
    const el = this.el
    if (!el) return

    // Read the card's nodes on every render: a patch can replace any of
    // them, and a reference kept from mount would then write off the page.
    const refs = (this.refs = {
      version: el.querySelector("[data-update-version]"),
      status: el.querySelector("[data-update-status]"),
      install: el.querySelector("[data-update-install]"),
      later: el.querySelector("[data-update-later]")
    })
    const state = this.state

    if (!state || !refs.version || !refs.status || !refs.install || !refs.later) {
      el.classList.add("hidden")
      return
    }

    refs.install.classList.add("hidden")
    refs.install.disabled = false
    refs.later.disabled = false

    if (state.kind === "checking") {
      refs.version.textContent = "Checking for updates…"
      refs.status.textContent = "HighWire reads the latest release."
      refs.later.textContent = "Close"
    } else if (state.kind === "offer") {
      refs.version.textContent = `HighWire ${state.version} is available.`
      refs.status.textContent = "Install it here, and HighWire reopens on the new version."
      refs.install.classList.remove("hidden")
      refs.later.textContent = "Not now"
    } else if (state.kind === "latest") {
      refs.version.textContent = state.version
        ? `HighWire ${state.version} is the latest version.`
        : "HighWire is up to date."
      refs.status.textContent = "There is nothing to install."
      refs.later.textContent = "Close"
    } else if (state.kind === "installing") {
      refs.version.textContent = "HighWire is updating."
      refs.status.textContent = state.status
      refs.install.classList.remove("hidden")
      refs.install.disabled = true
      refs.later.disabled = true
      refs.later.textContent = "Not now"
    } else if (state.kind === "failed") {
      refs.version.textContent = "The update didn't install."
      refs.status.textContent = "HighWire is unchanged. Try again later."
      refs.install.classList.remove("hidden")
      refs.later.textContent = "Close"
    } else if (state.kind === "error") {
      refs.version.textContent = "Couldn't check for updates."
      refs.status.textContent = "GitHub did not answer. HighWire works offline."
      refs.later.textContent = "Close"
    }

    el.classList.remove("hidden")
  }
}

const UpdateBanner = {
  mounted() {
    if (!window.__TAURI__) return
    updateCard.attach(this.el)
  },

  // A page re-render patches the card's own markup back to its defaults, so
  // the remembered answer is put back on the element after every patch, and
  // the element in the document is the one it is put back on.
  updated() {
    if (!window.__TAURI__) return
    updateCard.attach(this.el)
  },

  destroyed() {
    if (!window.__TAURI__) return
    updateCard.detach(this.el)
  }
}

let liveSocket = new LiveSocket("/live", Socket, {
  params: {_csrf_token: csrfToken},
  hooks: {
    InfiniteScroll,
    Prefs,
    OpenPost,
    FeedSearch,
    TabActivity,
    Mentions,
    Attach,
    AvatarAttach,
    SkyScroll,
    FeedScroll,
    ClampRows,
    LandOn,
    ReplyTarget,
    FollowMoves,
    HistoryNav,
    ReplayKeys,
    UpdateBanner
  }
})

// Show progress bar on live navigation and form submits. The bar reads the
// theme's accent at each start, so it follows a theme change in place.
const accentColor = () =>
  getComputedStyle(document.documentElement).getPropertyValue("--accent").trim() || "#5a9bd4"
window.addEventListener("phx:page-loading-start", info => {
  topbar.config({barColors: {0: accentColor()}, shadowColor: "rgba(0, 0, 0, .3)"})
  topbar.show()
})
window.addEventListener("phx:page-loading-stop", info => topbar.hide())

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

listenForMenu()
