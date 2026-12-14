import QtQuick
import Quickshell
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// The controls panel: drops from the bar and mirrors the Mac popover —
// header with status and the Donate / Info chips, the big Read / Stop
// action button, and the settings (shortcut, voice menu, speed,
// read-aloud). Donate and Info swap the panel to their own views.
// Grayscale throughout; the plugin's only yellow stays on the spoken
// word.
//
// The shell gives a plugin a single panel/overlay loader entry, and
// Earshot's is the selection overlay — so, like the stock clock, the
// bar widget loads this panel itself and injects bar / anchor /
// hostWidget / service. Open state is shared through the service
// (controlsOpen) so the bar, the keybind's second press and IPC all
// toggle the same panel.
Panel {
  id: root
  moduleName: "77projects.earshot"
  ipcTarget: "77projects.earshot-panel"
  manageIpc: false

  property var anchorItem: null
  property var hostWidget: null
  property var service: null
  readonly property var barIdentity: hostWidget || root

  readonly property color fg: bar ? bar.barForeground : Commons.Color.foreground
  readonly property color bg: Commons.Color.background

  // Which page the panel shows, and whether the voice menu / shortcut recorder is open.
  property string view: "main"
  property bool voiceMenuOpen: false
  property bool recordingShortcut: false

  function keyNameFromEvent(event) {
    var k = event.key
    if (k === Qt.Key_Shift || k === Qt.Key_Control || k === Qt.Key_Alt
        || k === Qt.Key_Meta || k === Qt.Key_Super_L || k === Qt.Key_Super_R)
      return ""
    if (k >= Qt.Key_A && k <= Qt.Key_Z) return String.fromCharCode(k)
    if (k >= Qt.Key_0 && k <= Qt.Key_9) return String.fromCharCode(k)
    if (k >= Qt.Key_F1 && k <= Qt.Key_F12) return "F" + (k - Qt.Key_F1 + 1)
    if (k === Qt.Key_Space) return "space"
    if (k === Qt.Key_Return || k === Qt.Key_Enter) return "Return"
    if (k === Qt.Key_Tab) return "Tab"
    if (k === Qt.Key_Backspace) return "BackSpace"
    var t = String(event.text || "").trim()
    if (t.length === 1 && /[A-Za-z0-9]/.test(t)) return t.toUpperCase()
    return ""
  }

  function recordShortcutKey(event) {
    if (event.key === Qt.Key_Escape) {
      recordingShortcut = false
      event.accepted = true
      return
    }
    var keyName = keyNameFromEvent(event)
    if (!keyName) { event.accepted = true; return }
    var mods = []
    if (event.modifiers & Qt.MetaModifier) mods.push("Super")
    if (event.modifiers & Qt.ControlModifier) mods.push("Ctrl")
    if (event.modifiers & Qt.AltModifier) mods.push("Alt")
    if (event.modifiers & Qt.ShiftModifier) mods.push("Shift")
    if (mods.length === 0) { event.accepted = true; return }
    recordingShortcut = false
    if (root.service) root.service.setShortcut(mods.join("+") + "+" + keyName)
    event.accepted = true
  }

  // Keep in step with manifest.json.
  readonly property string versionText: "0.1.0"

  // The panel's typeface: Adwaita Sans, the closest freely
  // available relative of the Mac app's system font.
  readonly property string fontFamily: "Adwaita Sans"

  readonly property bool reading: !!(service && service.state === "reading")
  readonly property string statusLine: reading ? "Reading…"
    : (service && service.statusMessage ? String(service.statusMessage)
    : (service && service.state === "selecting" ? "Drag over text to read it" : "Ready"))
  readonly property bool fgIsLight: (0.299 * fg.r + 0.587 * fg.g + 0.114 * fg.b) > 0.5

  onOpenedChanged: {
    if (service && service.controlsOpen !== opened) service.controlsOpen = opened
    if (!opened) { view = "main"; voiceMenuOpen = false; recordingShortcut = false }
  }

  Connections {
    target: root.service
    function onControlsOpenChanged() {
      if (!root.service) return
      if (root.service.controlsOpen && !root.opened) root.open()
      if (!root.service.controlsOpen && root.opened) root.close()
    }
  }

  function closeForPopoutSwitch() {
    popoutSwitchClosing = true
    close()
    Qt.callLater(function() { popoutSwitchClosing = false })
  }

  function startSelection() {
    root.close()
    Quickshell.execDetached(["omarchy-shell", "earshot", "summon"])
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.barIdentity
    bar: root.bar
    open: root.opened
    centerOnBar: false
    // PluginBarApi exposes bar.barSize (the base configured thickness) but not
    // bar.barSizeFor(screen.name), so on a notched top bar KeyboardPanel's
    // barThickness falls short of the actual bar strip height (anchorWindow.height).
    // Fold the difference into `gap` so `barThickness + gap` matches native panels,
    // and becomes a no-op if PluginBarApi adds barSizeFor() upstream.
    gap: {
      var base = Style.gapsOut
      if (panel.barPos !== "top" && panel.barPos !== "bottom") return base
      var actual = panel.barH
      if (actual > panel.barThickness && (panel.screenH <= 0 || actual < panel.screenH / 2))
        return Math.round(base + (actual - panel.barThickness))
      return base
    }
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(300))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight)

    content: PanelKeyCatcher {
      implicitHeight: viewBox.implicitHeight
      anchors.fill: parent
      onCloseRequested: {
        if (root.recordingShortcut) root.recordingShortcut = false
        else root.close()
      }
      onTabRequested: function(direction) {
        if (!root.recordingShortcut) root.switchPanel(direction)
      }

      Item {
        id: viewBox
        anchors.left: parent.left
        anchors.right: parent.right
        implicitHeight: mainCol.visible ? mainCol.implicitHeight
          : (donateCol.visible ? donateCol.implicitHeight : infoCol.implicitHeight)

        // ---------- main view ----------
        Column {
          id: mainCol
          visible: root.view === "main"
          anchors.left: parent.left
          anchors.right: parent.right
          spacing: Style.space(6)

          Row {
            width: parent.width
            spacing: Style.space(8)

            Column {
              spacing: Style.space(2)
              Text {
                text: "Earshot"
                color: root.fg
                font.pixelSize: 14
                font.family: root.fontFamily
                font.bold: true
              }
              Text {
                text: root.statusLine
                color: root.fg
                opacity: 0.6
                font.pixelSize: 11
                font.family: root.fontFamily
              }
            }

            Item { width: parent.width - Style.space(190); height: 1 }

            // Donate chip: heart mark + label, capsule outline.
            Rectangle {
              width: donateRow.implicitWidth + Style.space(16)
              height: Style.space(20)
              radius: height / 2
              color: "transparent"
              border.width: 1
              border.color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.25)
              Row {
                id: donateRow
                anchors.centerIn: parent
                spacing: Style.space(4)
                Image {
                  width: Style.space(11)
                  height: Style.space(11)
                  anchors.verticalCenter: parent.verticalCenter
                  source: Qt.resolvedUrl(root.fgIsLight ? "donate-heart-white.svg" : "donate-heart.svg")
                  sourceSize.width: width * 2
                  sourceSize.height: height * 2
                  fillMode: Image.PreserveAspectFit
                }
                Text {
                  text: "Donate"
                  color: root.fg
                  font.pixelSize: 11
                  font.family: root.fontFamily
                  anchors.verticalCenter: parent.verticalCenter
                }
              }
              MouseArea {
                anchors.fill: parent
                onClicked: root.view = "donate"
              }
            }

            // Info chip.
            Rectangle {
              width: infoText.implicitWidth + Style.space(16)
              height: Style.space(20)
              radius: height / 2
              color: "transparent"
              border.width: 1
              border.color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.25)
              Text {
                id: infoText
                anchors.centerIn: parent
                text: "Info"
                color: root.fg
                font.pixelSize: 11
                font.family: root.fontFamily
              }
              MouseArea {
                anchors.fill: parent
                onClicked: root.view = "info"
              }
            }
          }

          // The primary action: Read Selection… / Highlight Selection…
          // while idle, Stop while reading.
          Rectangle {
            width: parent.width
            height: Style.space(52)
            radius: Style.cornerRadius
            color: Style.selectedFillFor(root.fg, Commons.Color.accent)
            Column {
              anchors.centerIn: parent
              spacing: Style.space(2)
              Text {
                anchors.horizontalCenter: parent.horizontalCenter
                text: root.reading ? "Stop"
                  : (root.service && !root.service.readAloud ? "Highlight Selection…" : "Read Selection…")
                color: root.fg
                font.pixelSize: 14
                font.family: root.fontFamily
                font.bold: true
              }
              Text {
                anchors.horizontalCenter: parent.horizontalCenter
                text: root.reading ? "Esc" : (root.service ? root.service.shortcut : "Super+Shift+E")
                color: root.fg
                opacity: 0.6
                font.pixelSize: 11
                font.family: root.fontFamily
              }
            }
            MouseArea {
              anchors.fill: parent
              onClicked: {
                if (root.reading) { if (root.service) root.service.stopReading() }
                else root.startSelection()
              }
            }
          }

          Rectangle {
            visible: !!(root.service && root.service.state !== "reading" && root.service.lastText !== "")
            width: parent.width
            height: Style.space(26)
            radius: Style.cornerRadius
            color: Style.selectedFillFor(root.fg, Commons.Color.accent)
            Text {
              anchors.centerIn: parent
              text: "Re-read"
              color: root.fg
              font.pixelSize: 12
              font.family: root.fontFamily
            }
            MouseArea {
              anchors.fill: parent
              onClicked: if (root.service) root.service.reread()
            }
          }

          Text {
            text: "Settings"
            color: root.fg
            opacity: 0.6
            font.pixelSize: 11
            font.family: root.fontFamily
            font.bold: true
            topPadding: Style.space(4)
          }

          // Shortcut recorder: click to record a new modifier+key combo,
          // saved to ~/.config/hypr/bindings.lua and bound live via hyprctl.
          Rectangle {
            width: parent.width
            height: Style.space(36)
            radius: Style.space(8)
            color: root.recordingShortcut
              ? Style.selectedFillFor(root.fg, Commons.Color.accent)
              : Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.07)
            border.width: 1
            border.color: root.recordingShortcut
              ? Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.35)
              : Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.12)
            Text {
              anchors.left: parent.left
              anchors.leftMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              text: "Shortcut"
              color: root.fg
              font.pixelSize: 13
              font.family: root.fontFamily
            }
            Text {
              anchors.right: parent.right
              anchors.rightMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              text: root.recordingShortcut
                ? "Press shortcut…"
                : (root.service ? root.service.shortcut : "Super+Shift+E")
              color: root.fg
              opacity: root.recordingShortcut ? 1.0 : 0.6
              font.pixelSize: 13
              font.family: root.fontFamily
            }
            Item {
              id: shortcutCatcher
              anchors.fill: parent
              focus: root.recordingShortcut
              Keys.onPressed: function(event) {
                if (root.recordingShortcut) root.recordShortcutKey(event)
              }
            }
            MouseArea {
              anchors.fill: parent
              onClicked: {
                root.recordingShortcut = !root.recordingShortcut
                if (root.recordingShortcut) Qt.callLater(function() { shortcutCatcher.forceActiveFocus() })
              }
            }
          }

          // Voice: one row that opens a menu of the five voices,
          // dimmed and inert while read-aloud is off.
          Rectangle {
            width: parent.width
            height: Style.space(36)
            radius: Style.space(8)
            color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.07)
            border.width: 1
            border.color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.12)
            opacity: (root.service && !root.service.readAloud) ? 0.5 : 1
            Text {
              anchors.left: parent.left
              anchors.leftMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              text: "Voice"
              color: root.fg
              font.pixelSize: 13
              font.family: root.fontFamily
            }
            Row {
              anchors.right: parent.right
              anchors.rightMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(6)
              Text {
                text: root.service ? root.service.voice : "Heart"
                color: root.fg
                opacity: 0.6
                font.pixelSize: 13
                font.family: root.fontFamily
                anchors.verticalCenter: parent.verticalCenter
              }
              Text {
                text: "▾"
                color: root.fg
                opacity: 0.6
                font.pixelSize: 11
                font.family: root.fontFamily
                anchors.verticalCenter: parent.verticalCenter
              }
            }
            MouseArea {
              anchors.fill: parent
              enabled: !root.service || root.service.readAloud
              onClicked: root.voiceMenuOpen = !root.voiceMenuOpen
            }
          }

          Column {
            visible: root.voiceMenuOpen && !!root.service && root.service.readAloud
            width: parent.width
            spacing: Style.space(2)
            Repeater {
              model: root.service ? root.service.voices : []
              delegate: Rectangle {
                required property string modelData
                width: mainCol.width
                height: Style.space(26)
                radius: Style.cornerRadius
                color: root.service && root.service.voice === modelData
                  ? Style.selectedFillFor(root.fg, Commons.Color.accent) : "transparent"
                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  anchors.left: parent.left
                  anchors.leftMargin: Style.space(8)
                  text: root.service && root.service.voice === modelData ? "✓" : ""
                  color: root.fg
                  font.pixelSize: 12
                  font.family: root.fontFamily
                }
                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  anchors.left: parent.left
                  anchors.leftMargin: Style.space(26)
                  text: modelData
                  color: root.fg
                  font.pixelSize: 13
                  font.family: root.fontFamily
                }
                MouseArea {
                  anchors.fill: parent
                  onClicked: {
                    if (root.service) root.service.setVoice(modelData)
                    root.voiceMenuOpen = false
                  }
                }
              }
            }
          }

          Rectangle {
            width: parent.width
            height: Style.space(36)
            radius: Style.space(8)
            color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.07)
            border.width: 1
            border.color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.12)
            Text {
              id: speedLabel
              anchors.left: parent.left
              anchors.leftMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              text: "Speed"
              color: root.fg
              font.pixelSize: 13
              font.family: root.fontFamily
            }
            Text {
              id: speedValue
              anchors.right: parent.right
              anchors.rightMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              text: (root.service ? root.service.speed : 1.0).toFixed(2).replace(/0$/, "") + "×"
              color: root.fg
              font.pixelSize: 12
              font.family: root.fontFamily
            }
            PanelSlider {
              bar: root.bar
              anchors.left: speedLabel.right
              anchors.leftMargin: Style.space(10)
              anchors.right: speedValue.left
              anchors.rightMargin: Style.space(10)
              anchors.verticalCenter: parent.verticalCenter
              minimum: 0.5
              maximum: 3.0
              step: 0.1
              value: root.service ? root.service.speed : 1.0
              onReleased: function(v) { if (root.service) root.service.setSpeed(v) }
            }
          }

          Rectangle {
            width: parent.width
            height: Style.space(36)
            radius: Style.space(8)
            color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.07)
            border.width: 1
            border.color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.12)
            Text {
              anchors.left: parent.left
              anchors.leftMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              text: "Read aloud"
              color: root.fg
              font.pixelSize: 13
              font.family: root.fontFamily
            }
            ToggleSwitch {
              foreground: root.fg
              anchors.right: parent.right
              anchors.rightMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              checked: root.service ? root.service.readAloud : true
              onToggled: if (root.service) root.service.setReadAloud(!root.service.readAloud)
            }
          }

          Text {
            width: parent.width
            text: "v" + root.versionText
            color: root.fg
            opacity: 0.6
            font.pixelSize: 11
            font.family: root.fontFamily
            horizontalAlignment: Text.AlignHCenter
            topPadding: Style.space(2)
          }
        }

        // ---------- donate view ----------
        Column {
          id: donateCol
          visible: root.view === "donate"
          anchors.left: parent.left
          anchors.right: parent.right
          spacing: Style.space(10)

          Text {
            text: "‹ Back"
            color: root.fg
            opacity: 0.7
            font.pixelSize: 12
            font.family: root.fontFamily
            MouseArea {
              anchors.fill: parent
              onClicked: root.view = "main"
            }
          }

          Rectangle {
            anchors.horizontalCenter: parent.horizontalCenter
            width: Style.space(188)
            height: Style.space(188)
            radius: Style.space(8)
            color: "white"
            Image {
              anchors.centerIn: parent
              width: Style.space(164)
              height: Style.space(164)
              source: Qt.resolvedUrl("venmo-qr.png")
              sourceSize.width: width * 2
              sourceSize.height: height * 2
              fillMode: Image.PreserveAspectFit
            }
          }

          Text {
            width: parent.width
            text: "Like Earshot? Send us a tip on Venmo."
            color: root.fg
            opacity: 0.6
            font.pixelSize: 11
            font.family: root.fontFamily
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.WordWrap
          }
        }

        // ---------- info view ----------
        Column {
          id: infoCol
          visible: root.view === "info"
          anchors.left: parent.left
          anchors.right: parent.right
          spacing: Style.space(10)

          Text {
            text: "‹ Back"
            color: root.fg
            opacity: 0.7
            font.pixelSize: 12
            font.family: root.fontFamily
            MouseArea {
              anchors.fill: parent
              onClicked: root.view = "main"
            }
          }

          Row {
            width: parent.width
            Text {
              text: "How Earshot works"
              color: root.fg
              font.pixelSize: 14
              font.family: root.fontFamily
              font.bold: true
            }
            Item { width: parent.width - Style.space(190); height: 1 }
            Text {
              text: "v" + root.versionText
              color: root.fg
              opacity: 0.6
              font.pixelSize: 12
              font.family: root.fontFamily
            }
          }

          Repeater {
            model: [
              { title: "Read anything on screen",
                detail: "Press Super+Shift+E or click Read Selection…, then drag a box over any text — PDFs, images, terminal, or any app." },
              { title: "Stop or cancel with Esc",
                detail: "Press Esc anytime to stop reading or cancel a drag. Pressing Super+Shift+E while reading stops it." },
              { title: "Live word highlight",
                detail: "Each word highlights as it’s spoken and follows the window if you move, resize, or scroll it. Turn off Read aloud to highlight silently." },
              { title: "Voice, speed & shortcut",
                detail: "Pick a voice, adjust speed from 0.5× to 3.0×, and toggle Read aloud in this panel. The shortcut can be changed in ~/.config/hypr/bindings.lua." }
            ]
            delegate: Column {
              required property var modelData
              width: infoCol.width
              spacing: Style.space(3)
              Text {
                text: modelData.title
                color: root.fg
                font.pixelSize: 12
                font.family: root.fontFamily
                font.bold: true
              }
              Text {
                width: parent.width
                text: modelData.detail
                color: root.fg
                opacity: 0.75
                font.pixelSize: 12
                font.family: root.fontFamily
                wrapMode: Text.WordWrap
              }
            }
          }

          Rectangle {
            width: parent.width
            height: 1
            color: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.15)
          }

          Column {
            width: parent.width
            spacing: Style.space(3)
            Text {
              text: "100% on-device"
              color: root.fg
              font.pixelSize: 12
              font.family: root.fontFamily
              font.bold: true
            }
            Text {
              width: parent.width
              text: "Screen capture, text recognition, and speech all run locally on this machine. The only network use is a one-time download of the speech model. Nothing is saved or uploaded, and no account is required."
              color: root.fg
              opacity: 0.75
              font.pixelSize: 12
              font.family: root.fontFamily
              wrapMode: Text.WordWrap
            }
          }
        }
      }
    }
  }
}
