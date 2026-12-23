-- Exercise the real thumbnail script with deterministic helper and timer events.
local host = require "mp"
local native_utils = require "mp.utils"
local script = assert(os.getenv("STREAMEE_THUMBFAST_TEST_SCRIPT"))

local function session(hdr, color, track, extra)
    local messages, events, observers, timers, helpers, logs, seeks, osd, luts = {}, {}, {}, {}, {}, {}, {}, {}, {}
    local clock = 0
    local properties = {platform="windows", vid=1, path="http://127.0.0.1:1234/addon/local",
        ["demuxer-via-network"]=true, ["current-vo"]="gpu-next",
        ["current-tracks/video"]={codec="hevc"},
        ["video-dec-params"]={w=3840,h=2160}, ["video-out-params"]={w=3840,h=2160},
        ["video-params"]={rotate=0}, vf={}, duration=120}
    if hdr then properties["video-params"].gamma="pq" end
    for key, value in pairs(track or {}) do properties["current-tracks/video"][key]=value end
    if color then
        for _, name in ipairs({"video-params", "video-dec-params", "video-out-params"}) do
            for key, value in pairs(color) do properties[name][key]=value end
        end
    end
    for name, values in pairs(extra or {}) do
        if type(values)=="table" then
            for key, value in pairs(values) do properties[name][key]=value end
        else
            properties[name]=values
        end
    end
    local function timer(period, callback)
        local t = {period=period, callback=callback, enabled=true}
        function t:kill() self.enabled=false end
        function t:resume() self.enabled=true end
        function t:is_enabled() return self.enabled end
        timers[#timers+1] = t
        return t
    end
    local files = {}
    local pipe = {open=true, names={}}
    local fake = {
        utils={getpid=function() return 654321 end,
            format_json=native_utils.format_json,
            file_info=function(path) return files[path] and {size=files[path]} end},
        options={read_options=function(o)
            o.enabled=true; o.network=true; o.cache_only=true; o.mpv_path="test-mpv"
            o.hwdec="auto-copy"
        end},
        msg={}, get_time=function() return clock end,
        get_property=function(name) return properties[name] end,
        get_property_native=function(name, default)
            if properties[name]==nil then return default end
            return properties[name]
        end,
        get_property_number=function(name, default) return properties[name] or default end,
        command_native=function(command)
            if command[1]=="expand-path" then return command[2] end
        end, commandv=function(name, text)
            if name=="show-text" then osd[#osd+1]=text end
        end,
        command_native_async=function(command, callback)
            helpers[#helpers+1]={args=command.args, callback=callback}
            return #helpers
        end,
        abort_async_command=function() end,
        add_timeout=timer, add_periodic_timer=timer,
        register_script_message=function(name, callback) messages[name]=callback end,
        register_event=function(name, callback) events[name]=callback end,
        register_idle=function() end,
        observe_property=function(name, _, callback)
            observers[name]=callback
            if properties[name]~=nil then callback(name, properties[name]) end
        end,
        unobserve_property=function() end,
    }
    for _, level in ipairs({"info", "warn", "error"}) do
        fake.msg[level]=function(message) logs[#logs+1]=message end
    end
    local old_open, old_remove, old_rename = io.open, os.remove, os.rename
    io.open=function(path)
        if path:find("%.cube$") then
            local chunks = {}
            return {write=function(self, ...)
                for _, chunk in ipairs({...}) do chunks[#chunks+1]=chunk end
                return self
            end, close=function() luts[path]=table.concat(chunks) end}
        end
        assert(path:find("pipe", 1, true), "unexpected file access")
        if not pipe.open then return nil end
        pipe.names[#pipe.names+1]=path
        return {seek=function() return 0 end,
            write=function(self, command)
                if pipe.broken then return nil, "Broken pipe" end
                seeks[#seeks+1]=command
                return self
            end,
            flush=function() return true end, close=function() end}
    end
    os.remove=function(path) files[path]=nil; return true end
    os.rename=function(from, to) files[to]=files[from]; files[from]=nil; return true end
    mp=fake
    package.loaded["mp.utils"]=fake.utils
    package.loaded["mp.options"]=fake.options
    dofile(script)
    events["file-loaded"]()
    local function hover(time) messages.thumb(tostring(time), "1", "2") end
    local function write_frame()
        local output
        for _, arg in ipairs(helpers[#helpers].args) do
            if arg:sub(1,4)=="--o=" then output=arg:sub(5) end
        end
        files[assert(output)]=288*162*4
    end
    local function tick()
        for _, t in ipairs(timers) do
            if t.period==1/60 and t.enabled then t.callback() end
        end
    end
    local function render()
        write_frame()
        tick()
    end
    -- The request watchdog is the newest enabled timer of one second or more.
    local function watchdog()
        for i=#timers, 1, -1 do
            local t=timers[i]
            if t.enabled and t.period>=1 then return t end
        end
    end
    local function expire()
        local t=assert(watchdog(), "a request must have a watchdog")
        t.enabled=false
        clock=clock+t.period
        t.callback()
    end
    return {hover=hover, render=render, write_frame=write_frame, helpers=helpers, logs=logs, seeks=seeks, osd=osd, luts=luts,
        pipe=pipe, tick=tick, watchdog=watchdog, expire=expire,
        hide=function() messages.clear() end,
        advance=function() clock=clock+2 end,
        cleanup=function()
            events.shutdown()
            io.open, os.remove, os.rename=old_open, old_remove, old_rename
        end}
end

-- Decodes a PQ overlay value to linear light relative to SDR white.
local function pq_relative(e)
    local m1, m2, c1, c2, c3 = 2610/16384, 2523/4096*128, 3424/4096, 2413/4096*32, 2392/4096*32
    local p = e^(1/m2)
    return (math.max(p-c1, 0)/(c2-c3*p))^(1/m1)*10000/203
end

local function helper_filter(preview)
    for _, arg in ipairs(preview.helpers[#preview.helpers].args) do
        if arg:sub(1,5)=="--vf=" then return arg end
    end
end

local function has_arg(helper, value)
    for _, arg in ipairs(helper.args) do if arg==value then return true end end
    return false
end

local function tests()
    for _, case in ipairs({
        {hdr=false, color={primaries="bt.2020", gamma="bt.1886"}},
        {hdr=false, color={primaries="bt.709", gamma="bt.1886"}},
        {hdr=false, color={primaries="bt.2020"}},
        {hdr=true, color={primaries="bt.2020", gamma="pq"}},
        {hdr=true, color={primaries="bt.2020", gamma="hlg"}},
        {hdr=true, color={gamma="smpte2084"}},
        {hdr=true, color={transfer="arib-std-b67"}},
        {hdr=true, color={gamma="bt.1886", ["dovi-profile"]=8}},
        {hdr=true, color={gamma="bt.1886", hdr10plus=true}},
        {hdr=true, mode="dovi5", color={gamma="pq", colormatrix="dolbyvision", colorlevels="full"},
            track={["dolby-vision-profile"]=5}},
        {hdr=true, mode="dovi5", color={gamma="pq", colormatrix="dolbyvision", colorlevels="full"}},
        {hdr=true, mode="pq", range="tv", color={gamma="pq", colormatrix="dolbyvision", colorlevels="limited"},
            track={["dolby-vision-profile"]=8}},
        {hdr=true, mode="pq", range="pc", color={gamma="pq", colorlevels="full"}},
        {hdr=true, mode="hlg", color={gamma="hlg"}},
        {hdr=true, mode="pq", color={gamma="pq", w=1920, h=1080, dw=1920, dh=1080}},
    }) do
        local preview=session(false, case.color, case.track)
        preview.hover(10)
        local filter
        for _, arg in ipairs(preview.helpers[1].args) do
            if arg:sub(1,5)=="--vf=" then filter=arg end
        end
        assert(filter, "thumbnail helper must have a filter chain")
        if case.hdr then
            assert(filter:find("lut3d=file=", 1, true), "HDR must use the preview LUT: "..filter)
            assert(not filter:find("eq=gamma=", 1, true) and not filter:find("libplacebo", 1, true),
                "HDR LUT must replace the slow and the approximate paths")
            local lut_path, lut
            for path, text in pairs(preview.luts) do lut_path, lut = path, text end
            assert(lut and lut:sub(1, 15)=="LUT_3D_SIZE 33\n", "HDR LUT must be written")
            local _, rows = lut:gsub("\n", "")
            assert(rows==33*33*33+1, "HDR LUT must hold every grid point")
            assert(filter:find("file=%"..#lut_path.."%"..lut_path..":", 1, true), "LUT path must be length-quoted")
            if case.mode then
                assert(lut_path:find("-"..case.mode.."%d+%-"), "wrong HDR LUT mode: "..lut_path)
                assert((case.mode=="dovi5")==(filter:find("mergeplanes", 1, true)~=nil),
                    "only Dolby Vision profile 5 needs the IPT plane copy")
                if case.mode=="dovi5" then
                    -- Base layer I=0.75 at neutral chroma: grid point (24, 16, 16).
                    local row=0
                    for line in lut:gmatch("[^\n]+") do
                        if row==1+24+16*33+16*33*33 then
                            local r, g, b=line:match("^(%S+) (%S+) (%S+)$")
                            r, g, b=pq_relative(tonumber(r)), pq_relative(tonumber(g)), pq_relative(tonumber(b))
                            assert(math.max(r, g, b)<0.8, "profile 5 reshaping must stop bright base layers clipping: "..line)
                            assert(r>b, "profile 5 reshaping must not tint neutral base layers cyan: "..line)
                        end
                        row=row+1
                    end
                end
            end
            if case.range then
                assert(filter:find("in_color_matrix=bt2020:in_range="..case.range, 1, true),
                    "YCbCr HDR must not trust CUVID colour tags")
            end
        else
            assert(not next(preview.luts), "SDR must not write an HDR LUT")
            assert(not filter:find("lut3d", 1, true)
                and not filter:find("eq=gamma=", 1, true)
                and not filter:find("tonemap", 1, true)
                and not filter:find("libplacebo", 1, true), "SDR must not receive HDR processing")
        end
        preview.cleanup()
    end
    -- MPV gpu-next draws BGRA overlays in the displayed video color space.
    local hdr_color={gamma="pq", primaries="bt.2020", colorlevels="limited"}
    for _, case in ipairs({
        {encoding="pq2020"},
        {encoding="sdr", extra={["current-vo"]="gpu"}},
        {encoding="sdr", extra={["video-out-params"]={gamma="bt.1886", primaries="bt.709"}}},
        {encoding="hlg2020", color={gamma="hlg", primaries="bt.2020"}},
    }) do
        local preview=session(false, case.color or hdr_color, nil, case.extra)
        preview.hover(10)
        assert(helper_filter(preview):find("lut3d=file=", 1, true), "HDR source must use the preview LUT")
        local lut_path, lut
        for path, text in pairs(preview.luts) do lut_path, lut = path, text end
        assert(lut_path:find("-"..case.encoding..".cube", 1, true), "wrong overlay encoding: "..lut_path)
        local last=lut:match("([^\n]+)\n$")
        local v=tonumber(last:match("^(%S+)"))
        if case.encoding=="pq2020" then
            assert(math.abs(pq_relative(v)-1)<0.01, "HDR peak input must reach SDR white on HDR video: "..last)
        elseif case.encoding=="sdr" then
            assert(v>0.99, "HDR peak input must reach SDR white on SDR output: "..last)
        else
            assert(v>0.99, "HDR peak input must reach the HLG overlay peak: "..last)
        end
        preview.render()
        local logged=false
        for _, message in ipairs(preview.logs) do
            if message:find("preview_path=hdr_lut_pq_"..case.encoding, 1, true)
                or message:find("preview_path=hdr_lut_hlg_"..case.encoding, 1, true) then logged=true end
        end
        assert(logged, "render log must name the overlay encoding")
        preview.cleanup()
    end

    local s=session()
    s.hover(10); s.hover(20)
    s.helpers[1].callback(true, {status=1})
    assert(#s.helpers==2, "CUVID failure must restart the helper")
    assert(has_arg(s.helpers[2], "--hwdec=auto-copy"), "fallback must use copy-back decoding")
    assert(has_arg(s.helpers[2], "--start=20"), "fallback must service the newest hover")
    assert(s.seeks[#s.seeks]:find("seek 20 ", 1, true), "fallback seek must match its issued timestamp")
    s.render()
    assert(s.logs[#s.logs]:find("request_time=20.000", 1, true), "render must retain the correct timestamp")
    assert(has_arg(s.helpers[2], "--cache=no"))
    assert(s.helpers[2].args[#s.helpers[2].args]:find("streamee-cache-only=1", 1, true))
    s.cleanup()

    s=session(true)
    s.hover(10)
    s.helpers[1].callback(true, {status=1})
    s.helpers[2].callback(true, {status=1})
    s.advance(); s.hover(10)
    assert(#s.helpers==3, "a failed fallback must allow the same hover to retry")
    local filter
    for _, arg in ipairs(s.helpers[3].args) do
        if arg:sub(1,5)=="--vf=" then filter=arg end
    end
    assert(filter and filter:find("lut3d=file=", 1, true), "transient failure must preserve HDR conversion")
    s.cleanup()

    -- A cache-only miss (local proxy 425) makes the helper exit with 2 for
    -- every decoder. It must not disable CUVID resize or show a setup error.
    s=session()
    s.hover(10)
    assert(has_arg(s.helpers[1], "--vd=hevc_cuvid"), "4K HEVC must start with CUVID resize")
    s.helpers[1].callback(true, {status=2})
    assert(#s.helpers==2 and has_arg(s.helpers[2], "--hwdec=auto-copy"), "first failure retries copy-back")
    s.helpers[2].callback(true, {status=2})
    s.advance(); s.hover(10)
    assert(#s.helpers==3 and has_arg(s.helpers[3], "--vd=hevc_cuvid"),
        "a cache miss on both decoders must keep CUVID resize enabled")
    assert(#s.osd==0, "a helper that ran must never show a setup error: "..tostring(s.osd[1]))
    for _, message in ipairs(s.logs) do
        assert(not message:find("subprocess failed", 1, true), "cache miss must not be logged as a spawn failure")
    end
    s.cleanup()

    -- Copy-back rendering after a CUVID failure confirms the decoder fault.
    s=session()
    s.hover(10)
    s.helpers[1].callback(true, {status=2})
    s.render()
    s.helpers[2].callback(true, {status=0})
    s.advance(); s.hover(40)
    assert(not has_arg(s.helpers[#s.helpers], "--vd=hevc_cuvid"), "confirmed CUVID failure stays on copy-back")
    s.cleanup()

    s=session()
    s.hover(10); s.write_frame()
    s.helpers[1].callback(true, {status=0})
    local rendered=false
    for _, message in ipairs(s.logs) do
        assert(not message:find("helper_eof", 1, true), "completed frame must not become a cache miss")
        if message:find("preview rendered:", 1, true) then rendered=true end
    end
    assert(rendered, "helper exit must collect the final frame before stopping the poll")
    s.cleanup()

    s=session()
    s.hover(10); s.render()
    s.helpers[1].callback(true, {status=0})
    s.hover(20)
    assert(#s.helpers==2, "an exited helper must never be reused")
    s.cleanup()

    s=session()
    s.hover(10); s.render(); s.hover(20); s.hover(30)
    s.helpers[1].callback(false, nil)
    assert(#s.helpers==2, "failure after a successful render must service the queued hover")
    assert(has_arg(s.helpers[2], "--start=30"))
    s.cleanup()

    s=session()
    s.hover(10); s.hover(20)
    s.helpers[1].callback(true, {status=0})
    assert(#s.helpers==2, "EOF must service the queued hover immediately")
    s.helpers[1].callback(true, {status=0})
    s.render()
    assert(s.logs[#s.logs]:find("request_time=20.000", 1, true), "stale callback must not cancel recovery")
    s.cleanup()

    -- An overloaded computer can need seconds to start a helper. The cold
    -- limit must cover that, or each helper is stopped before its first frame.
    s=session(true)
    s.hover(10)
    local cold=s.watchdog().period
    assert(cold>=8, "a cold start needs a long limit: "..cold)
    s.hover(20)
    assert(#s.helpers==1, "a slow cold start must not be restarted by a new hover")
    s.render()
    assert(s.seeks[#s.seeks]:find("seek 20 ", 1, true), "the first frame must release the newest hover")
    assert(s.watchdog().period<cold, "a warm helper needs a shorter limit")
    s.cleanup()

    -- A stuck GPU decoder must not stop the next helper too, and the same
    -- position must recover without another hover (a paused OSC sends none).
    s=session(true)
    local function pipe_name(helper)
        for _, arg in ipairs(helper.args) do
            local name=arg:match("^%-%-input%-ipc%-server=(.+)")
            if name then return name end
        end
    end
    s.hover(10); s.expire()
    assert(#s.helpers==2 and has_arg(s.helpers[2], "--start=10"), "a timeout must retry the visible position")
    assert(has_arg(s.helpers[2], "--hwdec=no") and not has_arg(s.helpers[2], "--vd=hevc_cuvid"),
        "a timeout must move the retry to CPU decoding")
    assert(has_arg(s.helpers[2], "--hr-seek=no"), "4K CPU decoding must use keyframe previews")
    assert(pipe_name(s.helpers[1])~=pipe_name(s.helpers[2]), "each helper needs its own pipe name")
    s.render(); s.hover(30)
    assert(s.pipe.names[#s.pipe.names]:find(pipe_name(s.helpers[2]), 1, true), "seeks must use the live helper's pipe")
    s.cleanup()

    s=session()
    s.hover(10); s.expire(); s.expire()
    assert(#s.helpers==2, "the same position must not restart helpers without end")
    s.cleanup()

    s=session()
    s.hover(10); s.hide(); s.expire()
    assert(#s.helpers==1, "a hidden preview must not start another helper")
    s.cleanup()

    -- A busy or broken pipe must not lose the seek of a warm helper.
    for _, fault in ipairs({"closed", "broken"}) do
        s=session()
        -- A real cold helper has no pipe during its first request.
        if fault=="closed" then s.pipe.open=false end
        s.hover(10); s.render()
        if fault=="broken" then s.pipe.broken=true end
        local sent=#s.seeks
        s.hover(20); s.tick()
        assert(#s.seeks==sent, "the test pipe must reject the seek")
        s.pipe.open, s.pipe.broken=true, false
        s.tick()
        assert(#s.seeks==sent+1 and s.seeks[#s.seeks]:find("seek 20 ", 1, true), fault.." pipe must get the seek again")
        s.tick()
        assert(#s.seeks==sent+1, "a delivered seek must not repeat")
        s.cleanup()
    end
end

local ok, message=pcall(tests)
mp=host
if ok then host.msg.info("Thumbfast recovery tests passed") else host.msg.error(message) end
host.commandv("quit", ok and 0 or 1)
