import QtQuick
import QtTest
import "../features/keyboard"

Item {
  width: 1280
  height: 720
  KeyboardSheet { id: sheet }

  TestCase {
    name: "KeyboardSheet"
    when: windowShown

    function keycap(item, label) {
      if (item.modelData && item.modelData.label === label && item.radius === 10)
        return item;
      for (const child of item.children || []) {
        const result = keycap(child, label);
        if (result) return result;
      }
      return null;
    }

    function test_transparent_panel_readable_keys() {
      compare(sheet.color.a, 0);
      compare(sheet.border.width, 0);
      compare(sheet.opacity, 1);
      const w = keycap(sheet, "W");
      verify(w !== null);
      compare(w.color.a, 1);
      compare(w.opacity, 1);
      compare(w.border.color.a, 1);
      const labels = w.children.filter(child => child.visible && (child.text === "w" || child.text === "é"));
      compare(labels.length, 2);
      for (const label of labels) {
        compare(label.opacity, 1);
        compare(label.color.a, 1);
      }
      const help = keycap(sheet, "'");
      verify(help !== null);
      compare(help.color.a, 1);
      compare(help.border.color.a, 1);
      verify(!sheet.activeFocus);
    }

    function test_sheet_fits_panel() {
      wait(30);
      verify(sheet.implicitHeight > 500 && sheet.implicitHeight < 950);
      verify(!sheet.activeFocus);
      function check(item) {
        if (!item.visible) return;
        if (item.text !== undefined && item.text.length > 0) {
          const point = item.mapToItem(sheet, 0, 0);
          verify(point.x >= 0 && point.y >= 0, "Label inside top/left bounds: " + item.text);
          verify(point.x + item.width <= sheet.width + 1, "Label inside right bound: " + item.text);
          verify(point.y + item.height <= sheet.height + 1, "Label inside bottom bound: " + item.text);
          verify(!item.truncated, "Label not truncated: " + item.text);
          verify(item.contentWidth <= item.width + 1, "Label fits its own width: " + item.text);
        }
        for (const child of item.children || []) check(child);
      }
      check(sheet);
    }
  }
}
