import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import "../"

// Voice dictation: records the microphone in chunks, sends them to dictation.sh and shows a
// small pill at the bottom of the screen while it works. Created on first use
// by Shell.qml and idle (no processes) between dictations.
PanelWindow {
    id: root

    // idle | recording | processing | done | error
    property string phase: "idle"
    property string mode: "type"
    property string message: ""
    property int elapsed: 0
    property real level: 0
    property bool paused: false
    property bool silent: false

    // Recording is cut into chunks at pauses (see dictation_chunker.py) and
    // each chunk is transcribed while you keep talking, so there is no limit
    // on how long a dictation can be.
    property var queue: []
    property var texts: []
    property bool busy: false
    property bool ended: true
    property int failed: 0
    property string lastError: ""
    readonly property string chunkDir: Caching.getRunDir("dictation") + "/chunks"
    readonly property string scriptDir: Caching.ghostDir + "/scripts"

    function s(v) { return (typeof Scaler !== "undefined") ? Scaler.s(v) : v; }

    function toggle(newMode) {
        if (root.phase === "recording") {
            root.stop();
        } else if (root.phase !== "processing") {
            root.start(newMode === "journal" ? "journal" : "type");
        }
    }

    function start(newMode) {
        root.mode = newMode;
        root.elapsed = 0;
        root.level = 0;
        root.message = "";
        root.paused = false;
        root.silent = false;
        root.queue = [];
        root.texts = [];
        root.failed = 0;
        root.lastError = "";
        root.busy = false;
        root.ended = false;
        root.phase = "recording";
        hideTimer.stop();
        chunker.running = true;
        Sounds.playSfx("reusables/toggle/sfx.wav", 0.6);
    }

    function stop() {
        if (root.phase !== "recording") return;
        root.phase = "processing";
        root.paused = false;
        // The chunker flushes the last chunk and prints END
        chunker.signal(2);
    }

    function togglePause() {
        if (root.phase !== "recording") return;
        root.paused = !root.paused;
        chunker.signal(10);
    }

    function cancel() {
        if (root.phase !== "recording" && root.phase !== "processing") return;
        root.queue = [];
        root.texts = [];
        root.ended = true;
        chunker.signal(2);
        chunkProc.running = false;
        typer.running = false;
        journalProc.running = false;
        root.busy = false;
        root.phase = "idle";
    }

    function finish(phase, msg) {
        root.phase = phase;
        root.message = msg;
        hideTimer.interval = phase === "error" ? 4000 : 2200;
        hideTimer.restart();
    }

    function pump() {
        if (root.busy || root.queue.length === 0 || root.phase === "idle") return;
        root.busy = true;
        let q = root.queue.slice();
        chunkProc.path = q.shift();
        root.queue = q;
        chunkProc.running = true;
    }

    function maybeFinish() {
        if (!root.ended || root.busy || root.queue.length > 0) return;
        if (root.phase !== "processing" && root.phase !== "recording") return;
        if (root.texts.length === 0) {
            if (root.lastError) root.finish("error", root.lastError);
            else if (root.silent) root.finish("error", "Microfone sem sinal");
            else if (root.phase === "recording") root.finish("error", "Não consegui acessar o microfone");
            else root.finish("error", "Não entendi nada, tente de novo");
            return;
        }
        root.phase = "processing";
        if (root.mode === "journal") {
            journalProc.running = true;
        } else {
            // Everything is pasted at once, only after you stop
            typer.text = root.texts.join(" ");
            typer.running = true;
        }
    }

    Process {
        id: chunker
        command: ["python3", "-I", root.scriptDir + "/dictation_chunker.py", root.chunkDir]
        stdout: SplitParser {
            onRead: line => {
                if (line.startsWith("LEVEL ")) {
                    root.level = parseFloat(line.substring(6)) || 0;
                } else if (line.startsWith("CHUNK ")) {
                    root.queue = root.queue.concat([line.substring(6)]);
                    root.pump();
                } else if (line === "SILENT") {
                    root.silent = true;
                } else if (line === "MUTED") {
                    root.ended = true;
                    root.finish("error", "Microfone mudo");
                } else if (line === "END") {
                    root.ended = true;
                    root.maybeFinish();
                }
            }
        }
        onExited: {
            if (!root.ended) { root.ended = true; root.maybeFinish(); }
        }
    }

    // Transcribes one chunk (nothing is typed until you stop)
    Process {
        id: chunkProc
        property string path: ""
        command: ["bash", root.scriptDir + "/dictation.sh", "chunk", path, root.texts.join(" ").slice(-300)]
        stdout: StdioCollector { id: chunkOut }
        stderr: StdioCollector { id: chunkErr }
        onExited: (code, status) => {
            if (root.phase === "idle") return;
            let t = chunkOut.text.trim();
            if (code !== 0) {
                root.failed++;
                root.lastError = chunkErr.text.trim().split("\n").pop() || "Falha no ditado";
            } else if (t.length > 0) {
                root.texts = root.texts.concat([t]);
            }
            root.busy = false;
            root.pump();
            root.maybeFinish();
        }
    }

    Process {
        id: typer
        property string text: ""
        command: ["bash", root.scriptDir + "/dictation.sh", "type"]
        environment: ({ GHOST_DICTATION_TEXT: typer.text })
        onExited: {
            if (root.phase === "idle") return;
            let t = typer.text;
            let msg = root.failed > 0 ? root.failed + " trecho(s) falharam" : (t.length > 60 ? t.substring(0, 60) + "…" : t);
            root.finish(root.failed > 0 ? "error" : "done", msg);
        }
    }

    Process {
        id: journalProc
        command: ["bash", root.scriptDir + "/dictation.sh", "journal"]
        environment: ({ GHOST_DICTATION_TEXT: root.texts.join("\n") })
        stderr: StdioCollector { id: journalErr }
        onExited: (code, status) => {
            if (root.phase === "idle") return;
            if (code === 0) root.finish(root.failed > 0 ? "error" : "done", root.failed > 0 ? "Salvo, mas " + root.failed + " trecho(s) falharam" : "Salvo no diário");
            else root.finish("error", journalErr.text.trim().split("\n").pop() || "Falha ao salvar no diário");
        }
    }

    Timer {
        interval: 1000
        repeat: true
        running: root.phase === "recording" && !root.paused
        onTriggered: root.elapsed++
    }

    Timer {
        id: hideTimer
        onTriggered: root.phase = "idle"
    }

    // ── Window ────────────────────────────────────────────────
    visible: root.phase !== "idle" || pill.opacity > 0.01
    WlrLayershell.namespace: "ghost-dictation"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
    exclusionMode: ExclusionMode.Ignore
    color: "transparent"
    anchors.bottom: true
    margins.bottom: s(48)
    implicitWidth: pill.width + s(8)
    implicitHeight: pill.height + s(8)

    readonly property color accent: root.phase === "error" ? ThemeBackend.red
        : root.phase === "done" ? ThemeBackend.green
        : root.phase === "processing" ? ThemeBackend.yellow
        : ThemeBackend.red

    Rectangle {
        id: pill
        anchors.centerIn: parent
        height: s(40)
        width: row.implicitWidth + s(32)
        radius: height / 2
        color: ThemeBackend.base
        border.width: 1
        border.color: Qt.alpha(root.accent, 0.6)
        opacity: root.phase === "idle" ? 0 : 1
        scale: root.phase === "idle" ? 0.9 : 1
        Behavior on opacity { NumberAnimation { duration: 180 } }
        Behavior on scale { NumberAnimation { duration: 180; easing.type: Easing.OutBack } }
        Behavior on width { NumberAnimation { duration: 160; easing.type: Easing.OutCubic } }

        Row {
            id: row
            anchors.centerIn: parent
            spacing: s(10)

            Rectangle {
                id: dot
                anchors.verticalCenter: parent.verticalCenter
                width: s(10); height: width; radius: width / 2
                color: root.accent
                SequentialAnimation on opacity {
                    running: root.phase === "recording" || root.phase === "processing"
                    loops: Animation.Infinite
                    onRunningChanged: if (!running) dot.opacity = 1
                    NumberAnimation { to: 0.25; duration: 600 }
                    NumberAnimation { to: 1; duration: 600 }
                }
            }

            Text {
                anchors.verticalCenter: parent.verticalCenter
                color: ThemeBackend.text
                font.family: ThemeBackend.fontFamily
                font.pixelSize: s(14)
                text: {
                    if (root.phase === "recording") {
                        if (root.paused) return "Pausado";
                        if (root.silent) return "Sem sinal do microfone";
                        let mm = Math.floor(root.elapsed / 60), ss = root.elapsed % 60;
                        return (root.mode === "journal" ? "Diário  " : "Ditando  ") + mm + ":" + (ss < 10 ? "0" : "") + ss;
                    }
                    if (root.phase === "processing") return root.mode === "journal" ? "Organizando…" : "Transcrevendo…";
                    return root.message;
                }
            }

            // Live input level
            Rectangle {
                visible: root.phase === "recording" && !root.paused
                anchors.verticalCenter: parent.verticalCenter
                width: s(36); height: s(4); radius: height / 2
                color: Qt.alpha(ThemeBackend.text, 0.15)
                Rectangle {
                    height: parent.height; radius: height / 2
                    width: parent.width * Math.min(1, root.level)
                    color: root.silent ? ThemeBackend.yellow : root.accent
                    Behavior on width { NumberAnimation { duration: 90 } }
                }
            }
        }
    }
}
