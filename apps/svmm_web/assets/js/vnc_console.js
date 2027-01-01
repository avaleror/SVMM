// The VNC console shared by the VM page and the console window: connects noVNC to the
// console socket and wires the toolbar (special keys, full screen, scaling, quality).
// Settings are remembered in localStorage.
import RFB from "@/vendor/novnc/lib/rfb.js"

const CTRL = ["ControlLeft", 0xffe3]
const ALT = ["AltLeft", 0xffe9]
const SUPER = ["MetaLeft", 0xffeb]
const f = n => [`F${n}`, 0xffbd + n]

// Key combinations the browser or the OS would keep for itself.
const COMBOS = {
  "ctrl-alt-del": [CTRL, ALT, ["Delete", 0xffff]],
  "ctrl-alt-backspace": [CTRL, ALT, ["Backspace", 0xff08]],
  "alt-tab": [ALT, ["Tab", 0xff09]],
  "alt-f4": [ALT, f(4)],
  "ctrl-esc": [CTRL, ["Escape", 0xff1b]],
  "super": [SUPER],
  "print": [["PrintScreen", 0xff61]],
  "ctrl-alt-f1": [CTRL, ALT, f(1)],
  "ctrl-alt-f2": [CTRL, ALT, f(2)],
  "ctrl-alt-f3": [CTRL, ALT, f(3)],
  "ctrl-alt-f7": [CTRL, ALT, f(7)],
}

const QUALITY = {low: [2, 6], medium: [6, 2], high: [9, 0]}

const load = (key, fallback) => window.localStorage.getItem(`svmm.console.${key}`) || fallback
const save = (key, value) => window.localStorage.setItem(`svmm.console.${key}`, value)

export function connect(el, hook) {
  const proto = window.location.protocol === "https:" ? "wss" : "ws"
  const session = encodeURIComponent(el.dataset.session)
  // Same CSRF token as LiveView: the socket only sees the login session with it.
  const csrf = encodeURIComponent(
    document.querySelector("meta[name='csrf-token']").getAttribute("content")
  )
  const url = `${proto}://${window.location.host}/console/websocket?session=${session}&_csrf_token=${csrf}`
  const screen = el.querySelector("[data-screen]")
  const rfb = new RFB(screen, url, {wsProtocols: ["binary"]})

  const sendCombo = name => {
    const keys = COMBOS[name]
    if (!keys) return
    keys.forEach(([code, sym]) => rfb.sendKey(sym, code, true))
    keys.slice().reverse().forEach(([code, sym]) => rfb.sendKey(sym, code, false))
    rfb.focus()
  }

  const applyScale = mode => {
    // fit: the picture scales to the window; native: real size with scrollbars;
    // resize: ask the guest to take the size of the window (needs guest support).
    rfb.scaleViewport = mode === "fit"
    rfb.resizeSession = mode === "resize"
    rfb.clipViewport = false
  }

  const applyQuality = level => {
    const [quality, compression] = QUALITY[level] || QUALITY.medium
    rfb.qualityLevel = quality
    rfb.compressionLevel = compression
  }

  const toolbar = el.querySelector("[data-console-toolbar]")
  if (toolbar) {
    const q = sel => toolbar.querySelector(sel)

    q("[data-ctrl-alt-del]").addEventListener("click", () => sendCombo("ctrl-alt-del"))

    const keys = q("[data-keys]")
    keys.addEventListener("change", () => {
      if (keys.value) sendCombo(keys.value)
      keys.value = ""
    })

    const scale = q("[data-scale]")
    scale.value = load("scale", "fit")
    scale.addEventListener("change", () => {
      save("scale", scale.value)
      applyScale(scale.value)
    })
    applyScale(scale.value)

    const quality = q("[data-quality]")
    quality.value = load("quality", "medium")
    quality.addEventListener("change", () => {
      save("quality", quality.value)
      applyQuality(quality.value)
    })
    applyQuality(quality.value)

    const full = q("[data-fullscreen]")
    const fit = () => {
      // In full screen the screen takes what the toolbar leaves; out of it, its CSS height.
      screen.style.height = document.fullscreenElement === el ? `${window.innerHeight - toolbar.offsetHeight}px` : ""
    }
    full.addEventListener("click", () => {
      if (document.fullscreenElement) document.exitFullscreen()
      else el.requestFullscreen().catch(() => {})
    })
    const onFullscreen = () => {
      const on = document.fullscreenElement === el
      full.textContent = on ? "Exit full screen" : "Full screen"
      fit()
      // Lets Esc, Alt+Tab and friends reach the guest while in full screen (Chromium only).
      if (navigator.keyboard) on ? navigator.keyboard.lock().catch(() => {}) : navigator.keyboard.unlock()
      rfb.focus()
    }
    document.addEventListener("fullscreenchange", onFullscreen)
    window.addEventListener("resize", fit)
    rfb._svmmCleanup = () => {
      document.removeEventListener("fullscreenchange", onFullscreen)
      window.removeEventListener("resize", fit)
    }
  } else {
    applyScale("fit")
  }

  // A VNC password set in libvirt is asked for here and never stored.
  rfb.addEventListener("credentialsrequired", () => {
    const password = window.prompt("VNC password")
    if (password === null) rfb.disconnect()
    else rfb.sendCredentials({password})
  })
  rfb.addEventListener("disconnect", () => {
    if (rfb._svmmCleanup) rfb._svmmCleanup()
    hook.rfb = null
    // The page may have lost its connection too (the user was logged out): nobody to tell then.
    hook.pushEvent("console_ended", {}).catch(() => {})
  })
  return rfb
}

export function disconnect(hook) {
  if (hook.rfb) {
    const rfb = hook.rfb
    hook.rfb = null
    if (rfb._svmmCleanup) rfb._svmmCleanup()
    rfb.disconnect()
  }
}
