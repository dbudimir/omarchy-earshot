import QtQuick
import Quickshell
import Quickshell.Io

// The reading loop (plan 35): a selection from the overlay goes to the OCR
// helper, its text goes to the speech helper, and this service owns the
// state the bar widget shows — idle -> selecting -> reading -> idle.
// Stopping kills the running helper process, not just the UI state. A
// helper failure lands in statusMessage (the bar shows it briefly) and the
// state returns to idle; there is no silent no-op.
Item {
  id: root

  property var shell: null
  property var lastSelection: null

  property string state: "idle" // idle | selecting | reading
  property string statusMessage: ""
  property string lastText: ""
  property var lastRegion: null
  // Voice/speed/read-aloud for the next read, owned by the settings file
  // below (plan 37): the controls panel and the IPC seams change them
  // through the setters, which write the file immediately, and a read in
  // progress keeps the values it started with.
  property string voice: "Heart"
  property real speed: 1.0
  property bool readAloud: true
  property string shortcut: "Super+Shift+E"
  readonly property var voices: ["Heart", "Bella", "Sarah", "Michael", "Puck"]

  // The controls panel's open state lives here so the bar widget, the
  // keybind (via the overlay's summon) and IPC all toggle the same panel.
  property bool controlsOpen: false
  function toggleControls() { controlsOpen = !controlsOpen }

  // Test seam: when set, OCR reads this image file instead of a live grim
  // capture (grim stalls under QEMU on the test box, so the fixtures drive
  // the loop there). Empty in normal use.
  property string ocrImagePath: ""

  // Word highlight (plan 36): OCR word boxes in screen coordinates, the
  // index of the word being spoken (from the speech helper's stdout
  // announcements), and the source window's live geometry + scroll tracking.
  property var words: []
  property int currentWordIndex: -1
  property string sourceAddress: ""
  property real sourceOriginX: 0
  property real sourceOriginY: 0
  property real sourceWidth: 0
  property real sourceHeight: 0
  property real deltaX: 0
  property real deltaY: 0
  property bool sourceGone: false
  // The highlight is a layer-shell surface, so it would draw on every
  // workspace; hide it while the source window is on a different
  // workspace than the active one (plan 39 workspace item). It comes
  // back, re-anchored by the position delta, when the user returns.
  property bool sourceOffWorkspace: false
  property bool scrollUnsettled: false
  property bool isLiveCapture: false
  property bool trackPaused: false
  property int activeWorkspace: -1
  property real probeX: -1
  property real probeY: -1
  property bool probeIsStart: false

  readonly property var currentWord: (currentWordIndex >= 0 && currentWordIndex < words.length)
    ? words[currentWordIndex] : null
  readonly property bool highlightVisible: state === "reading"
    && currentWord !== null && currentWord.w > 0
    && !sourceGone && !sourceOffWorkspace && !scrollUnsettled
  readonly property real highlightX: currentWord ? currentWord.x + deltaX : 0
  readonly property real highlightY: currentWord ? currentWord.y + deltaY : 0

  // Geometry polls happen only while reading (100ms for smooth window drags).
  Timer {
    id: windowPoll
    interval: 100
    repeat: true
    running: root.state === "reading" && root.sourceAddress !== ""
    onTriggered: {
      if (!windowProbe.running) {
        root.probeIsStart = false
        windowProbe.running = true
      }
    }
  }

  function probeWindowAt(x, y) {
    probeX = x; probeY = y; probeIsStart = true
    if (!windowProbe.running) windowProbe.running = true
  }

  Process {
    id: windowProbe
    running: false
    // Clients plus the active workspace, as two JSON documents.
    command: ["sh", "-c", "hyprctl clients -j; echo; hyprctl activeworkspace -j"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var clients
        var sep = text.indexOf("]\n")
        try {
          clients = JSON.parse(sep >= 0 ? text.slice(0, sep + 1) : text)
          var act = JSON.parse(text.slice(sep + 2))
          if (act && act.id !== undefined) root.activeWorkspace = Number(act.id)
        } catch (e) { return }
        if (root.probeIsStart) {
          // Find the window under the selection's centre point.
          for (var i = 0; i < clients.length; i++) {
            var c = clients[i]
            if (root.probeX >= c.at[0] && root.probeX < c.at[0] + c.size[0]
                && root.probeY >= c.at[1] && root.probeY < c.at[1] + c.size[1]) {
              root.sourceAddress = String(c.address)
              root.sourceOriginX = c.at[0]
              root.sourceOriginY = c.at[1]
              root.sourceWidth = c.size[0]
              root.sourceHeight = c.size[1]
              root.deltaX = 0; root.deltaY = 0; root.sourceGone = false
              console.log("[earshot] tracking window " + root.sourceAddress
                + " at " + c.at[0] + "," + c.at[1]
                + " (" + c.size[0] + "x" + c.size[1] + ")")
              if (trackWorker.running) root.sendTrackInit()
              break
            }
          }
          root.probeIsStart = false
        } else if (root.sourceAddress !== "") {
          var found = false
          for (var j = 0; j < clients.length; j++) {
            var w = clients[j]
            if (String(w.address) === root.sourceAddress) {
              found = true
              var dx = w.at[0] - root.sourceOriginX
              var dy = w.at[1] - root.sourceOriginY
              var resized = (root.sourceWidth > 0 && root.sourceHeight > 0)
                && (w.size[0] !== root.sourceWidth || w.size[1] !== root.sourceHeight)
              var moved = (dx !== root.deltaX || dy !== root.deltaY)
              root.deltaX = dx
              root.deltaY = dy
              root.sourceWidth = w.size[0]
              root.sourceHeight = w.size[1]
              root.sourceGone = false
              var ws = (w.workspace && w.workspace.id !== undefined)
                ? Number(w.workspace.id) : -1
              root.sourceOffWorkspace = ws >= 0 && root.activeWorkspace >= 0
                && ws !== root.activeWorkspace
              if (resized) {
                root.scrollUnsettled = true
                root.sendTrackCmd({
                  cmd: "window", x: w.at[0], y: w.at[1],
                  w: w.size[0], h: w.size[1], resized: true
                })
              } else if (moved) {
                root.sendTrackCmd({
                  cmd: "window", x: w.at[0], y: w.at[1],
                  w: w.size[0], h: w.size[1], resized: false
                })
              }
              root.syncTrackPause()
              break
            }
          }
          if (!found && !root.sourceGone) {
            root.sourceGone = true
            root.syncTrackPause()
            console.log("[earshot] source window gone; highlight hidden, audio continues")
          }
        }
      }
    }
  }

  readonly property string helperDir: {
    var url = String(Qt.resolvedUrl("helpers/earshot-ocr.py"))
    return url.replace(/^file:\/\//, "").replace(/\/earshot-ocr\.py$/, "")
  }
  readonly property string homeDir: Quickshell.env("HOME") || ""
  // Settings live in a small JSON file inside the plugin's own config
  // directory (its folder under ~/.config/omarchy/plugins), so they
  // survive shell restarts and plugin updates (plan 37).
  readonly property string pluginDir: {
    var url = String(Qt.resolvedUrl("manifest.json"))
    return url.replace(/^file:\/\//, "").replace(/\/manifest\.json$/, "")
  }
  readonly property string settingsPath: pluginDir + "/settings.json"

  FileView {
    id: settingsFile
    path: root.settingsPath
    watchChanges: true
    atomicWrites: true
    printErrors: false
    onLoaded: {
      var parsed
      try { parsed = JSON.parse(text()) } catch (e) { return }
      if (parsed.voice && root.voices.indexOf(String(parsed.voice)) !== -1)
        root.voice = String(parsed.voice)
      var sp = parseFloat(parsed.speed)
      if (sp >= 0.5 && sp <= 3.0) root.speed = sp
      if (parsed.readAloud !== undefined) root.readAloud = !!parsed.readAloud
      if (parsed.shortcut) root.shortcut = String(parsed.shortcut)
      console.log("[earshot] settings voice=" + root.voice + " speed=" + root.speed
        + " readAloud=" + (root.readAloud ? "on" : "off"))
    }
    onFileChanged: reload()
  }

  function saveSettings() {
    settingsFile.setText(JSON.stringify({
      voice: voice, speed: speed, readAloud: readAloud, shortcut: shortcut
    }) + "\n")
  }

  Process {
    id: bindProcess
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var s = String(text || "").trim()
        if (s) {
          root.shortcut = s
          root.saveSettings()
        }
      }
    }
  }

  function setShortcut(combo) {
    if (!combo) return
    shortcut = combo
    saveSettings()
    bindProcess.command = ["python3", helperDir + "/earshot-bind.py", "--set", combo]
    bindProcess.running = true
    console.log("[earshot] setting shortcut=" + combo)
  }

  function setVoice(name) {
    if (voices.indexOf(name) === -1) return
    voice = name
    saveSettings()
    console.log("[earshot] setting voice=" + name)
  }

  function setSpeed(value) {
    var v = Math.max(0.5, Math.min(3.0, Number(value) || 1.0))
    speed = v
    saveSettings()
    console.log("[earshot] setting speed=" + v)
  }

  function setReadAloud(on) {
    readAloud = !!on
    saveSettings()
    console.log("[earshot] setting readAloud=" + (readAloud ? "on" : "off"))
  }

  Component.onCompleted: {
    console.log("[earshot] service loaded")
    bindProcess.command = ["python3", helperDir + "/earshot-bind.py", "--get"]
    bindProcess.running = true
  }
  Component.onDestruction: {
    stopTrackWorker()
    if (speakWorker.running) {
      speakWorker.write('{"cmd":"quit"}\n')
      speakWorker.running = false
    }
    console.log("[earshot] service unloaded")
  }

  function sendTrackCmd(obj) {
    if (!trackWorker.running) return
    trackWorker.write(JSON.stringify(obj) + "\n")
  }

  function trackRegion() {
    if (sourceWidth > 0 && sourceHeight > 0) {
      return {
        x: Math.round(sourceOriginX + deltaX),
        y: Math.round(sourceOriginY + deltaY),
        w: Math.round(sourceWidth),
        h: Math.round(sourceHeight)
      }
    }
    return lastRegion
  }

  function sendTrackInit() {
    var reg = trackRegion()
    if (!reg || !words || words.length === 0) return
    sendTrackCmd({
      cmd: "init",
      region: reg,
      words: words,
      index: Math.max(0, currentWordIndex)
    })
    trackPaused = false
    syncTrackPause()
  }

  function syncTrackPause() {
    var shouldPause = sourceGone || sourceOffWorkspace
    if (shouldPause === trackPaused) return
    trackPaused = shouldPause
    sendTrackCmd({ cmd: "pause", paused: shouldPause })
  }

  function startTrackWorker() {
    stopTrackWorker()
    if (!isLiveCapture || !words || words.length === 0) return
    if (!trackRegion()) return
    trackWorker.command = ["python3", helperDir + "/earshot-track.py"]
    trackWorker.running = true
    sendTrackInit()
  }

  function stopTrackWorker() {
    scrollUnsettled = false
    trackPaused = false
    if (trackWorker.running) {
      trackWorker.write('{"cmd":"quit"}\n')
      trackWorker.running = false
    }
  }

  property int speakJobId: 0
  property bool workerReady: false
  property var pendingSpeak: null

  function ensureSpeakWorker() {
    if (speakWorker.running) return
    workerReady = false
    speakWorker.command = [helperDir + "/earshot-speak-run.sh", "--daemon", "--idle-timeout", "120"]
    speakWorker.running = true
  }

  Timer {
    id: messageClear
    interval: 5000
    onTriggered: root.statusMessage = ""
  }

  function showMessage(msg) {
    statusMessage = msg
    console.log("[earshot] message " + msg)
    messageClear.restart()
  }

  function setState(next) {
    if (state === next) return
    state = next
    console.log("[earshot] state " + next)
  }

  // Called by the overlay on release (plan 32's verbatim log stays).
  function logSelection(x, y, width, height, monitor) {
    lastSelection = { x: x, y: y, width: width, height: height, monitor: monitor }
    console.log("[earshot] selection x=" + x + " y=" + y + " width=" + width
      + " height=" + height + " monitor=" + monitor)
    startRead(x, y, width, height)
  }

  function startRead(x, y, width, height) {
    if (state === "reading") stopReading()
    if (width > 0 && height > 0)
      lastRegion = { x: x, y: y, width: width, height: height }
    lastText = ""
    words = []
    currentWordIndex = -1
    sourceAddress = ""
    sourceWidth = 0; sourceHeight = 0
    deltaX = 0; deltaY = 0; sourceGone = false; sourceOffWorkspace = false
    scrollUnsettled = false
    isLiveCapture = !ocrImagePath
    setState("reading")
    // Pre-warm the speech worker in parallel while grim + tesseract run.
    ensureSpeakWorker()
    if (width > 0 && height > 0)
      probeWindowAt(x + width / 2, y + height / 2)
    if (ocrImagePath) {
      ocrProcess.command = ["python3", helperDir + "/earshot-ocr.py",
        "--image", ocrImagePath, "--origin-x", String(x), "--origin-y", String(y)]
    } else {
      ocrProcess.command = ["python3", helperDir + "/earshot-ocr.py",
        "--x", String(x), "--y", String(y), "--w", String(width), "--h", String(height)]
    }
    ocrProcess.running = true
  }

  // Fixture entry point (test seam above): read a prepared image end to end.
  function readImage(path) {
    ocrImagePath = path
    startRead(0, 0, 0, 0)
    ocrImagePath = ""
  }

  // Fixture entry point with the image's on-screen origin: word boxes land
  // in screen coordinates and the window under (x, y) becomes the tracked
  // source window, so the highlight check can move a real window.
  function readImageAt(path, x, y) {
    ocrImagePath = path
    startRead(x, y, 200, 100)
    ocrImagePath = ""
  }

  // Speak a text with the settings as they are now; a read in progress
  // is never reconfigured mid-flight (plan 37 wiring rule). Read-aloud
  // off runs the helper silent: the highlight still advances on the
  // measured word timings and nothing plays.
  function startSpeak(spoken) {
    console.log("[earshot] speak voice=" + voice + " speed=" + speed
      + " readAloud=" + (readAloud ? "on" : "off"))
    speakJobId += 1
    var payload = {
      cmd: "speak",
      id: speakJobId,
      text: spoken,
      voice: voice,
      speed: speed,
      play: readAloud
    }
    ensureSpeakWorker()
    if (workerReady) {
      pendingSpeak = null
      speakWorker.write(JSON.stringify(payload) + "\n")
    } else {
      pendingSpeak = payload
    }
  }

  // The panel's re-read restart (plan 36's scroll limitation answer):
  // run the last captured region again from the top, with the current
  // settings. Without a region, re-speak the last text.
  function reread() {
    if (state === "reading") stopReading()
    if (lastRegion) {
      startRead(lastRegion.x, lastRegion.y, lastRegion.width, lastRegion.height)
    } else if (lastText) {
      setState("reading")
      startSpeak(lastText)
    }
  }

  function stopReading() {
    if (ocrProcess.running) ocrProcess.running = false
    stopTrackWorker()
    pendingSpeak = null
    speakJobId += 1
    if (speakWorker.running) {
      if (workerReady) speakWorker.write('{"cmd":"stop"}\n')
      else speakWorker.running = false
    }
    currentWordIndex = -1
    if (state === "reading") {
      setState("idle")
      showMessage("Stopped")
    }
  }

  function failRead(msg) {
    stopTrackWorker()
    setState("idle")
    showMessage(msg)
  }

  Process {
    id: ocrProcess
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.state !== "reading") return // stopped while OCR ran
        var parsed
        try { parsed = JSON.parse(text) } catch (e) {
          root.failRead("Could not read that region")
          return
        }
        var spoken = String(parsed.text || "").trim()
        if (!spoken) {
          root.failRead("No text found in that region")
          return
        }
        root.lastText = spoken
        root.words = parsed.words || []
        root.currentWordIndex = -1
        console.log("[earshot] reading " + spoken.length + " chars")
        root.startTrackWorker()
        root.startSpeak(spoken)
      }
    }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0 && root.state === "reading" && !root.lastText)
        root.failRead("Could not read that region")
    }
  }

  Process {
    id: speakWorker
    running: false
    stdinEnabled: true
    stdout: SplitParser {
      onRead: function(line) {
        var s = String(line).trim()
        if (s === "EARSHOT_READY") {
          root.workerReady = true
          if (root.pendingSpeak && root.state === "reading") {
            var p = root.pendingSpeak
            root.pendingSpeak = null
            speakWorker.write(JSON.stringify(p) + "\n")
          }
          return
        }
        var mw = s.match(/^EARSHOT_WORD (\d+) (\d+)$/)
        if (mw) {
          if (parseInt(mw[1]) === root.speakJobId && root.state === "reading") {
            var idx = parseInt(mw[2])
            root.currentWordIndex = idx
            var cw = (idx >= 0 && idx < root.words.length) ? root.words[idx] : null
            root.sendTrackCmd({
              cmd: "word",
              index: idx,
              box: (cw && cw.w > 0) ? {
                x: Math.round(cw.x + root.deltaX),
                y: Math.round(cw.y + root.deltaY),
                w: cw.w, h: cw.h
              } : null
            })
            console.log("[earshot] word " + mw[2])
          }
          return
        }
        var md = s.match(/^EARSHOT_DONE (\d+)$/)
        if (md) {
          if (parseInt(md[1]) === root.speakJobId && root.state === "reading") {
            root.stopTrackWorker()
            root.currentWordIndex = -1
            root.setState("idle")
            root.showMessage("Done")
          }
          return
        }
        var me = s.match(/^EARSHOT_ERROR (\d+) (.*)$/)
        if (me) {
          if (parseInt(me[1]) === root.speakJobId && root.state === "reading") {
            console.log("[earshot] speak error: " + me[2])
            root.failRead("Speech failed — see the Earshot README for setup")
          }
        }
      }
    }
    stderr: SplitParser {
      onRead: function(line) {
        var s = String(line).trim()
        if (s) console.log("[earshot] speak: " + s)
      }
    }
    onExited: function(exitCode) {
      root.workerReady = false
      root.pendingSpeak = null
      if (root.state === "reading") {
        root.failRead("Speech failed — see the Earshot README for setup")
      }
    }
  }

  Process {
    id: trackWorker
    running: false
    stdinEnabled: true
    stdout: SplitParser {
      onRead: function(line) {
        if (root.state !== "reading") return
        var s = String(line).trim()
        if (s === "EARSHOT_UNSETTLED") {
          root.scrollUnsettled = true
          return
        }
        if (s.indexOf("EARSHOT_REANCHOR ") === 0) {
          var data
          try { data = JSON.parse(s.slice("EARSHOT_REANCHOR ".length)) } catch (e) { return }
          var fromIdx = Math.max(0, Number(data.from) || 0)
          var boxes = data.boxes || {}
          var next = root.words.slice()
          for (var i = fromIdx; i < next.length; i++) {
            var b = boxes[String(i)]
            var old = next[i]
            if (b) {
              next[i] = {
                text: old.text,
                x: b.x - root.deltaX,
                y: b.y - root.deltaY,
                w: b.w,
                h: b.h,
                conf: old.conf
              }
            } else {
              next[i] = { text: old.text, x: 0, y: 0, w: 0, h: 0, conf: old.conf }
            }
          }
          root.words = next
          root.scrollUnsettled = false
          console.log("[earshot] re-anchored " + Object.keys(boxes).length + " words from index " + fromIdx)
        }
      }
    }
    stderr: SplitParser {
      onRead: function(line) {
        var s = String(line).trim()
        if (s) console.log("[earshot] track: " + s)
      }
    }
    onExited: function() {
      root.scrollUnsettled = false
      root.trackPaused = false
    }
  }
}
