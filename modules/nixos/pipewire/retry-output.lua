-- Suspend clears the started flag left behind by a failed transport acquire.
-- The ordinary idle timer may be cancelled by playback before it fires.
local settings = (...):parse (1)
local attempts = {}

SimpleEventHook {
  name = "bluez/retry-output",
  after = { "node/suspend-node" },
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-state-changed" },
      Constraint { "media.class", "=", "Audio/Sink" },
      Constraint { "node.name", "matches", "bluez_output.*" },
    },
  },
  execute = function (event)
    if event:get_properties ()["event.subject.new-state"] ~= "error" then
      return
    end
    local node = event:get_subject ()
    if (node:get_active_features () & Feature.Proxy.BOUND) == 0 then
      return
    end

    -- Bound ids can be reused after unplug. Count only this node's errors.
    local serial = node.properties["object.serial"]
    local entry = attempts[serial]
    if not entry then
      entry = { count = 0 }
      attempts[serial] = entry
      entry.expiry = Core.timeout_add (settings["window-ms"], function ()
        attempts[serial] = nil
        return false
      end)
    end
    if entry.count < settings.limit then
      entry.count = entry.count + 1
      node:send_command ("Suspend")
    end
  end,
}:register ()
