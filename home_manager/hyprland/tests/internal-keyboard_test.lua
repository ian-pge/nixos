-- Run from the repository root with a fresh temporary directory as argument.
local state_dir = assert(arg[1], "pass a temporary state directory")
local marker = state_dir .. "/quickshell-internal-keyboard-disabled-boot"
assert(not io.open(marker), "test state directory already contains a marker")
local enabled
local function reload()
  local env = setmetatable({
    os = {
      getenv = function(key) assert(key == "XDG_STATE_HOME"); return state_dir end,
      remove = os.remove,
    },
    hl = { device = function(rule)
      assert(rule.name == "at-translated-set-2-keyboard")
      enabled = rule.enabled
    end },
  }, {__index = _G})
  enabled = nil
  assert(loadfile("home_manager/hyprland/internal-keyboard.lua", "t", env))()
  return env.quickshell_toggle_internal_keyboard
end

local toggle = reload()
assert(enabled == true)
toggle()
assert(enabled == false)
toggle = reload()
assert(enabled == false, "a config reload must preserve the disabled keyboard")
toggle()
assert(enabled == true, "a second click after a reload must enable the keyboard")
reload()
assert(enabled == true)

local file = assert(io.open(marker, "w"))
assert(file:write("previous-linux-boot\n"))
assert(file:close())
toggle = reload()
assert(enabled == true, "a previous boot's marker must not disable this keyboard")
toggle()
reload()
assert(enabled == false, "the first click after reboot must disable again")
assert(os.remove(marker))
print("PASS: keyboard toggle, config reload, fresh session and previous boot")
