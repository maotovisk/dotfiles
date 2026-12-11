import QtQuick
import QtQuick.Effects
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Services.Pam
import Quickshell.Wayland
import qs.common
import qs.components
import qs.services

// Session lock (ext-session-lock-v1) with PAM auth (/etc/pam.d/hyprlock).
// The displays go off (DPMS) only while locked: after 30s with no input on
// the lock screen. Any motion/key turns them back on and restarts the 30s.
// Opened from the power menu ("Bloquear") or `qs ipc call lock activate`.
// There is deliberately no IPC unlock.
//
// If qs dies while locked, Hyprland shows its red "lockscreen died" screen.
// Recovery: switch to a TTY, `qs -d`, then `qs ipc call lock activate` from
// that TTY (misc.allow_session_lock_restore lets the new shell take over).
Scope {
    id: root

    property bool locked: false
    property bool leaving: false      // success: fade out, then release the lock
    property bool blanked: false
    property bool armed: false        // ignore jitter right after blanking
    property bool busy: false         // PAM in flight
    property bool sent: false
    property string password: ""
    property string status: ""
    property bool statusError: false
    property int shakes: 0            // bump to shake the field

    readonly property int armDelay: 450
    readonly property int idleBlank: 30000
    readonly property int moveThreshold: 6

    function activate() {
        if (locked)
            return
        Ui.close()
        password = ""
        status = ""
        statusError = false
        busy = false
        leaving = false
        blanked = false
        locked = true
        blankTimer.interval = idleBlank
        blankTimer.restart()
    }

    function blank() {
        if (!locked || leaving || busy)
            return
        armed = false
        armTimer.restart()
        password = ""
        if (!statusError)
            status = ""
        blanked = true
        Hyprland.dispatch("hl.dsp.dpms(false)")
    }

    function wake() {
        if (blanked)
            Hyprland.dispatch("hl.dsp.dpms(true)")
        blanked = false
    }

    // any user activity on a lock surface
    function poke() {
        if (!locked)
            return
        if (blanked)
            wake()
        blankTimer.interval = idleBlank
        blankTimer.restart()
    }

    function submit() {
        if (busy || leaving || password === "")
            return
        busy = true
        sent = false
        status = ""
        statusError = false
        if (!pam.start()) {
            busy = false
            fail("Não foi possível iniciar a autenticação")
        }
    }

    function fail(msg) {
        busy = false
        password = ""
        status = msg
        statusError = true
        shakes++
    }

    function key(e) {
        const wasBlank = blanked
        poke()
        e.accepted = true
        if (busy || leaving)
            return
        const k = e.key
        if (k === Qt.Key_Return || k === Qt.Key_Enter) {
            if (!wasBlank)
                submit()
        } else if (k === Qt.Key_Escape) {
            password = ""
        } else if (k === Qt.Key_Backspace) {
            password = (e.modifiers & Qt.ControlModifier) ? "" : password.slice(0, -1)
        } else if ((e.modifiers & Qt.ControlModifier) && k === Qt.Key_U) {
            password = ""
        } else if (e.text !== "" && !(e.modifiers & (Qt.ControlModifier | Qt.MetaModifier)) && e.text.charCodeAt(0) >= 32) {
            password += e.text
            if (statusError) {
                status = ""
                statusError = false
            }
        }
    }

    Connections {
        target: Ui
        function onLockRequested() { root.activate() }
    }

    Timer {
        id: blankTimer
        onTriggered: root.blank()
    }

    Timer {
        id: armTimer
        interval: root.armDelay
        onTriggered: root.armed = true
    }

    Timer {
        id: releaseTimer
        interval: Theme.med
        onTriggered: {
            root.locked = false
            root.leaving = false
            root.password = ""
        }
    }

    PamContext {
        id: pam
        config: "hyprlock"

        onResponseRequiredChanged: {
            if (!responseRequired)
                return
            // one secret per attempt; a second prompt (e.g. OTP) isn't supported
            if (root.sent) {
                abort()
                root.fail("Autenticação não suportada")
                return
            }
            root.sent = true
            respond(root.password)
        }
        onPamMessage: if (!responseRequired && message !== "") {
            root.status = message.trim()
            root.statusError = messageIsError
        }
        onCompleted: result => {
            if (result === PamResult.Success) {
                root.busy = false
                root.status = ""
                root.statusError = false
                root.wake()
                blankTimer.stop()
                root.leaving = true
                releaseTimer.restart()
            } else if (result === PamResult.MaxTries) {
                root.fail("Muitas tentativas — aguarde")
            } else {
                // keep a faillock notice if PAM sent one
                root.fail(root.statusError && root.status !== "" ? root.status : "Senha incorreta")
            }
        }
        onError: err => root.fail("Erro de autenticação: " + PamError.toString(err))
    }

    IpcHandler {
        target: "lock"

        function activate(): void { root.activate() }
        function state(): string { return JSON.stringify({ locked: root.locked, blanked: root.blanked, busy: root.busy }) }
    }

    WlSessionLock {
        id: lock
        locked: root.locked

        WlSessionLockSurface {
            id: surf

            readonly property bool primary: screen && screen.name === "DP-2"
            property var origin: null

            color: "#000000"

            // fade in on lock, out on success
            property real shown: 0
            Component.onCompleted: shown = Qt.binding(() => root.locked && !root.leaving ? 1 : 0)
            Behavior on shown {
                NumberAnimation {
                    duration: root.leaving ? Theme.med : Theme.slow
                    easing.type: root.leaving ? Easing.InCubic : Easing.OutCubic
                }
            }

            Item {
                id: scene
                anchors.fill: parent
                opacity: surf.shown

                Image {
                    id: wall
                    anchors.fill: parent
                    source: surf.screen ? Wallpapers.url(surf.screen.name) : ""
                    fillMode: Image.PreserveAspectCrop
                    asynchronous: true
                    sourceSize: Qt.size(Math.round(width / 2), Math.round(height / 2))
                    visible: false
                }
                MultiEffect {
                    anchors.fill: parent
                    source: wall
                    visible: wall.status === Image.Ready
                    blurEnabled: true
                    blur: 1
                    blurMax: 64
                    saturation: -0.2
                }
                Rectangle {
                    anchors.fill: parent
                    color: wall.status === Image.Ready ? "#A6000000" : Theme.bg
                }

                // clock + prompt, primary output only
                Column {
                    visible: surf.primary
                    anchors.centerIn: parent
                    anchors.verticalCenterOffset: -40 + 10 * (1 - surf.shown)
                    spacing: 0

                    Label {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: Time.time
                        color: Theme.text
                        font.pixelSize: 84
                        font.weight: Font.Medium
                        font.letterSpacing: -1.5
                        renderType: Text.QtRendering
                    }
                    Caps {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: Time.days[Time.now.getDay()] + " · " + Time.now.getDate() + " de " + Time.monthsLong[Time.now.getMonth()]
                        color: Theme.soft
                        font.pixelSize: Theme.fsSm
                    }

                    Item { width: 1; height: 36 }

                    Item {
                        id: field
                        anchors.horizontalCenter: parent.horizontalCenter
                        width: 300
                        height: 44

                        property real shakeX: 0
                        SequentialAnimation {
                            id: shake
                            NumberAnimation { target: field; property: "shakeX"; to: -8; duration: 45 }
                            NumberAnimation { target: field; property: "shakeX"; to: 7; duration: 70 }
                            NumberAnimation { target: field; property: "shakeX"; to: -4; duration: 60 }
                            NumberAnimation { target: field; property: "shakeX"; to: 0; duration: 50 }
                        }
                        Connections {
                            target: root
                            function onShakesChanged() { shake.restart() }
                        }

                        Item {
                            x: field.shakeX
                            width: parent.width
                            height: parent.height

                            Glass {
                                anchors.fill: parent
                                radius: Theme.popupR
                                color: Theme.panel
                                lit: root.password !== "" && !root.statusError
                                borderColor: root.statusError ? "#66FF8080" : lit ? Theme.borderHover : Theme.border
                            }

                            Icon {
                                id: lockIcon
                                x: 15
                                anchors.verticalCenter: parent.verticalCenter
                                name: root.busy ? "loader-circle" : "lock"
                                size: 15
                                color: root.statusError ? Theme.red : root.password !== "" ? Theme.peach : Theme.muted
                                RotationAnimation on rotation {
                                    running: root.busy
                                    from: 0; to: 360; duration: 900
                                    loops: Animation.Infinite
                                    onRunningChanged: if (!running) lockIcon.rotation = 0
                                }
                            }

                            Label {
                                anchors.left: lockIcon.right
                                anchors.leftMargin: 11
                                anchors.right: parent.right
                                anchors.rightMargin: 15
                                anchors.verticalCenter: parent.verticalCenter
                                clip: true
                                elide: Text.ElideLeft
                                text: root.password === "" ? "Senha" : "•".repeat(root.password.length)
                                color: root.password === "" ? Theme.dim : Theme.text
                                font.pixelSize: root.password === "" ? Theme.fsMd : Theme.fsLg
                                font.letterSpacing: root.password === "" ? 0.25 : 2
                            }
                        }
                    }

                    Item { width: 1; height: 12 }

                    Label {
                        anchors.horizontalCenter: parent.horizontalCenter
                        width: 300
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.WordWrap
                        text: root.status !== "" ? root.status
                            : root.busy ? "Verificando…" : "Enter para desbloquear"
                        color: root.statusError ? Theme.red : Theme.muted
                        font.pixelSize: Theme.fsXs
                    }
                }
            }

            // displays are off; keep the frame black while they come back
            Rectangle {
                anchors.fill: parent
                color: "#000000"
                opacity: root.blanked ? 1 : 0
                Behavior on opacity { NumberAnimation { duration: Theme.med } }
            }

            Item {
                anchors.fill: parent
                focus: true
                Keys.onPressed: e => root.key(e)
                Component.onCompleted: forceActiveFocus()

                MouseArea {
                    anchors.fill: parent
                    hoverEnabled: true
                    acceptedButtons: Qt.AllButtons
                    cursorShape: root.blanked ? Qt.BlankCursor : Qt.ArrowCursor

                    onEntered: surf.origin = { x: mouseX, y: mouseY }
                    onPositionChanged: e => {
                        if (root.blanked && !root.armed)
                            return
                        if (!surf.origin) {
                            surf.origin = { x: e.x, y: e.y }
                            return
                        }
                        if (Math.abs(e.x - surf.origin.x) > root.moveThreshold || Math.abs(e.y - surf.origin.y) > root.moveThreshold) {
                            surf.origin = { x: e.x, y: e.y }
                            root.poke()
                        }
                    }
                    onPressed: root.poke()
                    onWheel: root.poke()
                }
            }
        }
    }
}
