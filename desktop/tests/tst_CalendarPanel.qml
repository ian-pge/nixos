import QtQuick
import QtTest

import "../features/calendar/Calendar.js" as Calendar
import "../ui/Theme.js" as Theme
import "../features/calendar"

Item {
  width: 500
  height: 520
  QtObject {
    id: weather
    readonly property var initialDays: ({
      "2026-09-10": {code: 0, temperatureMinC: 0, temperatureMaxC: 12.5},
      "2026-09-11": {code: 95, temperatureMinC: -3.5, temperatureMaxC: 0},
      "2026-09-12": {code: null, temperatureMinC: null, temperatureMaxC: null}})
    property var days: initialDays
    property string locationText: "Paris"
    property string updateText: "Màj 10/09 14:00"
    property bool loading: false
    property bool locationSearchOpen: false
    property string locationQuery: ""
    property var locationResults: []
    property string locationSearchError: ""
    property bool searchingLocations: false
    property var chosenLocation: undefined
    function openLocationSearch() { locationSearchOpen = true; setLocationQuery(""); }
    function closeLocationSearch() { locationSearchOpen = false; }
    function setLocationQuery(query) { locationQuery = query; }
    function chooseLocation(location) { chosenLocation = location; closeLocationSearch(); }
  }
  QtObject {
    id: state
    property var weather: weather
    property var agenda: null
    property date today: Calendar.localDate(2026, 8, 10)
    property int year: 2026
    property int month: 8
    property string selectedDate: "2026-09-10"
    property bool detailsOpen: false
    property bool closed: false
    function moveMonth(delta) {
      const date = Calendar.localDate(year, month + delta, 1);
      date.setDate(Math.min(Calendar.dateFromKey(selectedDate).getDate(),
        Calendar.localDate(date.getFullYear(), date.getMonth() + 1, 0).getDate()));
      selectDate(Calendar.dateKey(date));
      detailsOpen = false;
    }
    function selectDate(key, details = false) {
      const date = Calendar.dateFromKey(key);
      year = date.getFullYear(); month = date.getMonth();
      selectedDate = key;
      if (details) detailsOpen = true;
    }
    function moveDay(delta) {
      const date = Calendar.dateFromKey(selectedDate);
      date.setDate(date.getDate() + delta);
      selectDate(Calendar.dateKey(date));
    }
    function goToday() {
      selectDate(Calendar.dateKey(today));
      detailsOpen = false;
    }
  }
  QtObject {
    id: agendaData
    property var snapshot: null
    property string status: ""
    property string lastError: ""
    property bool loading: false
    readonly property var days: snapshot?.days ?? ({})
    readonly property var undated: snapshot?.undated ?? []
  }
  CalendarPanel {
    id: panel
    width: 434
    height: implicitHeight
    controller: state
    onCloseRequested: state.closed = true
  }
  TestCase {
    name: "CalendarPanel"
    when: windowShown

    function init() {
      weather.closeLocationSearch();
      weather.locationResults = [];
      weather.chosenLocation = undefined;
      weather.days = weather.initialDays;
      state.agenda = null;
      state.today = Calendar.localDate(2026, 8, 10);
      state.goToday();
      state.closed = false;
      panel.width = 434;
      panel.visible = true;
      panel.enabled = true;
      panel.forceActiveFocus();
      tryCompare(panel, "activeFocus", true);
      wait(0);
    }

    function test_months_data() {
      return [{tag: "February", year: 2026, month: 1, days: 28, offset: 6},
        {tag: "leap year", year: 2024, month: 1, days: 29, offset: 3},
        {tag: "century not leap", year: 2100, month: 1, days: 28, offset: 0},
        {tag: "June Monday", year: 2026, month: 5, days: 30, offset: 0},
        {tag: "August six rows", year: 2026, month: 7, days: 31, offset: 5},
        {tag: "February four rows", year: 2027, month: 1, days: 28, offset: 0}];
    }
    function test_months(row) {
      const cells = Calendar.monthCells(row.year, row.month);
      compare(cells.length, Math.ceil((row.offset + row.days) / 7) * 7);
      compare(cells.filter(cell => cell.day > 0).length, row.days);
      compare(cells.findIndex(cell => cell.day === 1), row.offset);
      compare(cells[row.offset + row.days - 1].day, row.days);
      verify(cells.every(cell => cell.day === 0 ? cell.date === "" : cell.date.length === 10));
    }
    function test_weather_codes_data() {
      return [{tag: "sun", code: 0, icon: "sun"}, {tag: "clear", code: 1, icon: "cloud-sun"},
        {tag: "cloud", code: 3, icon: "cloud"}, {tag: "fog", code: 48, icon: "cloud-fog"},
        {tag: "drizzle", code: 51, icon: "cloud-rain"}, {tag: "rain", code: 65, icon: "cloud-rain"},
        {tag: "snow", code: 75, icon: "cloud-snow"}, {tag: "showers", code: 82, icon: "cloud-rain-wind"},
        {tag: "storm", code: 99, icon: "cloud-lightning"}, {tag: "null", code: null, icon: ""},
        {tag: "unknown", code: 1000, icon: ""}, {tag: "missing", code: undefined, icon: ""}];
    }
    function test_weather_codes(row) { compare(Calendar.weatherIcon(row.code), row.icon); }
    function test_temperature_ranges() {
      compare(Calendar.temperatureRange(weather.days["2026-09-10"]), "0°/13°");
      compare(Calendar.temperatureRange(weather.days["2026-09-11"]), "-3°/0°");
      for (const day of [undefined, null, {}, {temperatureMinC: null, temperatureMaxC: 12},
          {temperatureMinC: 0, temperatureMaxC: NaN}, {temperatureMinC: "0", temperatureMaxC: 12}])
        compare(Calendar.temperatureRange(day), "");
    }
    function test_dates_keep_local_day() {
      for (const date of [[2026, 2, 29], [2026, 9, 25], [2026, 11, 31], [2027, 0, 1]]) {
        const local = Calendar.localDate(date[0], date[1], date[2]);
        compare(local.getFullYear(), date[0]); compare(local.getMonth(), date[1]); compare(local.getDate(), date[2]);
        compare(Calendar.dateKey(local), date[0] + "-" + String(date[1] + 1).padStart(2, "0") + "-" + String(date[2]).padStart(2, "0"));
      }
    }
    function test_day_contents_and_stable_geometry() {
      compare(panel.monthTitle, "Septembre 2026");
      const today = findChild(panel, "2026-09-10");
      verify(today.isToday); compare(today.weatherIcon, "sun");
      compare(today.temperatureText, "0°/13°");
      compare(findChild(panel, "2026-09-11").weatherIcon, "cloud-lightning");
      compare(findChild(panel, "2026-09-12").weatherIcon, "");
      compare(findChild(panel, "2026-09-30").weatherIcon, "");
      compare(findChild(panel, "2026-09-30").temperatureText, "");
      compare(Calendar.weatherIconColor(today.forecast.code), Theme.weatherSun);
      for (const day of [today, findChild(panel, "2026-09-11")]) {
        // Today's solid Pink cell draws its content in Crust.
        const icon = findChild(day, "weatherIcon");
        compare(icon.color, day === today ? Theme.background : Theme.weatherRain);
        compare(icon.name, day.weatherIcon); verify(icon.valid);
        const temperature = findChild(day, "temperature");
        compare(temperature.color, day === today ? Theme.background : Theme.sideWeather);
        verify(temperature.y + temperature.height <= day.height);
        verify(temperature.contentWidth <= temperature.width);
      }
      const height = panel.implicitHeight;
      panel.width = 500;
      wait(0);
      compare(panel.implicitHeight, height);
      state.month = 7;
      compare(panel.cells.length, 42);
    }
    function fillWeather(year, month, throughDay) {
      const days = {};
      for (const cell of Calendar.monthCells(year, month)) {
        if (cell.day > 0 && cell.day <= throughDay)
          days[cell.date] = {code: 3, temperatureMinC: 12, temperatureMaxC: 23};
      }
      weather.days = days;
    }
    function verifyFooter() {
      const grid = findChild(panel, "dayGrid");
      const footer = findChild(panel, "updateLabel");
      compare(footer.y, grid.y + grid.height + 10);
      compare(panel.implicitHeight, footer.y + footer.height + 10);
    }
    function test_dynamic_height_data() {
      return [{tag: "September partial forecast", year: 2026, month: 8, throughDay: 25, rows: 5, height: 392},
        {tag: "September full forecast", year: 2026, month: 8, throughDay: 30, rows: 5, height: 428},
        {tag: "August six full rows", year: 2026, month: 7, throughDay: 31, rows: 6, height: 492},
        {tag: "August no weather", year: 2026, month: 7, throughDay: 0, rows: 6, height: 276},
        {tag: "February four compact rows", year: 2027, month: 1, throughDay: 0, rows: 4, height: 220}];
    }
    function test_dynamic_height(row) {
      state.year = row.year;
      state.month = row.month;
      fillWeather(row.year, row.month, row.throughDay);
      compare(panel.weeks.length, row.rows);
      tryCompare(panel, "implicitHeight", row.height);
      verifyFooter();
      // Native rows keep weekday columns aligned regardless of their heights.
      for (let index = 0; index < row.rows; index++) {
        const week = findChild(panel, "week" + index);
        const cells = week.children.filter(child => child.modelData !== undefined);
        compare(cells.length, 7);
        for (let column = 0; column < 7; column++) {
          compare(cells[column].height, week.height);
          tryVerify(() => Math.abs(cells[column].x - column * (cells[column].width + 4)) < 0.01);
        }
      }
    }
    function test_weather_updates_grow_and_shrink_last_week() {
      fillWeather(2026, 8, 25);
      tryCompare(panel, "implicitHeight", 392);
      compare(findChild(panel, "week4").height, 24);
      const days = Object.assign({}, weather.days);
      days["2026-09-30"] = {code: 0, temperatureMinC: null, temperatureMaxC: null};
      weather.days = days;
      tryCompare(panel, "implicitHeight", 412);
      compare(findChild(panel, "week4").height, 44);
      fillWeather(2026, 8, 30);
      tryCompare(panel, "implicitHeight", 428);
      compare(findChild(panel, "week4").height, 60);
      weather.days = {};
      tryCompare(panel, "implicitHeight", 248);
      verifyFooter();
    }
    function test_hidden_height_updates_without_layout_pass() {
      panel.visible = false;
      state.month = 7;
      weather.days = {};
      compare(panel.implicitHeight, 276);
      fillWeather(2026, 7, 31);
      compare(panel.implicitHeight, 492);
      weather.days = {};
      compare(panel.implicitHeight, 276);
      state.month = 8;
      compare(panel.implicitHeight, 248);
      panel.visible = true;
    }
    function test_keyboard_and_year_boundary() {
      state.selectDate("2026-12-31");
      keyClick(Qt.Key_Right);
      compare(state.year, 2027); compare(state.month, 0);
      compare(state.selectedDate, "2027-01-01");
      keyClick(Qt.Key_Left);
      compare(state.year, 2026); compare(state.month, 11);
      keyClick(Qt.Key_Home);
      compare(state.month, 8);
      keyClick(Qt.Key_Escape);
      verify(state.closed);
    }
    function test_vim_days_months_and_details() {
      keyClick(Qt.Key_H);
      compare(state.selectedDate, "2026-09-09");
      keyClick(Qt.Key_J);
      compare(state.selectedDate, "2026-09-16");
      keyClick(Qt.Key_K);
      compare(state.selectedDate, "2026-09-09");
      keyClick(Qt.Key_L);
      compare(state.selectedDate, "2026-09-10");
      keyClick(Qt.Key_Return);
      verify(state.detailsOpen);
      keyClick(Qt.Key_L);
      compare(state.selectedDate, "2026-09-11");
      verify(state.detailsOpen);
      keyClick(Qt.Key_Escape);
      verify(!state.detailsOpen); verify(!state.closed);
      keyClick(Qt.Key_U);
      compare(state.selectedDate, "2026-08-11");
      keyClick(Qt.Key_D);
      compare(state.selectedDate, "2026-09-11");
      keyClick(Qt.Key_Enter);
      verify(state.detailsOpen);
      verify(panel.activeFocus); verify(!state.closed);
      keyClick(Qt.Key_N);
      compare(state.selectedDate, "2026-09-10");
      verify(!state.detailsOpen);
      keyClick(Qt.Key_U);
      keyClick(Qt.Key_N);
      compare(state.selectedDate, "2026-09-10");
      compare(state.month, 8);
    }
    function test_no_buttons_and_cover_dont_reset_month() {
      for (const name of ["previousMonth", "today", "nextMonth"])
        verify(findChild(panel, name) === null);
      keyClick(Qt.Key_D);
      compare(state.month, 9);
      panel.enabled = false;
      panel.enabled = true;
      wait(0);
      compare(state.month, 9);
      keyClick(Qt.Key_U);
      compare(state.month, 8);
      state.month = 0;
      keyClick(Qt.Key_Home);
      compare(state.month, 8);
    }
    function test_mouse_day_and_back() {
      const day = findChild(panel, "2026-09-11");
      mouseClick(day, day.width / 2, day.height / 2);
      compare(state.selectedDate, "2026-09-11");
      verify(state.detailsOpen);
      verify(findChild(panel, "dayDetails").visible);
      const back = findChild(panel, "backToCalendar");
      mouseClick(back, back.width / 2, back.height / 2);
      verify(!state.detailsOpen);
      verify(findChild(panel, "2026-09-11").isSelected);
      const selected = findChild(panel, "2026-09-11");
      const today = findChild(panel, "2026-09-10");
      tryCompare(selected, "color", Theme.calendarSelected);
      compare(today.color, Theme.sideWeather);
      compare(selected.radius, today.radius);
      compare(selected.border.width, 0); compare(today.border.width, 0);
      compare(findChild(selected, "dayNumber").color, Theme.background);
      compare(findChild(today, "dayNumber").color, Theme.background);
      verify(findChild(selected, "dayNumber").font.bold);
      keyClick(Qt.Key_N);
      tryCompare(today, "color", Theme.calendarSelected);
    }
    function test_location_search_keyboard_keeps_calendar_keys_as_text() {
      keyClick(Qt.Key_S);
      verify(weather.locationSearchOpen);
      const input = findChild(panel, "locationSearchInput");
      tryCompare(input, "activeFocus", true);
      keyClick(Qt.Key_S); keyClick(Qt.Key_U); keyClick(Qt.Key_N);
      compare(input.text, "sun");
      compare(state.selectedDate, "2026-09-10");
      weather.locationResults = [{name: "Sun City", region: "Arizona", country: "États-Unis",
        latitude: 33.6, longitude: -112.3}];
      wait(0);
      keyClick(Qt.Key_Return);
      compare(weather.chosenLocation.name, "Sun City");
      verify(!weather.locationSearchOpen);
      tryCompare(panel, "activeFocus", true);
      keyClick(Qt.Key_S);
      tryCompare(input, "activeFocus", true);
      weather.locationResults = [];
      keyClick(Qt.Key_Return);
      compare(weather.chosenLocation.name, "Sun City");
      verify(weather.locationSearchOpen);
      compare(findChild(panel, "locationResults").count, 0);
    }
    function test_location_search_escape_and_mouse() {
      keyClick(Qt.Key_Return);
      verify(state.detailsOpen);
      keyClick(Qt.Key_S);
      verify(weather.locationSearchOpen);
      const input = findChild(panel, "locationSearchInput");
      tryCompare(input, "activeFocus", true);
      keyClick(Qt.Key_Escape);
      verify(!weather.locationSearchOpen);
      verify(state.detailsOpen);
      tryCompare(panel, "activeFocus", true);
      keyClick(Qt.Key_S);
      weather.locationResults = [{name: "Lyon", region: "Auvergne-Rhône-Alpes", country: "France",
        latitude: 45.75, longitude: 4.85}];
      const list = findChild(panel, "locationResults");
      tryCompare(list, "count", 1);
      wait(0);
      mouseClick(list, 100, 23);
      compare(weather.chosenLocation.name, "Lyon");
      verify(!weather.locationSearchOpen);
    }
    function test_hourly_details_and_scroll() {
      const days = Object.assign({}, weather.days);
      days["2026-09-10"] = {code: 0, temperatureMinC: 0, temperatureMaxC: 12.5,
        hours: Array.from({length: 24}, (_, i) => ({time: String(i).padStart(2, "0") + ":00",
          code: i < 12 ? 0 : 61, temperatureC: 0, apparentTemperatureC: -1,
          precipitationProbability: 0, precipitationMm: 0, windKmh: 12, gustsKmh: 20}))};
      weather.days = days;
      keyClick(Qt.Key_Return);
      const list = findChild(panel, "weatherHours");
      compare(list.count, 24);
      compare(findChild(panel, "dayDetails").implicitHeight, 358);
      keyClick(Qt.Key_J);
      verify(list.contentY > 0);
      keyClick(Qt.Key_K);
      compare(list.contentY, 0);
      keyClick(Qt.Key_L);
      compare(list.count, 0);
      verify(findChild(panel, "hourlyEmpty").visible);
      compare(state.selectedDate, "2026-09-11");
      keyClick(Qt.Key_Escape);
      keyClick(Qt.Key_Escape);
      verify(state.closed);
    }
    function agendaReport(status, data, error = "") {
      agendaData.snapshot = data; agendaData.status = status; agendaData.lastError = error;
    }
    function test_agenda_colors_and_times() {
      verify(["#ed8796", "#ee99a0"].includes(Calendar.agendaColor("#dc2127")));
      compare(Calendar.agendaColor("#51b749"), "#a6da95");
      compare(Calendar.agendaColor("#e1e1e1"), "#a5adcb");
      compare(Calendar.agendaColor("nope"), Calendar.agendaTaskColor);
      compare(Calendar.agendaTime({kind: "event", start: "14:30", end: "15:00"}), "14:30–15:00");
      compare(Calendar.agendaTime({kind: "event", start: "22:00"}), "22:00 →");
      compare(Calendar.agendaTime({kind: "event", continues: true, end: "02:00"}), "→ 02:00");
      compare(Calendar.agendaTime({kind: "event", allDay: true}), "Journée");
      compare(Calendar.agendaTime({kind: "task", overdue: true, due: "2026-09-01"}), "Retard 01/09");
      compare(Calendar.agendaTime({kind: "task", undated: true}), "Sans date");
      compare(Calendar.agendaDots([{kind: "event", color: "#dc2127"}, {kind: "event", color: "#ff887c"},
        {kind: "task"}, {kind: "event", color: "#51b749"}, {kind: "event", color: "#fbd75b"}]).length, 3);
    }
    function test_agenda_dots_rows_and_today_extras() {
      state.agenda = agendaData;
      agendaReport("ok", {version: 1, updatedAt: 1, days: {
        "2026-09-01": [{kind: "task", title: "Vieille tâche", source: "Perso"}],
        "2026-09-10": [{kind: "event", title: "Dentiste", color: "#dc2127", start: "14:30", end: "15:00",
          source: "Moi", location: "Lyon"}],
        "2026-09-11": [{kind: "event", title: "Vacances", color: "#51b749", allDay: true, source: "Famille"},
          {kind: "task", title: "Pain", source: "Courses"}]},
        undated: [{kind: "task", title: "Un jour", source: "Perso"}]});
      compare(agendaData.status, "ok");
      // Weeks with agenda items gain a dot strip below the weather.
      tryCompare(findChild(panel, "week0"), "height", 33);
      compare(findChild(panel, "week1").height, 69);
      compare(findChild(panel, "week2").height, 24);
      const dots = findChild(findChild(panel, "2026-09-11"), "agendaDots");
      verify(dots.visible);
      compare(dots.colors, ["#a6da95", Calendar.agendaTaskColor]);
      verify(dots.y + 5 <= findChild(panel, "2026-09-11").height);
      verify(!findChild(findChild(panel, "2026-09-12"), "agendaDots").visible);

      keyClick(Qt.Key_Return);
      const list = findChild(panel, "agendaItems");
      // Today: its event, then the overdue task, then the undated one.
      tryCompare(list, "count", 3);
      compare(panel.selectedAgenda.map(item => item.title), ["Dentiste", "Vieille tâche", "Un jour"]);
      verify(panel.selectedAgenda[1].overdue);
      const details = findChild(panel, "dayDetails"), agenda = findChild(panel, "agendaDay");
      verify(agenda.visible);
      verify(details.y >= agenda.y + agenda.height);
      keyClick(Qt.Key_L);
      tryCompare(list, "count", 2);
      keyClick(Qt.Key_L);
      tryCompare(findChild(panel, "agendaMessage"), "text", "Rien de prévu");
      keyClick(Qt.Key_Escape);
    }
    function test_agenda_not_connected() {
      state.agenda = agendaData;
      agendaData.snapshot = null;
      agendaReport("auth", null, "Agenda Google non connecté");
      keyClick(Qt.Key_Return);
      verify(findChild(panel, "agendaMessage").text.includes("quickshell-agenda login"));
      keyClick(Qt.Key_Escape);
      wait(0);
      const footer = panel.children.find(child => child.text !== undefined && String(child.text).includes("Open-Meteo"));
      verify(footer.text.endsWith("Agenda non connecté"));
    }
  }
}
