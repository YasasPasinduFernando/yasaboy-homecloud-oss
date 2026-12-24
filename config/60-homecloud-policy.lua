-- Yasaboy HomeCloud WirePlumber 0.4.17 policy drop-in
-- Prevents stream-restore from pinning browser/conferencing or voxl streams back
-- to stale ALSA targets or -1 metadata entries, and prioritizes HomeCloud Remote Camera.

if stream_defaults and stream_defaults.rules then
  for _, app in ipairs({
    "Firefox",
    "Google Chrome",
    "Google Chrome input",
    "Chromium",
    "Chromium input",
    "ZOOM VoiceEngine",
    "WEBRTC VoiceEngine",
    "Microsoft Teams",
    "voxl",
    "voxl-mic",
    "voxl-mic-0",
    "voxl-mic-92",
  }) do
    table.insert(stream_defaults.rules, {
      matches = {
        { { "application.name", "equals", app } },
      },
      apply_properties = {
        ["state.restore-target"] = false,
      },
    })
  end

  table.insert(stream_defaults.rules, {
    matches = {
      { { "node.name", "matches", "voxl*" } },
    },
    apply_properties = {
      ["state.restore-target"] = false,
    },
  })
end

if v4l2_monitor and v4l2_monitor.rules then
  table.insert(v4l2_monitor.rules, {
    matches = {
      { { "api.v4l2.cap.card", "equals", "HomeCloud Remote Camera" } },
      { { "api.v4l2.path", "equals", "/dev/video10" } },
    },
    apply_properties = {
      ["priority.session"] = 3000,
      ["priority.driver"] = 3000,
      ["node.description"] = "HomeCloud Remote Camera",
      ["node.nick"] = "HomeCloud Remote Camera",
    },
  })
end
