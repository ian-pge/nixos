import Quickshell
import QtQuick

// Presentation state only: fed by the two existing persistent Rust streams.
Scope {
  id: root
  property var system: null
  property var gpu: null
  property var usbDevices: []
  property var hidppBatteries: []
  property real systemUpdatedAt: 0
  property real gpuUpdatedAt: 0
  property real now: clock.date.getTime()
  property bool topRequested: false
  property int topGeneration: 0
  readonly property int topRequestId: topRequested ? topGeneration : 0
  property var processTop: null
  property var gpuTop: null
  property real processTopUpdatedAt: 0
  property real gpuTopUpdatedAt: 0
  readonly property bool processTopFresh: topRequested && processTop !== null && now - processTopUpdatedAt <= 5000
  readonly property bool gpuTopFresh: topRequested && gpuTop !== null && now - gpuTopUpdatedAt <= 5000
  readonly property bool systemFresh: system !== null && now - systemUpdatedAt <= 5000
  readonly property bool gpuFresh: gpu !== null && now - gpuUpdatedAt <= 5000

  SystemClock { id: clock; precision: SystemClock.Seconds }

  onTopRequestedChanged: {
    if (topRequested) topGeneration = topGeneration % 2147483646 + 1;
    processTop = null; gpuTop = null;
    processTopUpdatedAt = 0; gpuTopUpdatedAt = 0;
  }

  function number(value, maximum = Number.MAX_SAFE_INTEGER) {
    return typeof value === "number" && isFinite(value) && value >= 0 && value <= maximum
      ? value : null;
  }

  function processRows(rows, metric) {
    if (!Array.isArray(rows)) return null;
    const seen = new Set(), result = [];
    for (const row of rows) {
      if (row === null || typeof row !== "object" || !Number.isInteger(row.pid)
          || row.pid <= 0 || row.pid > 4294967295 || seen.has(row.pid)) continue;
      seen.add(row.pid);
      result.push({
        pid: row.pid,
        name: typeof row.name === "string" ? row.name.slice(0, 128).replace(/[\x00-\x1f\x7f]/g, " ") : "PID " + row.pid,
        usage: number(row.usage, metric === "gpu" ? 100 : Number.MAX_SAFE_INTEGER),
        memoryBytes: number(row.memoryBytes)
      });
      if (result.length === 5) break;
    }
    return result;
  }

  function acceptTop(top, isGpu, time) {
    // Old queued stdout from a closed/reopened panel must never repopulate it.
    if (!topRequested || top?.generation !== topRequestId) return;
    if (isGpu) {
      gpuTop = {sort: top.sort === "vram" ? "vram" : "gpu",
        rows: processRows(top.rows, "gpu"), error: top.error !== undefined,
        sleeping: top.state === "sleeping"};
      gpuTopUpdatedAt = time;
    } else {
      processTop = {cpu: processRows(top.cpu, "cpu"), memory: processRows(top.memory, "memory"),
        error: top.error !== undefined};
      processTopUpdatedAt = time;
    }
  }

  function acceptSystem(report, time = Date.now()) {
    if (report === null || report.error !== undefined
        || number(report.cpu, 100) === null || number(report.memory, 100) === null) {
      invalidateSystem(time);
      return false;
    }
    const details = report.system ?? {};
    system = {
      cpu: report.cpu, memory: report.memory,
      cpuName: typeof details.cpuName === "string" ? details.cpuName : "",
      cpuTemperatureC: number(details.cpuTemperatureC, 150),
      cpuFrequencyMHz: number(details.cpuFrequencyMHz, 20000),
      memoryUsedBytes: number(details.memoryUsedBytes),
      memoryTotalBytes: number(details.memoryTotalBytes),
      swapUsedBytes: number(details.swapUsedBytes),
      swapTotalBytes: number(details.swapTotalBytes)
    };
    systemUpdatedAt = time;
    // Keep power bindings stable when only CPU, RAM or brightness changed.
    const usb = Array.isArray(report.usbDevices) ? report.usbDevices : [];
    if (usb.length !== usbDevices.length || usb.some((device, i) =>
        device?.vendorId !== usbDevices[i]?.vendorId || device?.productId !== usbDevices[i]?.productId
        || device?.serial !== usbDevices[i]?.serial)) usbDevices = usb;
    const hidpp = Array.isArray(report.hidppBatteries) ? report.hidppBatteries.filter(reading => reading
      && typeof reading.nativePath === "string" && /^hidpp_battery_[0-9]+$/.test(reading.nativePath)
      && ["Charging", "Discharging", "Full", "Not charging", "Unknown"].includes(reading.status))
      .map(reading => ({nativePath: reading.nativePath, status: reading.status,
        address: typeof reading.address === "string" && /^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$/i.test(reading.address)
          ? reading.address.toUpperCase() : null})) : [];
    if (hidpp.length !== hidppBatteries.length || hidpp.some((device, i) =>
        device.nativePath !== hidppBatteries[i].nativePath || device.address !== hidppBatteries[i].address
        || device.status !== hidppBatteries[i].status)) hidppBatteries = hidpp;
    acceptTop(report.top, false, time);
    return true;
  }

  function acceptGpu(report, time = Date.now()) {
    const details = report?.gpu;
    if (details === undefined || details === null || typeof details.poweredOn !== "boolean") {
      invalidateGpu(time);
      return false;
    }
    const awake = details.poweredOn;
    gpu = {
      name: typeof details.name === "string" ? details.name : "",
      poweredOn: awake,
      usage: awake ? number(details.usage, 100) : null,
      temperatureC: awake ? number(details.temperatureC, 150) : null,
      memoryUsedBytes: awake ? number(details.memoryUsedBytes) : null,
      memoryTotalBytes: awake ? number(details.memoryTotalBytes) : null
    };
    gpuUpdatedAt = time;
    if (!awake) gpuTop = null;
    acceptTop(report.top, true, time);
    return true;
  }

  function invalidateSystem(time = Date.now()) {
    usbDevices = [];
    hidppBatteries = [];
    systemUpdatedAt = 0;
    system = null;
    processTop = null; processTopUpdatedAt = 0;
  }

  function invalidateGpu(time = Date.now()) {
    gpuUpdatedAt = 0;
    gpu = null;
    gpuTop = null; gpuTopUpdatedAt = 0;
  }
}
