import QtQuick
import "../../ui/Theme.js" as Theme
import "../../ui"

Rectangle {
  id: root
  objectName: "voiceDictationIndicator"
  visible: opacity > 0

  required property var controller
  readonly property bool recording: controller.recording
  readonly property color accent: Theme.action

  implicitWidth: Theme.barSize(140)
  implicitHeight: Theme.barSize(36)
  radius: Theme.barSize(18)
  color: Theme.background

  VoiceWaveform {
    objectName: "dictationWaveform"
    sizeScale: Theme.barScale
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.margins: Theme.barSize(10)
    anchors.verticalCenter: parent.verticalCenter
    height: Theme.barSize(22)
    spectrumLevels: active ? root.controller.spectrumLevels || [] : []
    speechDetected: active && root.controller.speechDetected
    accent: root.accent
    active: visible
    visible: root.recording
  }

  Row {
    anchors.centerIn: parent
    spacing: Theme.barSize(10)
    visible: !root.recording

    Icon {
      objectName: "transcriptionSpinner"
      anchors.verticalCenter: parent.verticalCenter
      name: "loader-circle"; spinning: true
      color: root.accent
      size: Theme.barSize(17)
    }

    Text {
      anchors.verticalCenter: parent.verticalCenter
      text: "Transcription…"
      color: root.accent
      font.family: "Ubuntu Nerd Font"
      font.pixelSize: Theme.barSize(14)
      font.bold: true
    }
  }
}
