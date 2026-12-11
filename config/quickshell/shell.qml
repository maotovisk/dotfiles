//@ pragma UseQApplication
import QtQuick
import Quickshell
import Quickshell.Io
import qs.services
import "bar"
import "popups"
import "dock"

// Vesper Islands. Everything lives on the primary display.
ShellRoot {
    id: shell

    readonly property var screen: Quickshell.screens.find(s => s.name === "DP-2") ?? Quickshell.screens[0]

    Bar { screen: shell.screen }

    VolumeCenter { screen: shell.screen }
    NetworkPopup { screen: shell.screen }
    NotificationCenter { screen: shell.screen }
    CalendarPopup { screen: shell.screen }
    WeatherPopup { screen: shell.screen }
    PlayerPopup { screen: shell.screen }
    SysMonitor { screen: shell.screen }
    Overview { screen: shell.screen }
    SharePicker { screen: shell.screen }
    PowerMenu { screen: shell.screen }
    QuickSharePopup { screen: shell.screen }
    Toasts { screen: shell.screen }
    DockPanel { screen: shell.screen }
    LockScreen {}

    // services that should start with the shell, not on first use
    Component.onCompleted: [Notifs.count, Weather.ready, Stats.cpu, QuickShare.ready]

    IpcHandler {
        target: "shell"

        function toggleVolume(): void { Ui.toggleTab("volume", "output") }
        function toggleVolumeInput(): void { Ui.toggleTab("volume", "input") }
        function toggleNetwork(): void { Ui.toggleTab("network", "wifi") }
        function toggleBluetooth(): void { Ui.toggleTab("network", "bluetooth") }
        function toggleCalendar(): void { Ui.toggle("calendar") }
        function showCalendar(): void { Ui.popup = "calendar" }
        function hideCalendar(): void { Ui.close("calendar") }
        function toggleWeather(): void { Ui.toggle("weather") }
        function toggleOverview(): void { Ui.toggle("overview") }
        function togglePower(): void { Ui.toggle("power") }
        function togglePlayer(): void { Ui.toggle("player") }
        function toggleSysmon(): void { Ui.toggle("sysmon") }
        function closeAll(): void { Ui.close() }
        function state(): string { return JSON.stringify({ popup: Ui.popup, volumeTab: Ui.volumeTab, networkTab: Ui.networkTab, wsHovered: Ui.wsHovered }) }
    }

    IpcHandler {
        target: "quickshare"

        function toggle(): void { QuickShare.toggle() }
        // one or more absolute paths / file:// URIs, newline-separated
        function send(paths: string): void { QuickShare.stage(paths.split("\n").filter(p => p)) }
        function visibility(value: string): void { QuickShare.setVisibility(value) }
        // oldest pending request
        function accept(): void { if (QuickShare.requests.length) QuickShare.accept(QuickShare.requests[QuickShare.requests.length - 1].id) }
        function decline(): void { if (QuickShare.requests.length) QuickShare.decline(QuickShare.requests[QuickShare.requests.length - 1].id) }
        function state(): string {
            return JSON.stringify({ ready: QuickShare.ready, name: QuickShare.name, visibility: QuickShare.visibility,
                discovering: QuickShare.discovering, devices: QuickShare.deviceList, transfers: QuickShare.transferList,
                staged: QuickShare.staged, error: QuickShare.lastError })
        }
    }

    IpcHandler {
        target: "notifications"

        function toggleCenter(): void { Ui.toggle("notifs") }
        function showCenter(): void { Ui.popup = "notifs" }
        function hideCenter(): void { Ui.close("notifs") }
        function toggleDnd(): void { Notifs.dnd = !Notifs.dnd }
        function clear(): void { Notifs.clearAnimated() }
        function trackedCount(): int { return Notifs.count }
        function popupCount(): int { return Notifs.toasts.length }
        function dndState(): bool { return Notifs.dnd }
    }
}
