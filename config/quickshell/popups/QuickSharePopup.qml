import QtQuick
import Quickshell
import qs.common
import qs.components
import qs.services

// Quick Share under the right island: visibility, incoming requests (PIN +
// accept/decline), transfers with progress, and nearby devices to send to.
// Discovery runs only while this card is open or files are staged.
Popup {
    id: root

    // Opened by code (incoming request, files staged from a script, IPC) the
    // card is sticky: no click-away grab, closed with ✕ or the bar chip.
    // Hyprland clears a focus grab that wasn't started by a click on the bar
    // right away, which would make a consent request flash and vanish.
    property bool sticky: false

    open: Ui.popup === "quickshare"
    onOpenChanged: if (!open) sticky = false
    onDismissed: Ui.close("quickshare")
    grab: !sticky
    ns: "quickshell-quickshare"
    cardWidth: 352
    spacing: 12

    Binding { target: QuickShare; property: "wantDiscovery"; value: root.open }
    Connections {
        target: QuickShare
        function onSurfaced() { root.sticky = true }
    }

    // ── header ─────────────────────────────────────────────────────────
    Item {
        width: parent.width
        height: 34

        Rectangle {
            id: tile
            width: 34
            height: 34
            radius: 9
            color: Theme.well
            Icon {
                anchors.centerIn: parent
                size: 16
                name: "share-2"
                color: !QuickShare.ready ? Theme.dim : QuickShare.visibility === "hidden" ? Theme.muted : Theme.peach
            }
        }

        Column {
            anchors.left: tile.right
            anchors.leftMargin: 12
            anchors.right: folder.left
            anchors.rightMargin: 10
            anchors.verticalCenter: parent.verticalCenter
            spacing: 1
            Label {
                text: "Quick Share"
                color: Theme.text
                font.pixelSize: Theme.fsMd
                font.weight: Font.DemiBold
            }
            Label {
                width: parent.width
                elide: Text.ElideRight
                text: !QuickShare.ready ? (QuickShare.lastError || "Iniciando…")
                    : QuickShare.visibility === "hidden" ? "Oculto  ·  só envio"
                    : (QuickShare.visibility === "temporary" ? "Visível por 1 min" : "Visível") + " como " + QuickShare.name
                color: QuickShare.ready ? Theme.muted : Theme.red
                font.pixelSize: Theme.fsXs
            }
        }

        Button {
            id: folder
            anchors.right: closeBtn.visible ? closeBtn.left : parent.right
            anchors.rightMargin: closeBtn.visible ? 6 : 0
            anchors.verticalCenter: parent.verticalCenter
            icon: "folder-open"
            text: "Recebidos"
            onClicked: {
                Quickshell.execDetached(["xdg-open", QuickShare.downloadDir])
                Ui.close("quickshare")
            }
        }

        Button {
            id: closeBtn
            visible: root.sticky
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            icon: "x"
            onClicked: Ui.close("quickshare")
        }
    }

    Segmented {
        model: [
            { key: "visible", label: "Visível", icon: "eye" },
            { key: "temporary", label: "1 min", icon: "history" },
            { key: "hidden", label: "Oculto", icon: "eye-off" }
        ]
        current: QuickShare.visibility
        onSelected: key => QuickShare.setVisibility(key)
    }

    // ── incoming requests ──────────────────────────────────────────────
    Repeater {
        model: QuickShare.requests

        delegate: Rectangle {
            id: req
            required property var modelData
            readonly property var t: modelData
            width: parent.width
            height: reqCol.implicitHeight + 24
            radius: 10
            color: Theme.peachSoft
            border.width: 1
            border.color: Theme.borderHover

            Column {
                id: reqCol
                x: 12
                y: 12
                width: parent.width - 24
                spacing: 10

                Item {
                    width: parent.width
                    height: 30

                    Icon {
                        id: reqIcon
                        anchors.verticalCenter: parent.verticalCenter
                        size: 18
                        name: QuickShare.deviceIcon(req.t.device)
                        color: Theme.peach
                    }
                    Column {
                        anchors.left: reqIcon.right
                        anchors.leftMargin: 10
                        anchors.right: pin.left
                        anchors.rightMargin: 8
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 1
                        Label {
                            width: parent.width
                            elide: Text.ElideRight
                            text: (req.t.from || "Dispositivo") + " quer enviar"
                            color: Theme.text
                            font.weight: Font.DemiBold
                        }
                        Label {
                            width: parent.width
                            elide: Text.ElideMiddle
                            text: QuickShare.summary(req.t) + (req.t.kind === "files" && req.t.total ? "  ·  " + QuickShare.size(req.t.total) : "")
                            color: Theme.muted
                            font.pixelSize: Theme.fsXs
                        }
                    }
                    Column {
                        id: pin
                        visible: !!req.t.pin
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        Caps { anchors.right: parent.right; text: "PIN" }
                        Label {
                            anchors.right: parent.right
                            text: req.t.pin || ""
                            color: Theme.peach
                            font.pixelSize: Theme.fsLg
                            font.weight: Font.DemiBold
                            font.letterSpacing: 1.5
                        }
                    }
                }

                // file names (up to 4) or the text preview
                Label {
                    visible: text !== ""
                    width: parent.width
                    wrapMode: Text.Wrap
                    maximumLineCount: 4
                    elide: Text.ElideRight
                    text: req.t.kind === "files" && req.t.files && req.t.files.length > 1
                        ? req.t.files.slice(0, 4).join("\n") + (req.t.files.length > 4 ? "\n+" + (req.t.files.length - 4) + " mais" : "")
                        : req.t.kind !== "files" ? (req.t.preview || "") : ""
                    color: Theme.soft
                    font.pixelSize: Theme.fsXs
                }

                Row {
                    anchors.right: parent.right
                    spacing: 6
                    Button { text: "Recusar"; icon: "x"; onClicked: QuickShare.decline(req.t.id) }
                    Button { text: "Aceitar"; icon: "check"; tone: "accent"; onClicked: QuickShare.accept(req.t.id) }
                }
            }
        }
    }

    // ── staged files waiting for a recipient ───────────────────────────
    Rectangle {
        visible: QuickShare.staged.length > 0
        width: parent.width
        height: 44
        radius: 10
        color: Theme.well

        Icon {
            id: stagedIcon
            x: 12
            anchors.verticalCenter: parent.verticalCenter
            size: 15
            name: "send"
            color: Theme.peach
        }
        Column {
            anchors.left: stagedIcon.right
            anchors.leftMargin: 10
            anchors.right: unstage.left
            anchors.rightMargin: 8
            anchors.verticalCenter: parent.verticalCenter
            spacing: 1
            Label {
                width: parent.width
                elide: Text.ElideMiddle
                text: QuickShare.staged.length === 1 ? QuickShare.staged[0].replace(/^.*\//, "")
                    : QuickShare.staged.length + " arquivos"
                color: Theme.text
                font.weight: Font.DemiBold
            }
            Label {
                text: "Escolha um dispositivo abaixo"
                color: Theme.muted
                font.pixelSize: Theme.fsXs
            }
        }
        Button {
            id: unstage
            anchors.right: parent.right
            anchors.rightMargin: 9
            anchors.verticalCenter: parent.verticalCenter
            icon: "x"
            text: "Cancelar"
            onClicked: QuickShare.unstage()
        }
    }

    // ── transfers (in progress + just ended); outbound ones show on their device row
    Column {
        visible: QuickShare.inbound.length > 0
        width: parent.width
        spacing: 4

        Caps { text: "Recebendo"; leftPadding: 2; bottomPadding: 4 }

        Repeater {
            model: QuickShare.inbound
            delegate: TransferRow {
                required property var modelData
                t: modelData
                icon: QuickShare.deviceIcon(modelData.device)
                title: modelData.from || "Dispositivo"
            }
        }
    }

    // ── nearby devices ─────────────────────────────────────────────────
    Column {
        width: parent.width
        spacing: 4

        Item {
            width: parent.width
            height: 14

            Caps { anchors.verticalCenter: parent.verticalCenter; text: "Por perto"; leftPadding: 2 }

            Icon {
                anchors.right: parent.right
                anchors.rightMargin: 4
                anchors.verticalCenter: parent.verticalCenter
                size: 12
                name: "loader-circle"
                color: Theme.muted
                visible: QuickShare.discovering
                RotationAnimation on rotation {
                    running: root.open && QuickShare.discovering
                    from: 0; to: 360
                    duration: 1100
                    loops: Animation.Infinite
                }
            }
        }

        Repeater {
            model: QuickShare.deviceList
            delegate: TransferRow {
                required property var modelData
                readonly property var tr: QuickShare.transferFor(modelData.id)
                t: tr && tr.dir === "out" ? tr : null
                icon: QuickShare.deviceIcon(modelData.kind)
                title: modelData.name
                idle: QuickShare.staged.length > 0 ? "Toque para enviar" : "Escolher arquivos…"
                clickable: !t || !QuickShare.busy(t.state)
                onActivated: QuickShare.sendTo(modelData)
            }
        }

        Label {
            visible: QuickShare.deviceList.length === 0
            width: parent.width
            leftPadding: 2
            topPadding: 2
            wrapMode: Text.Wrap
            text: !QuickShare.ready ? "Serviço parado"
                : "Procurando… no celular, abra o Quick Share para receber (visível para todos)."
            color: Theme.muted
            font.pixelSize: Theme.fsXs
        }
    }

    Button {
        visible: QuickShare.staged.length === 0
        anchors.right: parent.right
        icon: "file"
        text: "Enviar arquivos…"
        onClicked: QuickShare.pick(null)
    }

    // A device or transfer line: icon, name, status / progress, cancel while busy.
    component TransferRow: Item {
        id: row

        property var t: null                 // transfer event, if any
        property string icon: "smartphone"
        property string title: ""
        property string idle: ""             // status when there is no transfer
        property bool clickable: false
        signal activated()

        readonly property bool busy: !!t && QuickShare.busy(t.state)
        readonly property real frac: t && t.total ? Math.min(1, t.done / t.total) : 0
        readonly property string status: !t ? idle
            : t.state === "connecting" ? "Conectando…"
            : t.state === "waiting" ? "Aguardando aceite no outro aparelho…"
            : t.state === "consent" ? "Aguardando você"
            : t.state === "receiving" || t.state === "sending"
                ? Math.round(frac * 100) + "%  ·  " + QuickShare.size(t.done) + " de " + QuickShare.size(t.total)
            : t.state === "finished" ? (t.dir === "in" ? "Recebido: " : "Enviado: ") + QuickShare.summary(t)
            : t.state === "rejected" ? "Recusado"
            : t.state === "cancelled" ? "Cancelado"
            : "Desconectado"
        readonly property color tint: !t ? Theme.muted
            : t.state === "finished" ? Theme.mint
            : ["rejected", "cancelled", "disconnected"].includes(t.state) ? Theme.red
            : Theme.peach

        width: parent ? parent.width : 0
        height: 40

        Rectangle {
            anchors.fill: parent
            radius: 8
            color: mouse.pressed ? Theme.press : mouse.containsMouse ? Theme.hover : row.t ? Theme.well : "transparent"
            Behavior on color { ColorAnimation { duration: Theme.fast } }
        }

        Icon {
            id: rowIcon
            x: 10
            anchors.verticalCenter: parent.verticalCenter
            size: 15
            name: row.icon
            color: row.t ? row.tint : Theme.muted
        }

        Column {
            anchors.left: rowIcon.right
            anchors.leftMargin: 10
            anchors.right: cancelBtn.visible ? cancelBtn.left : parent.right
            anchors.rightMargin: 10
            anchors.verticalCenter: parent.verticalCenter
            spacing: 3

            Label {
                width: parent.width
                elide: Text.ElideRight
                text: row.title
                color: Theme.text
                font.weight: Font.DemiBold
            }
            Label {
                visible: text !== ""
                width: parent.width
                elide: Text.ElideMiddle
                text: row.status
                color: row.t ? row.tint : Theme.muted
                font.pixelSize: Theme.fsXs
            }
        }

        // progress hairline along the bottom edge
        Rectangle {
            visible: row.busy && row.t.total > 0
            x: 10
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 4
            width: parent.width - 20
            height: 2
            radius: 1
            color: Theme.divider
            Rectangle {
                width: Math.round(parent.width * row.frac)
                height: parent.height
                radius: 1
                color: Theme.peach
                Behavior on width { NumberAnimation { duration: 140 } }
            }
        }

        MouseArea {
            id: mouse
            anchors.fill: parent
            enabled: row.clickable
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: row.activated()
        }

        Icon {
            id: cancelBtn
            visible: row.busy && row.t.state !== "consent"
            anchors.right: parent.right
            anchors.rightMargin: 12
            anchors.verticalCenter: parent.verticalCenter
            size: 13
            name: "x"
            color: cancelMouse.containsMouse ? Theme.red : Theme.muted
            MouseArea {
                id: cancelMouse
                anchors.fill: parent
                anchors.margins: -6
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: QuickShare.cancel(row.t.id)
            }
        }
    }
}
