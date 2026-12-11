import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.common
import qs.components
import qs.services

// Power menu: darkened backdrop, centred row of actions. Arrows/Tab move,
// Enter or a click runs.
PanelWindow {
    id: root

    property bool open: Ui.popup === "power"
    property int cursor: 0
    property bool canHibernate: false

    readonly property var actions: [
        { key: "lock",      label: "Bloquear",   icon: "lock" },
        { key: "suspend",   label: "Suspender",  icon: "moon",       cmd: ["systemctl", "suspend"] },
        { key: "hibernate", label: "Hibernar",   icon: "snowflake",  cmd: ["systemctl", "hibernate"], enabled: canHibernate },
        { key: "reboot",    label: "Reiniciar",  icon: "rotate-ccw", cmd: ["systemctl", "reboot"] },
        { key: "logout",    label: "Sair",       icon: "log-out",    cmd: ["hyprshutdown"] },
        { key: "shutdown",  label: "Desligar",   icon: "power",      cmd: ["systemctl", "poweroff"], danger: true }
    ].filter(a => a.enabled !== false)

    function run(a) {
        if (!a)
            return
        Ui.close("power")
        if (a.key === "lock")
            return Ui.lockRequested()
        // detached: the shell may be torn down by the action itself
        Quickshell.execDetached(a.cmd)
    }

    function move(d) {
        cursor = (cursor + d + actions.length) % actions.length
    }

    onOpenChanged: {
        if (open) {
            cursor = 0
            probe.running = true
        }
    }

    Process {
        id: probe
        command: ["busctl", "call", "org.freedesktop.login1", "/org/freedesktop/login1",
                  "org.freedesktop.login1.Manager", "CanHibernate"]
        stdout: StdioCollector {
            onStreamFinished: root.canHibernate = text.includes('"yes"')
        }
    }

    property real progress: open ? 1 : 0
    Behavior on progress {
        NumberAnimation {
            duration: root.open ? Theme.med : Theme.fast
            easing.type: root.open ? Easing.OutCubic : Easing.InCubic
        }
    }

    visible: open || progress > 0
    color: "transparent"
    anchors { top: true; bottom: true; left: true; right: true }
    exclusionMode: ExclusionMode.Ignore
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.namespace: "quickshell-power"
    WlrLayershell.keyboardFocus: open ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

    // backdrop
    Rectangle {
        anchors.fill: parent
        color: "#A6000000"
        opacity: root.progress
        MouseArea {
            anchors.fill: parent
            onClicked: Ui.close("power")
        }
    }

    Item {
        id: card
        anchors.centerIn: parent
        anchors.verticalCenterOffset: -10 * (1 - root.progress)
        width: row.implicitWidth + 32
        height: row.implicitHeight + 32
        opacity: root.progress
        scale: 0.97 + 0.03 * root.progress

        focus: true
        Keys.onPressed: e => {
            const k = e.key
            if (k === Qt.Key_Escape) Ui.close("power")
            else if (k === Qt.Key_Return || k === Qt.Key_Enter) root.run(root.actions[root.cursor])
            else if (k === Qt.Key_Left) root.move(-1)
            else if (k === Qt.Key_Right) root.move(1)
            else if (k === Qt.Key_Backtab) root.move(-1)
            else if (k === Qt.Key_Tab) root.move(e.modifiers & Qt.ShiftModifier ? -1 : 1)
            else return
            e.accepted = true
        }

        MouseArea { anchors.fill: parent }

        Glass {
            anchors.fill: parent
            radius: Theme.popupR + 2
            color: Theme.panel
        }

        Row {
            id: row
            x: 16
            y: 16
            spacing: 10

            Repeater {
                model: root.actions

                delegate: Item {
                    id: tile
                    required property var modelData
                    required property int index
                    readonly property bool selected: index === root.cursor
                    readonly property bool danger: modelData.danger === true
                    readonly property color tint: danger ? Theme.red : Theme.peach

                    width: 112
                    height: 108

                    Rectangle {
                        anchors.fill: parent
                        radius: 12
                        color: tile.selected ? (tile.danger ? Theme.redSoft : Theme.peachSoft)
                             : hit.containsMouse ? Theme.hover : Theme.well
                        border.width: 1
                        border.color: tile.selected ? (tile.danger ? "#66FF8080" : "#66FFC799") : Theme.border
                        Behavior on color { ColorAnimation { duration: Theme.fast } }
                    }

                    Icon {
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: 26
                        name: tile.modelData.icon
                        size: 30
                        color: tile.selected ? tile.tint : Theme.soft
                    }
                    Label {
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: 68
                        text: tile.modelData.label
                        color: tile.selected ? Theme.text : Theme.soft
                        font.pixelSize: Theme.fsMd
                        font.weight: Font.DemiBold
                    }

                    MouseArea {
                        id: hit
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onEntered: root.cursor = tile.index
                        onClicked: root.run(tile.modelData)
                    }
                }
            }
        }
    }
}
