import QtQuick

Window {
    id: window
    width: 160
    height: 100
    visible: true

    property int count: 0
    property bool checked: false
    property real ratio: 1.0
    property string message: ""

    Timer {
        interval: 1
        running: true
        onTriggered: {
            lispSmoke.trigger()
            window.close()
        }
    }
}
