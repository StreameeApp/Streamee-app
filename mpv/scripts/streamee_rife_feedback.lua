-- Report presentation health to Streamee's RIFE VapourSynth filter.
--
-- RIFE runs inside VapourSynth and cannot see whether MPV displayed its frames
-- on time. When interpolated frames arrive late, MPV drops them to stay in
-- audio sync, which the filter would otherwise read as healthy throughput.
-- Publishing MPV's dropped-frame count and A/V offset lets the filter switch
-- to source frames as soon as playback falls behind.

if os.getenv("STREAMEE_RIFE_REALTIME") ~= "1" then
    return
end

local utils = require "mp.utils"

local directory = os.getenv("STREAMEE_RIFE_STATE_DIR") or os.getenv("TEMP") or "."
local path = utils.join_path(directory, "streamee-rife-" .. utils.getpid() .. "-feedback.json")
local drops = 0
local sequence = 0
local last_write = -1

local function publish()
    -- A burst of drops changes the counter every frame; the timer below
    -- writes whatever this throttle skipped.
    local now = mp.get_time()
    if now - last_write < 0.05 then
        return
    end
    last_write = now
    sequence = sequence + 1
    local file = io.open(path, "w")
    if not file then
        return
    end
    -- One small write keeps partial reads rare; the reader ignores malformed
    -- content and waits for the next update.
    file:write(utils.format_json({
        pid = utils.getpid(),
        sequence = sequence,
        drops = drops,
        avsync = mp.get_property_number("avsync"),
        paused = mp.get_property_bool("pause", false),
        updatedAt = os.time(),
    }))
    file:close()
end

mp.observe_property("frame-drop-count", "number", function(_, value)
    drops = value or 0
    publish()
end)

mp.add_periodic_timer(0.1, publish)

mp.register_event("shutdown", function()
    os.remove(path)
end)
