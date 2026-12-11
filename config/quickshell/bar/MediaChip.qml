import QtQuick
import qs.common
import qs.components
import qs.services

// Now playing: title (dims when paused).
// L: player popout, M: play/pause, R: next.
Chip {
    id: root

    visible: Media.hasTrack
    highlighted: Ui.popup === "player"

    onClicked: m => {
        if (m.button === Qt.RightButton) Media.player.next()
        else if (m.button === Qt.MiddleButton) Media.player.togglePlaying()
        else Ui.toggle("player")
    }

    Label {
        anchors.verticalCenter: parent.verticalCenter
        width: Math.min(implicitWidth, 200)
        elide: Text.ElideRight
        text: Media.player ? Media.player.trackTitle + (Media.player.trackArtist ? "  ·  " + Media.player.trackArtist : "") : ""
        color: Media.playing ? Theme.soft : Theme.muted
    }
}
