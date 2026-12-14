import QtQuick
import Quickshell
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// The Earshot mark in the bar: the "e" from the site favicon, with no
// background behind it. Tinted dynamically to the bar button's foreground
// color so it matches the other system icons on any Omarchy theme. No
// label, no badge — the Mac menu-bar presence is the model.
BarWidget {
  id: root
  moduleName: "77projects.earshot"

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // The reading loop's state lives in the service (plan 35); the bar shows
  // it next to the mark and a click stops a read in progress.
  readonly property var earshotService: bar && bar.shell ? bar.shell.serviceFor("77projects.earshot") : null

  // The controls panel (plan 37) is loaded by the bar widget, the stock
  // clock's pattern: the shell's one panel/overlay loader entry per
  // plugin belongs to Earshot's selection overlay.
  readonly property bool opened: panelLoader.item ? panelLoader.item.opened === true : false
  readonly property bool popoutSwitchClosing: panelLoader.item ? panelLoader.item.popoutSwitchClosing === true : false

  function open() { if (panelLoader.item) panelLoader.item.open() }
  function close() { if (panelLoader.item) panelLoader.item.close() }
  function togglePanel() { if (panelLoader.item) panelLoader.item.toggle() }
  function closeForPopoutSwitch() { if (panelLoader.item) panelLoader.item.closeForPopoutSwitch() }

  function injectPanel() {
    var target = panelLoader.item
    if (!target) return
    if ("bar" in target) target.bar = root.bar
    if ("settings" in target) target.settings = root.settings
    if ("anchorItem" in target) target.anchorItem = button
    if ("hostWidget" in target) target.hostWidget = root
    if ("service" in target) target.service = root.earshotService
  }

  onBarChanged: injectPanel()
  onSettingsChanged: injectPanel()
  onEarshotServiceChanged: injectPanel()

  Loader {
    id: panelLoader
    active: true
    source: Qt.resolvedUrl("ControlsPanel.qml")
    visible: false
    onLoaded: {
      root.injectPanel()
      Qt.callLater(root.injectPanel)
    }
  }

  WidgetButton {
    id: button
    anchors.centerIn: parent
    bar: root.bar
    hasVisualContent: true
    tooltipText: strings.t("tooltip")
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.LeftButton || mouseButton === Qt.RightButton)
        root.togglePanel()
    }

    readonly property string iconFill: "rgb("
      + Math.round(foreground.r * 255) + ","
      + Math.round(foreground.g * 255) + ","
      + Math.round(foreground.b * 255) + ")"

    Image {
      anchors.centerIn: parent
      width: Math.round(Style.bar.iconSlot * 0.45)
      height: Math.round(Style.bar.iconSlot * 0.45)
      opacity: button.foreground.a
      source: "data:image/svg+xml;base64," + Qt.btoa(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 65 65"><path fill="'
        + button.iconFill
        + '" d="M27.59 65 L4.09 65 L17.91 0 L60.91 0 L51.77 43 L30.27 43 L32.6 32 L43.1 32 L47.57 11 L26.57 11 L17.43 54 L29.93 54 Z"/></svg>'
      )
      sourceSize.width: width * 2
      sourceSize.height: height * 2
      fillMode: Image.PreserveAspectFit
      smooth: true
    }
  }
}
