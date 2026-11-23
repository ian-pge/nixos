-- Reloading Hyprland creates a fresh Lua state. Only a reboot should forget
-- the right-click on the bell, even if the graphical session is restarted.
do
  local device = "at-translated-set-2-keyboard"
  local state_dir = os.getenv("XDG_STATE_HOME")
  if not state_dir or state_dir == "" then state_dir = os.getenv("HOME") .. "/.local/state" end
  local marker = state_dir .. "/quickshell-internal-keyboard-disabled-boot"

  local function first_line(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local line = file:read("*l")
    file:close()
    return line
  end

  local boot_id = first_line("/proc/sys/kernel/random/boot_id")
  local function disabled_this_boot()
    return boot_id ~= nil and first_line(marker) == boot_id
  end

  function quickshell_toggle_internal_keyboard()
    assert(boot_id, "Could not read the current boot ID")
    local was_disabled = disabled_this_boot()
    if was_disabled then
      assert(os.remove(marker))
    else
      local file = assert(io.open(marker, "w"))
      assert(file:write(boot_id, "\n"))
      assert(file:close())
    end
    hl.device({name = device, enabled = was_disabled})
  end

  hl.device({name = device, enabled = not disabled_this_boot()})
end
