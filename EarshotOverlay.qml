import QtQuick
import Quickshell
import Quickshell.Wayland
import qs.Commons
import qs.Ui

// Fullscreen selection surface: dims the screen, draws the drag rectangle
// live, and on release hands the region to the service, which logs it
// verbatim. Esc cancels; a drag under 10px on either axis is a click, not a
// selection, and also cancels. Capture and OCR are a later step — this
// surface's whole output is the geometry.
Item {
  id: root

  // Injected by omarchy-shell when the panel loader mounts this plugin.
  property var shell: null
  property var manifest: null
  property var service: null

  property bool opened: false
  property bool dragging: false
  property real startX: 0
  property real startY: 0
  property real currentX: 0
  property real currentY: 0

  readonly property real rectX: Math.min(startX, currentX)
  readonly property real rectY: Math.min(startY, currentY)
  readonly property real rectWidth: Math.abs(currentX - startX)
  readonly property real rectHeight: Math.abs(currentY - startY)

  readonly property bool reading: !!(service && service.state === "reading")
  onReadingChanged: {
    if (reading) readingFocusTimer.restart()
  }

  Timer {
    id: readingFocusTimer
    interval: 60
    repeat: false
    onTriggered: {
      if (root.reading) readingKeyCatcher.forceActiveFocus()
    }
  }

  function open(payloadJson) {
    if (reading) { service.stopReading(); return }
    // A second summon while the overlay is already up opens the
    // controls panel instead (plan 37: the keybind's second press).
    if (opened) {
      close()
      if (service) service.controlsOpen = true
      return
    }
    dragging = false
    opened = true
    if (service && service.state === "idle") service.state = "selecting"
    // Pre-warm the speech daemon while the user drags so cold startup is hidden.
    if (service && typeof service.ensureSpeakWorker === "function")
      service.ensureSpeakWorker()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function close() {
    dragging = false
    opened = false
    if (service && service.state === "selecting") service.state = "idle"
  }

  function finishSelection() {
    dragging = false
    if (rectWidth < 10 || rectHeight < 10) { close(); return }
    opened = false
    var originX = panel.screen ? panel.screen.x : 0
    var originY = panel.screen ? panel.screen.y : 0
    var monitor = panel.screen ? String(panel.screen.name || "") : ""
    if (service && typeof service.logSelection === "function") {
      service.logSelection(
        Math.round(rectX + originX), Math.round(rectY + originY),
        Math.round(rectWidth), Math.round(rectHeight), monitor)
    } else {
      console.log("[earshot] selection service unavailable")
    }
  }

  ShellIpc {
    target: "earshot"
    function summon(): string { root.open(""); return "ok" }
    function close(): string { root.close(); return "ok" }
    function stop(): string {
      if (root.service && typeof root.service.stopReading === "function")
        root.service.stopReading()
      return "ok"
    }
    function readimage(path: string): string {
      if (root.service && typeof root.service.readImage === "function")
        root.service.readImage(path)
      return "ok"
    }
    function readimageat(path: string, x: int, y: int): string {
      if (root.service && typeof root.service.readImageAt === "function")
        root.service.readImageAt(path, x, y)
      return "ok"
    }
    function setspeed(v: string): string {
      if (root.service) root.service.setSpeed(parseFloat(v) || 1.0)
      return "ok"
    }
    function setvoice(name: string): string {
      if (root.service) root.service.setVoice(name)
      return "ok"
    }
    function setreadaloud(v: string): string {
      if (root.service) root.service.setReadAloud(v === "on" || v === "true" || v === "1")
      return "ok"
    }
    function settings(): string {
      var s = root.service
      if (!s) return "{}"
      return JSON.stringify({
        voice: s.voice, speed: s.speed, readAloud: !!s.readAloud,
        controlsOpen: !!s.controlsOpen, state: s.state
      })
    }
    function panel(): string {
      if (root.service) root.service.toggleControls()
      return "ok"
    }
    function reread(): string {
      if (root.service && typeof root.service.reread === "function")
        root.service.reread()
      return "ok"
    }
    function highlight(): string {
      var s = root.service
      if (!s) return "{}"
      var w = s.currentWord
      return JSON.stringify({
        index: s.currentWordIndex,
        visible: !!s.highlightVisible,
        gone: !!s.sourceGone,
        deltaX: s.deltaX, deltaY: s.deltaY,
        x: w ? Math.round(s.highlightX) : -1,
        y: w ? Math.round(s.highlightY) : -1,
        w: w ? w.w : 0, h: w ? w.h : 0,
        word: w ? String(w.text) : ""
      })
    }
    function state(): string {
      if (root.service && root.service.state) return String(root.service.state)
      return root.opened ? "open" : "closed"
    }
    function ping(): string { return "ok" }
  }

  // While reading: a click-through catcher whose only job is Esc = stop.
  // The empty mask lets the mouse through to the source window; exclusive
  // keyboard focus is the cost of hearing Esc at all under Wayland.
  OverlayWindow {
    id: readingCatcher
    shown: root.reading
    shownKeyboardFocus: WlrKeyboardFocus.Exclusive
    WlrLayershell.namespace: "earshot-reading"
    mask: Region {}
    onShownChanged: if (shown) readingFocusTimer.restart()

    Shortcut {
      sequence: "Escape"
      enabled: root.reading
      context: Qt.ApplicationShortcut
      onActivated: if (root.service) root.service.stopReading()
    }

    Item {
      id: readingKeyCatcher
      anchors.fill: parent
      focus: root.reading
      Keys.onEscapePressed: function(event) {
        if (root.service) root.service.stopReading()
        event.accepted = true
      }
      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Escape) {
          if (root.service) root.service.stopReading()
          event.accepted = true
        }
      }
      onFocusChanged: if (focus) forceActiveFocus()
    }
  }

  // Word highlight (plan 36): a click-through overlay that draws the
  // spoken word's box in the brand yellow — the only yellow in the
  // plugin's UI. Its position is the OCR word box shifted by the source
  // window's live geometry delta, both owned by the service.
  OverlayWindow {
    id: highlightPanel
    shown: !!(root.service && root.service.highlightVisible)
    shownKeyboardFocus: WlrKeyboardFocus.None
    WlrLayershell.namespace: "earshot-highlight"
    mask: Region {}

    Rectangle {
      readonly property int padX: 4
      readonly property int padY: 3
      visible: !!(root.service && root.service.highlightVisible)
      x: (root.service ? root.service.highlightX - (highlightPanel.screen ? highlightPanel.screen.x : 0) : 0) - padX
      y: (root.service ? root.service.highlightY - (highlightPanel.screen ? highlightPanel.screen.y : 0) : 0) - padY
      width: (root.service && root.service.currentWord ? root.service.currentWord.w : 0) + padX * 2
      height: (root.service && root.service.currentWord ? root.service.currentWord.h : 0) + padY * 2
      radius: 3
      color: Qt.alpha("#ffcc00", 0.24)
      border.color: Qt.alpha("#ffcc00", 0.65)
      border.width: 1
    }
  }

  OverlayWindow {
    id: panel
    shown: root.opened
    shownKeyboardFocus: WlrKeyboardFocus.Exclusive
    WlrLayershell.namespace: "earshot-selection"

    Rectangle {
      anchors.fill: parent
      color: Qt.rgba(0, 0, 0, 0.45)
    }

    Rectangle {
      visible: root.dragging
      x: root.rectX
      y: root.rectY
      width: root.rectWidth
      height: root.rectHeight
      color: Qt.rgba(1, 1, 1, 0.08)
      border.color: "white"
      border.width: 2
    }

    Item {
      id: keyCatcher
      anchors.fill: parent
      focus: root.opened
      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Escape) {
          root.close()
          event.accepted = true
        }
      }
    }

    MouseArea {
      anchors.fill: parent
      onPressed: function(mouse) {
        keyCatcher.forceActiveFocus()
        root.startX = mouse.x
        root.startY = mouse.y
        root.currentX = mouse.x
        root.currentY = mouse.y
        root.dragging = true
      }
      onPositionChanged: function(mouse) {
        if (root.dragging) {
          root.currentX = mouse.x
          root.currentY = mouse.y
        }
      }
      onReleased: function(mouse) {
        if (!root.dragging) return
        root.currentX = mouse.x
        root.currentY = mouse.y
        root.finishSelection()
      }
    }
  }
}
