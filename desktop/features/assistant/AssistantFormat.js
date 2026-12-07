.pragma library
.import "../../ui/TextSearch.js" as TextSearch

// Message HTML comes from the backend: Goldmark output for replies and escaped
// text for the user's messages. Search is shared with the messenger.
function highlightHTML(html, query, background, foreground) { return TextSearch.highlightHTML(html, query, background, foreground); }
// Web and mail links only, in reading order; the first one opens with l.
function links(html) {
  const result = [];
  const pattern = /<a href="([^"]+)">/g;
  let match;
  while ((match = pattern.exec(String(html || "")))) {
    const url = match[1].replace(/&amp;/g, "&");
    if (/^(https?:\/\/|mailto:)/i.test(url) && !result.includes(url)) result.push(url);
  }
  return result;
}
function time(value) {
  if (!value) return "";
  const date = new Date(value);
  return isNaN(date.getTime()) ? "" : Qt.formatDateTime(date, "HH:mm");
}
function dateLabel(value) {
  if (!value) return "";
  const date = new Date(value);
  return isNaN(date.getTime()) ? "" : date.toLocaleDateString(Qt.locale("en_GB"), "dddd d MMMM");
}
function shouldSend(key, modifiers, composing) {
  return !composing && (key === Qt.Key_Return || key === Qt.Key_Enter) && !(modifiers & Qt.ShiftModifier);
}
// Replace changed rows by identity and keep chronological order. A user
// message and its reply can share a millisecond: ties keep arrival order.
function mergeMessages(before, after) {
  const unique = {}, order = [];
  before.concat(after).forEach(message => { if (!message?.id) return; if (!unique[message.id]) order.push(message.id); unique[message.id] = message; });
  return order.map((id, index) => ({message: unique[id], order: index}))
    .sort((a, b) => (new Date(a.message.timestamp || 0) - new Date(b.message.timestamp || 0)) || a.order - b.order)
    .map(row => row.message);
}

// Two modes: green for fast Hydrogen, red for deep Neon.
var thinkingStops = ["#a6da95", "#ed8796"];
function thinkingColor(index, count) {
  if (count < 2 || index < 0) return thinkingStops[0];
  const position = Math.min(1, index / (count - 1)) * (thinkingStops.length - 1);
  return thinkingStops[Math.round(position)];
}
var thinkingNames = {low: "Hydrogen · Fast", xhigh: "Neon · Deep"};
function thinkingName(level) {
  return thinkingNames[level] || level;
}

// Monochrome Gemini mark from https://github.com/lobehub/lobe-icons (MIT),
// tinted dynamically to the chat's accent without shaders or halo rings.
var modelPaths = {
  gemini: {
    fillRule: "evenodd",
    d: "M20.616 10.835a14.147 14.147 0 01-4.45-3.001 14.111 14.111 0 01-3.678-6.452.503.503 0 00-.975 0 14.134 14.134 0 01-3.679 6.452 14.155 14.155 0 01-4.45 3.001c-.65.28-1.318.505-2.002.678a.502.502 0 000 .975c.684.172 1.35.397 2.002.677a14.147 14.147 0 014.45 3.001 14.112 14.112 0 013.679 6.453.502.502 0 00.975 0c.172-.685.397-1.351.677-2.003a14.145 14.145 0 013.001-4.45 14.113 14.113 0 016.453-3.678.503.503 0 000-.975 13.245 13.245 0 01-2.003-.678z"
  }
};

function cssColor(color) {
  if (!color) return "#cad3f5";
  if (typeof color === "string") return color;
  if (typeof color.r === "number") {
    return "rgb(" + Math.round(color.r * 255) + "," + Math.round(color.g * 255) + "," + Math.round(color.b * 255) + ")";
  }
  return String(color);
}

function modelIcon(key, color) {
  const entry = modelPaths[key];
  if (!entry) return "";
  return "data:image/svg+xml;charset=utf-8," + encodeURIComponent(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="' + cssColor(color)
    + '" fill-rule="' + entry.fillRule + '"><path d="' + entry.d + '"/></svg>');
}
