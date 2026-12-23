-- The Hyprland of tests/lab/lab: no animations and no decoration of its own, plus Omarchy's workspaces on request.
hl.monitor({ output = "", mode = "1920x1080@60", position = "auto", scale = 1 })
hl.config({
  debug = { disable_logs = false, enable_stdout_logs = true },
  misc = { disable_hyprland_logo = true, disable_splash_rendering = true },
  ecosystem = { no_donation_nag = true, no_update_news = true },
  animations = { enabled = false },
  xwayland = { enabled = false },
  input = { kb_layout = os.getenv("XKB_DEFAULT_LAYOUT") or "us", follow_mouse = 1 },
})

if os.getenv("LAB_OMARCHY") == "omarchy" then
  dofile((os.getenv("OMARCHY_PATH") or "/usr/share/omarchy") .. "/default/hypr/bootstrap.lua")
  require("default.hypr.helpers")
  require("default.hypr.monitor-workspaces")
end
