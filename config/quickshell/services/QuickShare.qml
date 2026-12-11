pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io

// Quick Share (Android Nearby Share) via ~/.local/bin/qs-quickshare, a Rust
// bridge over rqs_lib (source: ~/dotfiles/local/src/qs-quickshare). It speaks
// JSON lines: we write commands to its stdin, it prints events. The receiver
// is always on; discovery (finding devices to send to) runs only on demand.
Singleton {
    id: root

    readonly property string bin: Quickshell.env("HOME") + "/.local/bin/qs-quickshare"

    property bool ready: false
    property string name: ""                 // how phones see us (hostname)
    property string downloadDir: ""
    property bool discovering: false
    property string lastError: ""

    // "visible" | "temporary" (60 s) | "hidden" — persisted
    readonly property string visibility: live || adapter.visibility
    property string live: ""                 // temporary falls back to the stored mode

    property var devices: ({})               // id ("ip:port") → { id, name, kind }
    readonly property var deviceList: Object.values(devices).sort((a, b) => a.name.localeCompare(b.name))

    property var transfers: ({})             // id → last transfer event + { t, ended }
    readonly property var transferList: Object.values(transfers).sort((a, b) => b.t - a.t)
    readonly property var requests: transferList.filter(t => t.dir === "in" && t.state === "consent")
    readonly property var running: transferList.filter(t => busy(t.state))
    readonly property var inbound: transferList.filter(t => t.dir === "in" && t.state !== "consent")

    property var staged: []                  // absolute paths waiting for a recipient

    // discovery runs while someone wants it (the popup, a staged send)
    property bool wantDiscovery: false
    readonly property bool needDiscovery: ready && (wantDiscovery || staged.length > 0)
    onNeedDiscoveryChanged: cmd({ cmd: "discover", on: needDiscovery })

    readonly property string icon: requests.length > 0 ? "bell-ring"
        : running.length > 0 ? "arrow-down-to-line" : "share-2"

    // open the card from code (sticky: see QuickSharePopup)
    signal surfaced()
    function surface() {
        surfaced()
        Ui.popup = "quickshare"
    }

    function toggle() {
        if (Ui.popup === "quickshare") Ui.close("quickshare")
        else surface()
    }

    function busy(s) {
        return ["connecting", "consent", "waiting", "receiving", "sending"].includes(s)
    }

    function cmd(o) {
        if (proc.running)
            proc.write(JSON.stringify(o) + "\n")
    }

    function accept(id) { cmd({ cmd: "accept", id: id }) }
    function decline(id) { cmd({ cmd: "decline", id: id }) }
    function cancel(id) { cmd({ cmd: "cancel", id: id }) }

    function setVisibility(v) {
        if (v !== "temporary")
            adapter.visibility = v
        live = v === "temporary" ? v : ""
        cmd({ cmd: "visibility", value: v })
    }

    // queue files and open the picker so the user can choose a device
    function stage(paths) {
        const files = paths.map(p => p.replace(/^file:\/\//, "")).filter(p => p.startsWith("/"))
        if (!files.length)
            return
        staged = files
        root.surface()
    }

    function unstage() { staged = [] }

    function sendTo(device) {
        if (!staged.length) {
            pick(device)
            return
        }
        cmd({ cmd: "send", to: device.id, name: device.name, files: staged })
        staged = []
    }

    // file chooser for a device clicked with nothing staged
    property var pickFor: null
    function pick(device) {
        pickFor = device ?? null
        picker.running = true
    }

    function device(id) { return devices[id] ?? null }
    function transferFor(id) { return transfers[id] ?? null }

    function deviceIcon(kind) {
        return kind === "laptop" ? "laptop" : kind === "tablet" ? "tablet" : "smartphone"
    }

    function size(b) {
        if (!b) return "0 B"
        const u = ["B", "KB", "MB", "GB"]
        const i = Math.min(u.length - 1, Math.floor(Math.log(b) / Math.log(1024)))
        return (b / Math.pow(1024, i)).toFixed(i ? 1 : 0).replace(".", ",") + " " + u[i]
    }

    function summary(t) {
        if (t.kind === "files" && t.files)
            return t.files.length === 1 ? t.files[0] : t.files.length + " arquivos"
        if (t.kind === "url") return "Link"
        if (t.kind === "wifi") return "Rede Wi-Fi"
        return "Texto"
    }

    function notify(summary, body, icon) {
        Quickshell.execDetached(["notify-send", "-a", "Quick Share", "-i", icon || "send-to", summary, body || ""])
    }

    // clicking the notification (its "default" action) runs `then` with $1 = arg
    function notifyAction(summary, body, label, then, arg) {
        Quickshell.execDetached(["sh", "-c",
            '[ "$(notify-send -a "Quick Share" -i send-to -A default="$3" "$4" "$5")" = default ] && ' + then,
            "sh", arg, "", label, summary, body])
    }

    function ext(p) {
        const m = /\.([^./]+)$/.exec(p)
        return m ? m[1].toLowerCase() : ""
    }
    function isImage(p) { return ["png", "jpg", "jpeg", "webp", "gif", "bmp", "avif", "tif", "tiff"].includes(ext(p)) }
    function isVideo(p) { return ["mp4", "mov", "mkv", "webm", "3gp", "avi", "m4v"].includes(ext(p)) }
    function fileIcon(p) {
        const e = ext(p)
        return isImage(p) ? "image-x-generic" : isVideo(p) ? "video-x-generic"
            : ["mp3", "ogg", "opus", "m4a", "flac", "wav", "aac"].includes(e) ? "audio-x-generic"
            : e === "pdf" ? "application-pdf"
            : e === "apk" ? "application-vnd.android.package-archive"
            : ["zip", "7z", "rar", "tar", "gz", "xz", "zst"].includes(e) ? "package-x-generic"
            : "text-x-generic"
    }

    // Received files → a notification in our own stack (we are the server).
    // Click opens the file (or, for several, shows them selected in the file
    // manager); "Mostrar na pasta" selects it via FileManager1. The card gets
    // a big preview through the x-qs-preview hint (see NotificationCard):
    // the photo itself, or a frame grabbed from a video.
    readonly property string receivedScript: `
        items="$8" folder="$9"          # positional args are shadowed inside show()
        prev=""
        case "$6" in
          image) prev="$5" ;;
          video)
            mkdir -p "$(dirname "$7")"
            ffmpeg -nostdin -loglevel error -y -ss 1 -i "$5" -frames:v 1 -vf scale=640:-2 "$7" 2>/dev/null
            [ -s "$7" ] || ffmpeg -nostdin -loglevel error -y -i "$5" -frames:v 1 -vf scale=640:-2 "$7" 2>/dev/null
            [ -s "$7" ] && prev="$7" ;;
        esac
        show() {
          gdbus call --session --dest org.freedesktop.FileManager1 --object-path /org/freedesktop/FileManager1 \\
            --method org.freedesktop.FileManager1.ShowItems "$items" "" >/dev/null 2>&1 || xdg-open "$folder"
        }
        a=$(notify-send -a "Quick Share" -i "$2" -h "string:x-qs-preview:$prev" \\
              -A default=Abrir -A show="Mostrar na pasta" "$3" "$4")
        case "$a" in
          default) if [ -n "$1" ]; then xdg-open "$1"; else show; fi ;;
          show) show ;;
        esac
        [ "$prev" = "$7" ] && rm -f "$7"
    `

    function notifyReceived(t, who) {
        const paths = t.paths && t.paths.length ? t.paths : (t.files || []).map(f => downloadDir + "/" + f)
        if (!paths.length)
            return
        const one = paths.length === 1
        // body is rendered as StyledText: escape, and keep it to one line
        const base = p => p.replace(/^.*\//, "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
        const visual = paths.find(p => isImage(p) || isVideo(p)) ?? ""
        const uris = "[" + paths.map(p => JSON.stringify("file://" + p.split("/").map(encodeURIComponent).join("/"))).join(", ") + "]"
        const body = one ? base(paths[0]) + "  ·  " + size(t.total)
            : paths.length + " arquivos  ·  " + size(t.total) + "  —  " + paths.slice(0, 3).map(base).join(", ") + (paths.length > 3 ? "…" : "")

        Quickshell.execDetached(["sh", "-c", receivedScript, "sh",
            one ? paths[0] : "",                                        // $1 open on click ("" → show all)
            one ? fileIcon(paths[0]) : "folder-download",               // $2
            "Recebido de " + who,                                       // $3
            body,                                                       // $4
            visual,                                                     // $5
            !visual ? "" : isImage(visual) ? "image" : "video",         // $6
            Quickshell.cachePath("quickshare/" + Date.now() + ".jpg"),  // $7 video frame
            uris,                                                       // $8 ShowItems
            downloadDir])                                               // $9 fallback folder
    }

    function finished(t) {
        const who = t.from || device(t.id)?.name || "dispositivo"
        if (t.dir === "out") {
            notify("Enviado para " + who, summary(t))
            return
        }
        if (t.kind === "files") {
            notifyReceived(t, who)
        } else if (t.kind === "url" && t.text) {
            Quickshell.execDetached(["wl-copy", t.text])
            notifyAction("Link de " + who, t.text, "Abrir", 'xdg-open "$1"', t.text)
        } else if (t.kind === "wifi") {
            if (t.password)
                Quickshell.execDetached(["wl-copy", t.password])
            notify("Wi-Fi de " + who, (t.ssid || "") + (t.password ? " · senha copiada" : ""), "network-wireless")
        } else if (t.text) {
            Quickshell.execDetached(["wl-copy", t.text])
            notify("Texto de " + who + " copiado", t.text.slice(0, 200))
        }
    }

    function onEvent(e) {
        switch (e.ev) {
        case "ready":
            ready = true
            name = e.name
            downloadDir = e.download
            if (live)
                cmd({ cmd: "visibility", value: live })
            if (needDiscovery)
                cmd({ cmd: "discover", on: true })
            break
        case "download":
            downloadDir = e.path
            break
        case "visibility":
            break
        case "discovery":
            discovering = e.on
            if (!e.on)
                devices = ({})
            break
        case "device": {
            const all = Object.assign({}, devices)
            all[e.id] = { id: e.id, name: e.name, kind: e.kind }
            devices = all
            break
        }
        case "device_gone": {
            const all = Object.assign({}, devices)
            delete all[e.id]
            devices = all
            break
        }
        case "transfer": {
            const prev = transfers[e.id]
            const t = Object.assign({}, prev ?? {}, e, { t: prev ? prev.t : Date.now() })
            // a reused id (same phone sending again) starts a fresh entry
            if (prev && prev.ended && busy(e.state))
                Object.assign(t, { t: Date.now(), ended: 0 })
            if (!busy(e.state) && !t.ended) {
                t.ended = Date.now()
                if (e.state === "finished")
                    finished(t)
            }
            const all = Object.assign({}, transfers)
            all[e.id] = t
            transfers = all
            // a phone asking for consent brings the card up
            if (e.state === "consent" && !(prev && prev.state === "consent"))
                root.surface()
            break
        }
        case "error":
            lastError = e.msg
            console.warn("quickshare:", e.msg)
            break
        }
    }

    // finished/failed transfers linger a little so the outcome is visible
    Timer {
        running: root.transferList.some(t => t.ended)
        interval: 1000
        repeat: true
        onTriggered: {
            const now = Date.now()
            const all = {}
            let changed = false
            for (const k in root.transfers) {
                const t = root.transfers[k]
                if (t.ended && now - t.ended > 8000) changed = true
                else all[k] = t
            }
            if (changed)
                root.transfers = all
        }
    }

    Timer {
        // temporary visibility lasts 60 s in rqs_lib; mirror that
        running: root.live === "temporary"
        interval: 60000
        // rqs_lib just unregisters at the end; put the stored mode back explicitly
        onTriggered: root.setVisibility(adapter.visibility)
    }

    Process {
        id: proc
        running: store.loaded
        command: [root.bin, "--visibility", adapter.visibility]
        stdinEnabled: true
        stdout: SplitParser {
            onRead: line => {
                let e
                try { e = JSON.parse(line) } catch (err) { return }
                root.onEvent(e)
            }
        }
        stderr: SplitParser {
            onRead: line => console.warn("qs-quickshare:", line)
        }
        onExited: code => {
            root.ready = false
            root.discovering = false
            root.devices = ({})
            // any exit (crash, kill, a reinstall via `pkill -x qs-quickshare`) → come back
            restart.start()
        }
    }

    Timer {
        id: restart
        interval: 3000
        onTriggered: proc.running = true
    }

    Process {
        id: picker
        command: ["zenity", "--file-selection", "--multiple", "--separator=\n", "--title=Enviar via Quick Share"]
        stdout: StdioCollector {
            onStreamFinished: {
                const files = text.split("\n").filter(l => l.startsWith("/"))
                if (!files.length)
                    return
                if (root.pickFor) {
                    root.cmd({ cmd: "send", to: root.pickFor.id, name: root.pickFor.name, files: files })
                    root.surface()
                } else {
                    root.stage(files)
                }
            }
        }
    }

    // ── persistence: ~/.local/state/quickshell/…/quickshare.json ───────
    FileView {
        id: store
        property bool loaded: false
        path: Quickshell.statePath("quickshare.json")
        onLoaded: loaded = true
        onLoadFailed: err => {
            if (err === FileViewError.FileNotFound)
                writeAdapter()
            loaded = true
        }
        onAdapterUpdated: writeAdapter()

        JsonAdapter {
            id: adapter
            property string visibility: "visible"
        }
    }
}
