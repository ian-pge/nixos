.pragma library
.import "../../ui/Theme.js" as Theme

const monthNames = ["Janvier", "Février", "Mars", "Avril", "Mai", "Juin",
  "Juillet", "Août", "Septembre", "Octobre", "Novembre", "Décembre"];

function localDate(year, month, day) {
  const date = new Date(2000, 0, 1, 12);
  date.setFullYear(year, month, day);
  return date;
}

function dateKey(date) {
  return String(date.getFullYear()).padStart(4, "0") + "-"
    + String(date.getMonth() + 1).padStart(2, "0") + "-"
    + String(date.getDate()).padStart(2, "0");
}

function dateFromKey(key) {
  const parts = key.split("-").map(Number);
  return localDate(parts[0], parts[1] - 1, parts[2]);
}

function detailTitle(key) {
  const date = dateFromKey(key);
  return ["Dimanche", "Lundi", "Mardi", "Mercredi", "Jeudi", "Vendredi", "Samedi"][date.getDay()]
    + " " + date.getDate() + " " + monthNames[date.getMonth()].toLowerCase();
}

function weatherDescription(code) {
  switch (code) {
    case 0: return "Ciel dégagé";
    case 1: return "Peu nuageux";
    case 2: return "Éclaircies";
    case 3: return "Couvert";
    case 45: case 48: return "Brouillard";
    case 51: case 53: case 55: return "Bruine";
    case 56: case 57: return "Bruine verglaçante";
    case 61: case 63: case 65: return "Pluie";
    case 66: case 67: return "Pluie verglaçante";
    case 71: case 73: case 75: case 77: return "Neige";
    case 80: case 81: case 82: return "Averses";
    case 85: case 86: return "Averses de neige";
    case 95: return "Orage";
    case 96: case 99: return "Orage avec grêle";
    default: return "Météo indisponible";
  }
}

function weatherValue(value, suffix, decimals = 0) {
  return typeof value === "number" && isFinite(value)
    ? (decimals ? value.toFixed(decimals) : Math.round(value)) + suffix : "—";
}

function monthTitle(year, month) {
  return monthNames[month] + " " + year;
}

function monthCells(year, month) {
  const first = localDate(year, month, 1);
  const offset = (first.getDay() + 6) % 7;
  const count = localDate(year, month + 1, 0).getDate();
  const cellCount = Math.ceil((offset + count) / 7) * 7;
  return Array.from({length: cellCount}, (_, index) => {
    const day = index - offset + 1;
    return day < 1 || day > count ? {day: 0, date: ""}
      : {day: day, date: dateKey(localDate(year, month, day))};
  });
}

// Monochrome Nerd Font glyphs allow condition-specific icon colors.
function weatherIcon(code) {
  switch (code) {
    case 0: return "sun";
    case 1: case 2: return "cloud-sun";
    case 3: return "cloud";
    case 45: case 48: return "cloud-fog";
    case 51: case 53: case 55: case 56: case 57:
    case 61: case 63: case 65: case 66: case 67: return "cloud-rain";
    case 71: case 73: case 75: case 77: case 85: case 86: return "cloud-snow";
    case 80: case 81: case 82: return "cloud-rain-wind";
    case 95: case 96: case 99: return "cloud-lightning";
    default: return "";
  }
}

function weatherIconColor(code) {
  switch (code) {
    case 0: case 1: case 2: return Theme.weatherSun;
    case 51: case 53: case 55: case 56: case 57:
    case 61: case 63: case 65: case 66: case 67:
    case 80: case 81: case 82:
    case 95: case 96: case 99: return Theme.weatherRain;
    default: return Theme.sideWeather;
  }
}

function temperatureRange(day) {
  if (day === null || typeof day !== "object") return "";
  const format = value => typeof value === "number" && isFinite(value)
    ? Math.round(value) + "°" : "";
  const minimum = format(day.temperatureMinC);
  const maximum = format(day.temperatureMaxC);
  // Do not silently present a partial range as the whole day's temperature.
  return minimum !== "" && maximum !== "" ? minimum + "/" + maximum : "";
}

// Google agenda: Google's saturated colors are mapped to the nearest
// Catppuccin Macchiato accent by hue, greys to Subtext 0.
// Rosewater and Flamingo are too pale to read as a calendar color.
const agendaAccents = ["#f5bde6", "#c6a0f6", "#ed8796", "#ee99a0",
  "#f5a97f", "#eed49f", "#a6da95", "#8bd5ca", "#91d7e3", "#7dc4e4", "#8aadf4", "#b7bdf8"];
var agendaTaskColor = "#8aadf4";

function hueSaturation(hex) {
  const match = /^#?([0-9a-f]{6})$/i.exec(String(hex ?? ""));
  if (!match) return null;
  const value = parseInt(match[1], 16);
  const r = (value >> 16 & 255) / 255, g = (value >> 8 & 255) / 255, b = (value & 255) / 255;
  const max = Math.max(r, g, b), min = Math.min(r, g, b), delta = max - min;
  const light = (max + min) / 2;
  const saturation = delta === 0 ? 0 : delta / (1 - Math.abs(2 * light - 1));
  let hue = 0;
  if (delta > 0)
    hue = max === r ? 60 * (((g - b) / delta) % 6) : max === g ? 60 * ((b - r) / delta + 2) : 60 * ((r - g) / delta + 4);
  return {hue: (hue + 360) % 360, saturation};
}

function agendaColor(hex) {
  const source = hueSaturation(hex);
  if (source === null) return agendaTaskColor;
  if (source.saturation < 0.15) return "#a5adcb";
  let best = agendaAccents[0], bestDistance = Infinity;
  for (const accent of agendaAccents) {
    const target = hueSaturation(accent);
    const distance = Math.min(Math.abs(target.hue - source.hue), 360 - Math.abs(target.hue - source.hue));
    if (distance < bestDistance) { best = accent; bestDistance = distance; }
  }
  return best;
}

function agendaItemColor(item) {
  return item?.kind === "task" ? agendaTaskColor : agendaColor(item?.color);
}

// Up to three distinct colors for a month cell.
function agendaDots(items) {
  const colors = [];
  for (const item of Array.isArray(items) ? items : []) {
    const color = agendaItemColor(item);
    if (!colors.includes(color)) colors.push(color);
    if (colors.length === 3) break;
  }
  return colors;
}

function agendaTime(item) {
  if (item?.kind === "task") {
    if (item.overdue) {
      const parts = String(item.due ?? "").split("-");
      return parts.length === 3 ? "Retard " + parts[2] + "/" + parts[1] : "En retard";
    }
    return item.undated ? "Sans date" : "Tâche";
  }
  if (item?.allDay) return "Journée";
  if (item?.continues) return item.end ? "→ " + item.end : "Toute la journée";
  return item?.end ? item.start + "–" + item.end : (item?.start ?? "") + " →";
}

// Items of one day; today also lists overdue and undated tasks.
function agendaItemsFor(days, undated, key, todayKey) {
  const items = (days?.[key] ?? []).slice();
  if (key !== todayKey)
    return items;
  for (const day of Object.keys(days ?? {}).sort()) {
    if (day >= todayKey) break;
    for (const item of days[day])
      if (item.kind === "task")
        items.push(Object.assign({}, item, {overdue: true, due: day}));
  }
  return items.concat((undated ?? []).map(item => Object.assign({}, item, {undated: true})));
}
