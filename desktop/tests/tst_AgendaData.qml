import Quickshell
import QtQuick
import QtTest

ShellRoot {
  id: root
  property var agenda: null
  Component.onCompleted: {
    const component = Qt.createComponent("file://" + Quickshell.shellDir + "/../features/calendar/AgendaData.qml");
    if (component.status !== Component.Ready) {
      console.error(component.errorString()); Qt.exit(1); return;
    }
    agenda = component.createObject(root, {autoRefresh: false, command: ["false"]});
  }
  TestResult { id: results }
  TestCase {
    name: "AgendaData"
    when: root.agenda !== null
    function cleanupTestCase() {
      console.log("AgendaData: " + results.passCount + " passed, " + results.failCount + " failed");
      Qt.exit(results.failCount > 0 ? 1 : 0);
    }
    function cleanup() {
      if (results.failed) console.error("FAILED", qtest_results.functionName);
    }
    function init() {
      root.agenda.snapshot = null;
      root.agenda.status = "";
      root.agenda.lastError = "";
    }
    function data() {
      return {version: 1, updatedAt: 1, from: "2026-10-01", to: "2027-07-01",
        days: {"2026-12-05": [{kind: "event", title: "Dentiste", color: "#dc2127", start: "14:30", end: "15:00"}]},
        undated: [{kind: "task", title: "Un jour"}]};
    }
    function test_ok_report() {
      root.agenda.applyReport(JSON.stringify({state: "ok", stale: false, data: data()}));
      compare(root.agenda.status, "ok");
      compare(root.agenda.days["2026-12-05"][0].title, "Dentiste");
      compare(root.agenda.undated.length, 1);
    }
    function test_auth_keeps_cached_snapshot_and_message() {
      root.agenda.applyReport(JSON.stringify({state: "auth", stale: true, error: "Agenda Google non connecté", data: data()}));
      compare(root.agenda.status, "auth");
      compare(root.agenda.lastError, "Agenda Google non connecté");
      verify(root.agenda.snapshot !== null);
      root.agenda.applyReport(JSON.stringify({state: "auth", stale: false, data: null}));
      compare(root.agenda.snapshot, null);
      compare(Object.keys(root.agenda.days).length, 0);
    }
    function test_invalid_reports() {
      root.agenda.applyReport(JSON.stringify({state: "ok", stale: false, data: data()}));
      for (const line of ["not json", JSON.stringify({state: "weird", data: null}),
          JSON.stringify({state: "ok", data: {version: 2, days: {}, undated: []}}),
          JSON.stringify({state: "ok", data: {version: 1, days: [], undated: []}})]) {
        root.agenda.applyReport(line);
        compare(root.agenda.status, "error");
        compare(root.agenda.lastError, "Agenda indisponible");
      }
      // A bad line never wipes the last good agenda.
      compare(root.agenda.days["2026-12-05"].length, 1);
    }
    function test_failed_process_reports_error() {
      root.agenda.lastAttempt = 0;
      root.agenda.refresh();
      verify(root.agenda.lastAttempt > 0);
      tryCompare(root.agenda, "status", "error", 5000);
      tryCompare(root.agenda, "loading", false, 5000);
      // Coalesced: a second request within a minute does not start the helper again.
      root.agenda.status = "";
      root.agenda.refresh();
      verify(!root.agenda.loading);
      compare(root.agenda.status, "");
    }
  }
}
