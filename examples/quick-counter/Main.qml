import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

ApplicationWindow {
    id: window
    width: 360
    height: 220
    visible: true
    title: qsTr("Lisp Counter")

    property int count: 0

    ColumnLayout {
        anchors.centerIn: parent
        spacing: 16

        Label {
            Layout.alignment: Qt.AlignHCenter
            text: qsTr("Count: %1").arg(window.count)
            font.pixelSize: 28
        }

        RowLayout {
            Button {
                text: qsTr("Add one")
                onClicked: lispIncrement.trigger()
            }

            Button {
                text: qsTr("Reset")
                onClicked: lispReset.trigger()
            }
        }
    }
}
