import Quickshell
import Quickshell.Io
import QtQuick

// Read-only Google Calendar and Google Tasks feed from quickshell-agenda.
Scope {
  id: root

  property list<string> command: ["quickshell-agenda"]
  property bool autoRefresh: true
  property var snapshot: null
  // "ok", "auth" (login needed), "error" (offline/refused) or "" before the first report.
  property string status: ""
  property string lastError: ""
  property real lastAttempt: 0
  property bool receivedReport: false
  readonly property bool loading: agendaProcess.running
  readonly property var days: snapshot?.days ?? ({})
  readonly property var undated: snapshot?.undated ?? []

  function applyReport(line) {
    try {
      const report = JSON.parse(line);
      if (!["ok", "auth", "error"].includes(report.state) || !("data" in report))
        throw new Error("Invalid agenda report");
      const data = report.data;
      if (data !== null && (data.version !== 1 || typeof data.days !== "object"
          || data.days === null || Array.isArray(data.days) || !Array.isArray(data.undated)))
        throw new Error("Invalid agenda snapshot");
      snapshot = data;
      status = report.state;
      lastError = typeof report.error === "string" ? report.error : "";
      receivedReport = true;
    } catch (error) {
      status = "error";
      lastError = "Agenda indisponible";
      console.warn("Unable to parse agenda data:", error);
    }
  }

  function refresh() {
    // Coalesce panel openings and timer ticks, including when offline.
    if (!agendaProcess.running && Date.now() - lastAttempt >= 60000) {
      // The process starts asynchronously: stamp the attempt now.
      lastAttempt = Date.now();
      agendaProcess.running = true;
    }
  }

  Process {
    id: agendaProcess
    command: root.command
    running: root.autoRefresh
    onRunningChanged: {
      if (running) {
        root.lastAttempt = Date.now();
        root.receivedReport = false;
      }
    }
    stdout: SplitParser { onRead: data => root.applyReport(data) }
    onExited: exitCode => {
      if (exitCode !== 0 || !root.receivedReport) {
        root.status = "error";
        root.lastError = "Agenda indisponible";
      }
    }
  }

  Timer {
    interval: 600000
    running: root.autoRefresh
    repeat: true
    onTriggered: root.refresh()
  }
}
