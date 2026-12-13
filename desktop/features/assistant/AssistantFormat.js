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
  // Stream chunks normally replace the last reply without changing its position.
  const last = before.length - 1;
  if (after.length === 1 && after[0]?.id && before[last]?.id === after[0].id
      && before[last].timestamp === after[0].timestamp) {
    const messages = before.slice();
    messages[last] = after[0];
    return messages;
  }
  const unique = new Map();
  for (const batch of [before, after])
    for (const message of batch)
      if (message?.id) unique.set(message.id, message);
  return Array.from(unique.values(), (message, order) => ({
    message, order, time: new Date(message.timestamp || 0).getTime()
  })).sort((a, b) => (a.time - b.time) || a.order - b.order)
    .map(row => row.message);
}

// Two modes per model: green for fast, red for deep.
var thinkingStops = ["#a6da95", "#ed8796"];
function thinkingColor(index, count) {
  if (count < 2 || index < 0) return thinkingStops[0];
  const position = Math.min(1, index / (count - 1)) * (thinkingStops.length - 1);
  return thinkingStops[Math.round(position)];
}

// Monochrome Gemini and Qwen marks from https://github.com/lobehub/lobe-icons
// (MIT), tinted dynamically to the chat's accent without shaders or halo rings.
var modelPaths = {
  gemini: {
    fillRule: "evenodd",
    d: "M20.616 10.835a14.147 14.147 0 01-4.45-3.001 14.111 14.111 0 01-3.678-6.452.503.503 0 00-.975 0 14.134 14.134 0 01-3.679 6.452 14.155 14.155 0 01-4.45 3.001c-.65.28-1.318.505-2.002.678a.502.502 0 000 .975c.684.172 1.35.397 2.002.677a14.147 14.147 0 014.45 3.001 14.112 14.112 0 013.679 6.453.502.502 0 00.975 0c.172-.685.397-1.351.677-2.003a14.145 14.145 0 013.001-4.45 14.113 14.113 0 016.453-3.678.503.503 0 000-.975 13.245 13.245 0 01-2.003-.678z"
  },
  qwen: {
    fillRule: "evenodd",
    d: "M19.713 2.825h-5.907c0-.251-.066-.503-.196-.728L12.819.728A1.46 1.46 0 0 0 11.559 0h-1.58c-.52 0-1 .275-1.26.728l-2.42 4.19a1.45 1.45 0 0 0 0 1.453l.791 1.37c.26.448.74.727 1.26.727h11.36c.52 0 1-.275 1.26-.728l.79-1.37a1.45 1.45 0 0 0 0-1.451l-.79-1.37a1.46 1.46 0 0 0-1.26-.728zM.195 9.905l2.951 5.115a1.46 1.46 0 0 0-.531.531l-.791 1.37a1.45 1.45 0 0 0 0 1.452l.79 1.37c.26.448.74.727 1.26.727h4.84c.52 0 1-.275 1.26-.728l.79-1.37a1.45 1.45 0 0 0 0-1.451L5.086 7.083a1.46 1.46 0 0 0-1.26-.728h-1.58c-.52 0-1 .276-1.26.728l-.79 1.37a1.45 1.45 0 0 0 0 1.452m15.888 13.367 2.951-5.115c.217.125.469.196.728.196h1.582c.52 0 1-.275 1.26-.728l.79-1.37a1.45 1.45 0 0 0 0-1.451l-2.42-4.191a1.46 1.46 0 0 0-1.259-.728h-1.582c-.52 0-1 .276-1.259.728l-5.678 9.838a1.45 1.45 0 0 0 0 1.452l.79 1.37c.26.448.74.727 1.26.727h1.582c.52 0 1-.275 1.26-.728z"
  }
};

// The panel's conversations, in Ctrl+Tab order: Gemini through Antigravity,
// Qwen 4 through pi on the local llama-server. Each has two modes, the
// green/red dot (Ctrl+L): Gemini switches model, Qwen turns its reasoning on.
var conversations = ["gemini", "qwen"];
var conversationInfo = {
  gemini: {
    title: "Gemini", accent: "#b7bdf8",  // Lavender
    thinkingLevels: ["low", "xhigh"], defaultThinking: "low",
    modes: {
      low: {name: "Hydrogen · Fast", label: "Gemini 4 Hydrogen · Fast"},
      xhigh: {name: "Neon · Deep", label: "Gemini 4 Neon · Deep"}
    }
  },
  qwen: {
    title: "Qwen 4", accent: "#91d7e3",  // Sky, like the bar's system dials
    thinkingLevels: ["off", "high"], defaultThinking: "off",
    modes: {
      off: {name: "Fast", label: "Qwen 4 · Local · Fast"},
      high: {name: "Thinking", label: "Qwen 4 · Local · Thinking"}
    }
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

// What a Chrome step does to the page (the backend's browserAction), each with
// its Lucide icon and Catppuccin Macchiato accent, for the compact line only:
// the chat keeps one teal app window for every Chrome step.
var browserActions = {
  click: { icon: "mouse-pointer-click", color: "#f5a97f" },  // Peach
  hover: { icon: "mouse-pointer-2", color: "#eed49f" },      // Yellow
  navigate: { icon: "globe", color: "#7dc4e4" },             // Sapphire
  type: { icon: "keyboard", color: "#a6da95" },              // Green
  read: { icon: "scan-eye", color: "#c6a0f6" },              // Mauve
  look: { icon: "camera", color: "#f5bde6" },                // Pink
  wait: { icon: "hourglass", color: "#b7bdf8" },             // Lavender
  script: { icon: "square-code", color: "#ee99a0" }          // Maroon
};
var browserStyle = { icon: "app-window", color: "#8bd5ca" }; // Teal

function browserActionStyle(action) {
  return Object.prototype.hasOwnProperty.call(browserActions, action) ? browserActions[action] : browserStyle;
}

function modelIcon(key, color) {
  const entry = modelPaths[key];
  if (!entry) return "";
  return "data:image/svg+xml;charset=utf-8," + encodeURIComponent(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="' + cssColor(color)
    + '" fill-rule="' + entry.fillRule + '"><path d="' + entry.d + '"/></svg>');
}
