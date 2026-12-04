-- based on mpv-osc-modern by cyl0
-- https://github.comcyl0/ModernX/

-- forked and modifed by LitCast
-- https://github.com/LitCastVlog/MPV-Plex-Inspired-OSC-Theme

local assdraw = require 'mp.assdraw'
local msg = require 'mp.msg'
local opt = require 'mp.options'
local utils = require 'mp.utils'
local streamee_hdr_state = 'off'
local streamee_svp_enabled = false
-- Episode list that Streamee publishes for the current show or playlist:
-- { current = {season, episode}, episodes = {{season, episode, title, playlist_index}} }
local streamee_episode_list = nil
-- The file that played when the app sent the episode list.
local streamee_episode_list_path = nil

--
-- Parameters
--
-- default user option values
-- may change them in osc.conf
local user_opts = {
    showwindowed = true,        -- show OSC when windowed?
    showfullscreen = true,      -- show OSC when fullscreen?
    idlescreen = true,          -- draw logo and text when idle
    scalewindowed = 1.0,        -- scaling of the controller when windowed
    scalefullscreen = 1.0,      -- scaling of the controller when fullscreen
    scaleforcedwindow = 2.0,    -- scaling when rendered on a forced window
    vidscale = true,            -- scale the controller with the video?
    hidetimeout = 3000,        -- duration in ms until the OSC hides if no
                                -- mouse movement. enforced non-negative for the
                                -- user, but internally negative is 'always-on'.
    fadeduration = 200,         -- duration of fade out in ms, 0 = no fade
    minmousemove = 2,           -- minimum amount of pixels the mouse has to
                                -- move between ticks to make the OSC show up
    iamaprogrammer = false,     -- use native mpv values and disable OSC
                                -- internal track list management (and some
                                -- functions that depend on it)
    font = 'Segoe UI',		-- default osc font (installed on all Windows versions)
    seekbarhandlesize = 1.0,	-- size ratio of the slider handle, range 0 ~ 1
    seekrange = true,		-- show seekrange overlay
    seekrangealpha = 64,      	-- transparency of seekranges
    seekbarkeyframes = true,    -- use keyframes when dragging the seekbar
    showjump = false,            -- show "jump forward/backward 5 seconds" buttons 
                                -- shift+left-click to step 1 frame and 
                                -- right-click to jump 1 minute
    jumpamount = 5,             -- change the jump amount (in seconds by default)
    jumpiconnumber = true,      -- show different icon when jumpamount is 5, 10, or 30
    jumpmode = 'exact',         -- seek mode for jump buttons. e.g.
                                -- 'exact', 'relative+keyframes', etc.
    title = '${media-title}',   -- string compatible with property-expansion
                                -- to be shown as OSC title
    showtitle = true,		-- show title in OSC
    showonpause = false,         -- whether to disable the hide timeout on pause
    timetotal = true,          	-- display total time instead of remaining time?
    timems = false,             -- Display time down to millliseconds by default
    visibility = 'auto',        -- only used at init to set visibility_mode(...)
    windowcontrols = 'auto',    -- whether to show window controls
    greenandgrumpy = false,     -- disable santa hat
    language = 'eng',		-- eng=English, chs=Chinese
    volumecontrol = false,       -- whether to show mute button and volumne slider
    keyboardnavigation = false, -- enable directional keyboard navigation
    chapter_fmt = "Chapter: %s", -- chapter print format for seekbar-hover. "no" to disable
}

-- Icons for jump button depending on jumpamount 
local jumpicons = { 
    [5] = {'\239\142\177', '\239\142\163'}, 
    [10] = {'\239\142\175', '\239\142\161'}, 
    [30] = {'\239\142\176', '\239\142\162'}, 
    default = {'\239\142\178	', '\239\142\178'}, -- second icon is mirrored in layout() 
} 

local icons = {
  previous = '\239\142\181',
  next = '\239\142\180',
  play = '\239\142\170',
  pause = '\239\142\167',
  backward = '\239\142\160',
  forward = '\239\142\159',
  audio = '\239\142\183',
  volume = '\239\142\188',
  volume_mute = '\239\142\187',
  sub = '\239\143\147',
  minimize = '\239\133\172',
  fullscreen = '\239\133\173',  
  info = '',
  episodes = '',
  check = '',
  circle = '',
  circle_dot = '',
  caret_down = '',
  caret_right = '',
  caret_left = '',
}

-- Localization
local language = {
	['eng'] = {
	    welcome = '{\\fs24\\1c&H0&\\1c&HFFFFFF&}Drop files or URLs to play.',  -- this text appears when mpv starts
		off = 'OFF',
		na = 'n/a',
		none = 'none',
		video = 'Video',
		audio = 'Audio',
		subtitle = 'Subtitle',
		available = 'Available ',
		track = ' Tracks:',
		playlist = 'Playlist',
		nolist = 'Empty playlist.',
		chapter = 'Chapter',
		nochapter = 'No chapters.',
	},
	['chs'] = {
		welcome = '{\\1c&H00\\bord0\\fs30\\fn微软雅黑 light\\fscx125}MPV{\\fscx100} 播放器',  -- this text appears when mpv starts
		off = '关闭',
		na = 'n/a',
		none = '无',
		video = '视频',
		audio = '音频',
		subtitle = '字幕',
		available = '可选',
		track = '：',
		playlist = '播放列表',
		nolist = '无列表信息',
		chapter = '章节',
		nochapter = '无章节信息',
	},
	['pl'] = {
	    welcome = '{\\fs24\\1c&H0&\\1c&HFFFFFF&}Upuść plik lub łącze URL do odtworzenia.',  -- this text appears when mpv starts
		off = 'WYŁ.',
		na = 'n/a',
		none = 'nic',
		video = 'Wideo',
		audio = 'Ścieżka audio',
		subtitle = 'Napisy',
		available = 'Dostępne ',
		track = ' Ścieżki:',
		playlist = 'Lista odtwarzania',
		nolist = 'Lista odtwarzania pusta.',
		chapter = 'Rozdział',
		nochapter = 'Brak rozdziałów.',
	}
}
-- read options from config and command-line
opt.read_options(user_opts, 'osc', function(list) update_options(list) end)
-- apply lang opts
local texts = language[user_opts.language]
local osc_param = { -- calculated by osc_init()
    playresy = 0,                           -- canvas size Y
    playresx = 0,                           -- canvas size X
    display_aspect = 1,
    unscaled_y = 0,
    areas = {},
}

local osc_styles = {
    TransBg = '{\\blur100\\bord150\\1c&H000000&\\3c&H000000&}',
    SeekbarBg = '{\\blur0\\bord0\\1c&H2A2A2A&}',
    SeekbarSegmentGap = '{\\blur0\\bord0\\1c&H000000&}',
    SeekbarFg = '{\\blur1\\bord1\\1c&H356BFF&}',
    SeekbarHandle = '{\\blur0\\bord1\\1c&H356BFF&\\3c&HF3F3F3&}',
    SeekbarChapterA = '{\\blur0\\bord0\\1c&H356BFF&}',
    SeekbarChapterB = '{\\blur0\\bord0\\1c&H163AB8&}',
    SeekbarChapterDimA = '{\\blur0\\bord0\\1c&H403B38&}',
    SeekbarChapterDimB = '{\\blur0\\bord0\\1c&H262220&}',
    SeekbarChapterSpecial = '{\\blur0\\bord0\\1c&HFFFFFF&}',
    SeekbarChapterSpecialDim = '{\\blur0\\bord0\\1c&HFFFFFF&}',
    SeekbarCached = '{\\blur0\\bord0.7\\1c&H243F8C&\\3c&H2F56C2&}',
    DelayLabel = '{\\blur0\\bord0\\shad0\\1c&HAAAAAA&\\fs12\\b1\\fn' .. user_opts.font .. '}',
    DelayCtrl = '{\\blur0\\bord0\\shad0\\1c&HFFFFFF&\\fs13\\b1\\fn' .. user_opts.font .. '}',
    VolumebarBg = '{\\blur0\\bord0\\1c&H999999&}',
    VolumebarFg = '{\\blur1\\bord1\\1c&HFFFFFF&}',
    Ctrl1 = '{\\blur0\\bord0\\1c&HFFFFFF&\\3c&HFFFFFF&\\fs36\\fnmaterial-design-iconic-font}',
    Ctrl2 = '{\\blur0\\bord0\\1c&HFFFFFF&\\3c&HFFFFFF&\\fs30\\fnmaterial-design-iconic-font}',
    Ctrl2Flip = '{\\blur0\\bord0\\1c&HFFFFFF&\\3c&HFFFFFF&\\fs30\\fnmaterial-design-iconic-font\\fry180',
    Ctrl3 = '{\\blur0\\bord0\\1c&HFFFFFF&\\3c&HFFFFFF&\\fs24\\fnmaterial-design-iconic-font}',
    Time = '{\\blur0\\bord0\\1c&HFFFFFF&\\3c&H000000&\\fs17\\fn' .. user_opts.font .. '}',
    StatusButton = '{\\blur0\\bord0\\shad0\\1c&HFFFFFF&\\fs15\\b1\\fn' .. user_opts.font .. '}',
    StatusButtonBorder = '{\\blur0.4\\bord1\\shad0\\1c&H000000&\\3c&HFFFFFF&}',
    Tooltip = '{\\blur1\\bord0.5\\1c&HFFFFFF&\\3c&H000000&\\fs18\\fn' .. user_opts.font .. '}',
    Title = '{\\blur1\\bord0.5\\1c&HFFFFFF&\\3c&H0\\fs30\\b1\\q2\\fn' .. user_opts.font .. '}',
    WinCtrl = '{\\blur1\\bord0.5\\1c&HFFFFFF&\\3c&H0\\fs20\\fnmpv-osd-symbols}',
    elementDown = '{\\1c&H999999&}',
    elementHighlight = '{\\blur1\\bord1\\1c&H999999&}', 
    TrackMenuBg = '{\\blur0.6\\bord1\\shad0\\1c&H171717&\\3c&H666666&}',
    TrackMenuTitle = '{\\blur0\\bord0\\shad0\\1c&HAAAAAA&\\fs14\\b1\\fn' .. user_opts.font .. '}',
    TrackMenuItem = '{\\blur0\\bord0\\shad0\\1c&HD8D8D8&\\fs17\\fn' .. user_opts.font .. '}',
    TrackMenuItemSelected = '{\\blur0\\bord0\\shad0\\1c&H356BFF&\\fs17\\b1\\fn' .. user_opts.font .. '}',
    TrackMenuItemWatched = '{\\blur0\\bord0\\shad0\\1c&H8C8C8C&\\fs17\\fn' .. user_opts.font .. '}',
    TrackMenuItemMuted = '{\\blur0\\bord0\\shad0\\1c&H787878&\\fs17\\fn' .. user_opts.font .. '}',
    TrackMenuHeader = '{\\blur0\\bord0\\shad0\\1c&HC8C8C8&\\fs14\\b1\\fn' .. user_opts.font .. '}',
    TrackMenuRowSelected = '{\\blur0\\bord0\\shad0\\1c&H356BFF&}',
    TrackMenuRowHover = '{\\blur0\\bord0\\shad0\\1c&HFFFFFF&}',
    TrackMenuDivider = '{\\blur0\\bord0\\shad0\\1c&H4A4A4A&}',
    TrackMenuDetail = '{\\blur0\\bord0\\shad0\\1c&H8C8C8C&\\fs13\\b1\\fn' .. user_opts.font .. '}',
    TrackMenuScrollThumb = '{\\blur0\\bord0\\shad0\\1c&H9A9A9A&}',
    SeasonTab = '{\\blur0\\bord0\\shad0\\1c&HD0D0D0&\\fs15\\b1\\fn' .. user_opts.font .. '}',
    SeasonTabActive = '{\\blur0\\bord0\\shad0\\1c&H356BFF&\\fs15\\b1\\fn' .. user_opts.font .. '}',
    SeasonTabCurrent = '{\\blur0\\bord0\\shad0\\1c&HFFFFFF&\\fs15\\b1\\fn' .. user_opts.font .. '}',
    SeasonTabWatched = '{\\blur0\\bord0\\shad0\\1c&H808080&\\fs15\\b1\\fn' .. user_opts.font .. '}',
    SeasonTabArrow = '{\\blur0\\bord0\\shad0\\1c&HD0D0D0&\\fs18\\fnmaterial-design-iconic-font}',
    MessageBg = '{\\blur0\\bord1\\shad0\\1c&H151515&\\3c&H555555&}',
    MessageAccent = '{\\blur0\\bord0\\shad0\\1c&H356BFF&}',
    MessageText = '{\\blur0\\bord0\\shad0\\1c&HF2F2F2&\\fs20\\fn' .. user_opts.font .. '}',
    ControlActive = '{\\1c&H356BFF&\\3c&H356BFF&}',
    ControlHover = '{\\1c&H356BFF&\\3c&H356BFF&}',
    CardKicker = '{\\blur0\\bord0\\shad0\\1c&H356BFF&\\fs13\\b1\\fsp1\\fn' .. user_opts.font .. '}',
    CardTitle = '{\\blur0\\bord0\\shad0\\1c&HF2F2F2&\\fs19\\b1\\fn' .. user_opts.font .. '}',
    CardButton = '{\\blur0\\bord0\\shad0\\1c&HFFFFFF&\\fs15\\b1\\fn' .. user_opts.font .. '}',
    CardButtonMuted = '{\\blur0\\bord0\\shad0\\1c&HBABABA&\\fs15\\b1\\fn' .. user_opts.font .. '}',
    CardProgress = '{\\blur0\\bord0\\shad0\\1c&H356BFF&}',
    PanelTrack = '{\\blur0\\bord0\\shad0\\1c&H4A4A4A&}',
    PanelIcon = '{\\blur0\\bord0\\shad0\\1c&HF2F2F2&\\fs20\\fnmaterial-design-iconic-font}',
    TrackTag = '{\\1c&H8C8C8C&\\fs12\\b1\\i0}',
    TooltipBg = '{\\blur0\\bord1\\shad0\\1c&H151515&\\3c&H555555&}',
    TooltipText = '{\\blur0\\bord0\\shad0\\1c&HF2F2F2&\\fs15\\fn' .. user_opts.font .. '}',
    StatusButtonOn = '{\\blur0\\bord0\\shad0\\1c&H356BFF&}',
    TitleShow = '{\\blur0.6\\bord0.5\\1c&HD8D8D8&\\3c&H0\\fs15\\b1\\fsp1\\q2\\fn' .. user_opts.font .. '}',
    TitleFile = '{\\blur0.5\\bord0.4\\1c&HA8A8A8&\\3c&H0\\fs13\\q2\\fn' .. user_opts.font .. '}',
    SeekbarIntro = '{\\blur0\\bord0\\1c&HE0B060&}',
    SeekbarIntroDim = '{\\blur0\\bord0\\1c&H705830&}',
    SeekbarRecap = '{\\blur0\\bord0\\1c&HE080B0&}',
    SeekbarRecapDim = '{\\blur0\\bord0\\1c&H704058&}',
    SeekbarOutro = '{\\blur0\\bord0\\1c&H40C0F0&}',
    SeekbarOutroDim = '{\\blur0\\bord0\\1c&H206078&}',
    SegmentFeedbackBg = '{\\blur0.8\\bord1\\shad0\\1c&H151515&\\3c&H555555&}',
    SegmentFeedbackTitle = '{\\blur0\\bord0\\shad0\\1c&HF2F2F2&\\fs19\\b1\\fn' .. user_opts.font .. '}',
    SegmentFeedbackAction = '{\\blur0\\bord0\\shad0\\1c&HFFFFFF&\\fs16\\b1\\fn' .. user_opts.font .. '}',
    SegmentFeedbackMuted = '{\\blur0\\bord0\\shad0\\1c&HBABABA&\\fs15\\fn' .. user_opts.font .. '}',
}

-- internal states, do not touch
local state = {
    showtime,                               -- time of last invocation (last mouse move)
    osc_visible = false,
    anistart,                               -- time when the animation started
    anitype,                                -- current type of animation
    animation,                              -- current animation alpha
    mouse_down_counter = 0,                 -- used for softrepeat
    active_element = nil,                   -- nil = none, 0 = background, 1+ = see elements[]
    active_event_source = nil,              -- the 'button' that issued the current event
    rightTC_trem = false,                   -- false: the end time; true: the time left
    mp_screen_sizeX, mp_screen_sizeY,       -- last screen-resolution, to detect resolution changes to issue reINITs
    initREQ = false,                        -- is a re-init request pending?
    last_mouseX, last_mouseY,               -- last mouse position, to detect significant mouse movement
    mouse_in_window = false,
    message_text,
    message_hide_timer,
    fullscreen = false,
    tick_timer = nil,
    tick_last_time = 0,                     -- when the last tick() was run
    hide_timer = nil,
    cache_state = nil,
    idle = false,
    enabled = true,
    input_enabled = true,
    topinput_enabled = false,
    showhide_enabled = false,
    window_controls_enabled = false,
    cursor_forced_hidden = false,
    cursor_autohide_restore = nil,
    cursor_restore_generation = 0,
    dmx_cache = 0,
    border = true,
    maximized = false,
    osd = mp.create_osd_overlay('ass-events'),
    mute = false,
    lastvisibility = user_opts.visibility,	-- save last visibility on pause if showonpause
    fulltime = user_opts.timems,
    highlight_element = 'cy_audio',
    chapter_list = {},                      -- sorted by time
    detected_segments = {},                 -- renderer-resolved intro/recap/outro ranges
    track_menu_type = nil,
    track_menu_first = 1,
    episode_menu_open_season = nil,         -- nil: the season that plays now
    episode_tab_first = 1,                  -- first visible season tab
    message_measured_text = nil,
    message_measured_width = 0,
    segment_feedback_prompt = nil,
    segment_feedback_timer = nil,
}

local thumbfast = {
    width = 0,
    height = 0,
    disabled = true,
    available = false
}
local thumbfast_requested_last = false

local function clear_thumbfast()
    if thumbfast_requested_last then
        mp.commandv("script-message-to", "thumbfast", "clear")
        thumbfast_requested_last = false
    end
end

local window_control_box_width = 138
local tick_delay = 0.03
local track_menu_escape_binding = 'streamee-track-menu-close'
local track_menu_max_visible = 12
local track_menu_row_height = 28
local track_menu_width = 360
local episode_menu_width = 440
local episode_menu_title_chars = 44

local is_december = os.date("*t").month == 12

--- Automatically disable OSC
local builtin_osc_enabled = mp.get_property_native('osc')
if builtin_osc_enabled then
    mp.set_property_native('osc', false)
end

--


-- WindowControl helpers
function window_controls_enabled()
    val = user_opts.windowcontrols
    if val == 'auto' then
        return (not state.border) or state.fullscreen
    else
        return val ~= 'no'
    end
end

function set_window_controls_enabled(enabled)
    if state.window_controls_enabled == enabled then
        return
    end

    state.window_controls_enabled = enabled
    if enabled then
        mp.enable_key_bindings('window-controls')
    else
        mp.disable_key_bindings('window-controls')
    end
end



function build_keyboard_controls()

    -- prepare the main button row
    local bottom_button_line = {}
	table.insert(bottom_button_line, 'cy_sub')
    table.insert(bottom_button_line, 'cy_audio')
    table.insert(bottom_button_line, 'tog_hdr')
    table.insert(bottom_button_line, 'restart_svp')
    table.insert(bottom_button_line, 'pl_prev')
    table.insert(bottom_button_line, 'playpause')
    table.insert(bottom_button_line, 'pl_next')
    table.insert(bottom_button_line, 'episode_list')
    table.insert(bottom_button_line, 'tog_info')
    table.insert(bottom_button_line, 'tog_fs')

    -- build up the main mapping object
    local mapping = {}
    if window_controls_enabled() then
        table.insert(mapping, {
            'minimize',
            'maximize',
            'close'
        })
    end
    table.insert(mapping, {
        'seekbar'
    })
    table.insert(mapping, bottom_button_line)

    return mapping
end


--
-- Helperfunctions
--

function set_osd(res_x, res_y, text)
    if state.osd.res_x == res_x and
       state.osd.res_y == res_y and
       state.osd.data == text then
        return
    end
    state.osd.res_x = res_x
    state.osd.res_y = res_y
    state.osd.data = text
    state.osd.z = 1000
    state.osd:update()
end

-- scale factor for translating between real and virtual ASS coordinates
function get_virt_scale_factor()
    local w, h = mp.get_osd_size()
    if w <= 0 or h <= 0 then
        return 0, 0
    end
    return osc_param.playresx / w, osc_param.playresy / h
end

-- return mouse position in virtual ASS coordinates (playresx/y)
function get_virt_mouse_pos()
    if state.mouse_in_window then
        local sx, sy = get_virt_scale_factor()
        local x, y = mp.get_mouse_pos()
        return x * sx, y * sy
    else
        return -1, -1
    end
end

function set_virt_mouse_area(x0, y0, x1, y1, name)
    local sx, sy = get_virt_scale_factor()
    mp.set_mouse_area(x0 / sx, y0 / sy, x1 / sx, y1 / sy, name)
end

function scale_value(x0, x1, y0, y1, val)
    local m = (y1 - y0) / (x1 - x0)
    local b = y0 - (m * x0)
    return (m * val) + b
end

-- returns hitbox spanning coordinates (top left, bottom right corner)
-- according to alignment
function get_hitbox_coords(x, y, an, w, h)

    local alignments = {
      [1] = function () return x, y-h, x+w, y end,
      [2] = function () return x-(w/2), y-h, x+(w/2), y end,
      [3] = function () return x-w, y-h, x, y end,

      [4] = function () return x, y-(h/2), x+w, y+(h/2) end,
      [5] = function () return x-(w/2), y-(h/2), x+(w/2), y+(h/2) end,
      [6] = function () return x-w, y-(h/2), x, y+(h/2) end,

      [7] = function () return x, y, x+w, y+h end,
      [8] = function () return x-(w/2), y, x+(w/2), y+h end,
      [9] = function () return x-w, y, x, y+h end,
    }

    return alignments[an]()
end

function get_hitbox_coords_geo(geometry)
    return get_hitbox_coords(geometry.x, geometry.y, geometry.an,
        geometry.w, geometry.h)
end

function get_element_hitbox(element)
    local hitbox = element.mouse_hitbox or element.hitbox
    return hitbox.x1, hitbox.y1, hitbox.x2, hitbox.y2
end

function mouse_hit(element)
    return mouse_hit_coords(get_element_hitbox(element))
end

function mouse_hit_coords(bX1, bY1, bX2, bY2)
    local mX, mY = get_virt_mouse_pos()
    return (mX >= bX1 and mX <= bX2 and mY >= bY1 and mY <= bY2)
end

function limit_range(min, max, val)
    if val > max then
        val = max
    elseif val < min then
        val = min
    end
    return val
end

-- translate value into element coordinates
function get_slider_ele_pos_for(element, val)

    local ele_pos = scale_value(
        element.slider.min.value, element.slider.max.value,
        element.slider.min.ele_pos, element.slider.max.ele_pos,
        val)

    return limit_range(
        element.slider.min.ele_pos, element.slider.max.ele_pos,
        ele_pos)
end

-- Map painted ranges across the complete track. The thumb itself stays inset
-- so it remains fully visible and keeps the existing seek interaction bounds.
function get_slider_fill_pos_for(element, val)
    local ele_pos = scale_value(
        element.slider.min.value, element.slider.max.value,
        0, element.layout.geometry.w,
        val)

    return limit_range(0, element.layout.geometry.w, ele_pos)
end

-- translates global (mouse) coordinates to value
function get_slider_value_at(element, glob_pos)

    local val = scale_value(
        element.slider.min.glob_pos, element.slider.max.glob_pos,
        element.slider.min.value, element.slider.max.value,
        glob_pos)

    return limit_range(
        element.slider.min.value, element.slider.max.value,
        val)
end

-- get value at current mouse position
function get_slider_value(element)
    return get_slider_value_at(element, get_virt_mouse_pos())
end

function countone(val)
    if not (user_opts.iamaprogrammer) then
        val = val + 1
    end
    return val
end

-- multiplies two alpha values, formular can probably be improved
function mult_alpha(alphaA, alphaB)
    return 255 - (((1-(alphaA/255)) * (1-(alphaB/255))) * 255)
end

function add_area(name, x1, y1, x2, y2)
    -- create area if needed
    if (osc_param.areas[name] == nil) then
        osc_param.areas[name] = {}
    end
    table.insert(osc_param.areas[name], {x1=x1, y1=y1, x2=x2, y2=y2})
end

function ass_append_alpha(ass, alpha, modifier)
    local ar = {}

    for ai, av in pairs(alpha) do
        av = mult_alpha(av, modifier)
        if state.animation then
            av = mult_alpha(av, state.animation)
        end
        ar[ai] = av
    end

    ass:append(string.format('{\\1a&H%X&\\2a&H%X&\\3a&H%X&\\4a&H%X&}',
               ar[1], ar[2], ar[3], ar[4]))
end

function ass_draw_cir_cw(ass, x, y, r)
	ass:round_rect_cw(x-r, y-r, x+r, y+r, r)
end

function ass_draw_rr_h_cw(ass, x0, y0, x1, y1, r1, hexagon, r2)
    if hexagon then
        ass:hexagon_cw(x0, y0, x1, y1, r1, r2)
    else
        ass:round_rect_cw(x0, y0, x1, y1, r1, r2)
    end
end

function ass_draw_rr_h_ccw(ass, x0, y0, x1, y1, r1, hexagon, r2)
    if hexagon then
        ass:hexagon_ccw(x0, y0, x1, y1, r1, r2)
    else
        ass:round_rect_ccw(x0, y0, x1, y1, r1, r2)
    end
end


--
-- Tracklist Management
--

local nicetypes = {video = texts.video, audio = texts.audio, sub = texts.subtitle}

-- updates the OSC internal playlists, should be run each time the track-layout changes
function update_tracklist()
    local tracktable = mp.get_property_native('track-list', {})

    -- by osc_id
    tracks_osc = {}
    tracks_osc.video, tracks_osc.audio, tracks_osc.sub = {}, {}, {}
    -- by mpv_id
    tracks_mpv = {}
    tracks_mpv.video, tracks_mpv.audio, tracks_mpv.sub = {}, {}, {}
    for n = 1, #tracktable do
        if not (tracktable[n].type == 'unknown') then
            local type = tracktable[n].type
            local mpv_id = tonumber(tracktable[n].id)

            -- by osc_id
            table.insert(tracks_osc[type], tracktable[n])

            -- by mpv_id
            tracks_mpv[type][mpv_id] = tracktable[n]
            tracks_mpv[type][mpv_id].osc_id = #tracks_osc[type]
        end
    end
end

-- return a nice list of tracks of the given type (video, audio, sub)
function get_tracklist(type)
    local msg = texts.available .. nicetypes[type] .. texts.track
    if #tracks_osc[type] == 0 then
        msg = msg .. texts.none
    else
        for n = 1, #tracks_osc[type] do
            local track = tracks_osc[type][n]
            local lang, title, selected = 'unknown', '', '○'
            if not(track.lang == nil) then lang = track.lang end
            if not(track.title == nil) then title = track.title end
            if (track.id == tonumber(mp.get_property(type))) then
                selected = '●'
            end
            msg = msg..'\n'..selected..' '..n..': ['..lang..'] '..title
        end
    end
    return msg
end

-- relatively change the track of given <type> by <next> tracks
    --(+1 -> next, -1 -> previous)
function set_track(type, next)
    local current_track_mpv, current_track_osc
    if (mp.get_property(type) == 'no') then
        current_track_osc = 0
    else
        current_track_mpv = tonumber(mp.get_property(type))
        current_track_osc = tracks_mpv[type][current_track_mpv].osc_id
    end
    local new_track_osc = (current_track_osc + next) % (#tracks_osc[type] + 1)
    local new_track_mpv
    if new_track_osc == 0 then
        new_track_mpv = 'no'
    else
        new_track_mpv = tracks_osc[type][new_track_osc].id
    end

    mp.commandv('set', type, new_track_mpv)

--	if (new_track_osc == 0) then
--        show_message(nicetypes[type] .. ' Track: none')
--    else
--        show_message(nicetypes[type]  .. ' Track: '
--            .. new_track_osc .. '/' .. #tracks_osc[type]
--            .. ' ['.. (tracks_osc[type][new_track_osc].lang or 'unknown') ..'] '
--            .. (tracks_osc[type][new_track_osc].title or ''))
--    end
end

-- get the currently selected track of <type>, OSC-style counted
function get_track(type)
    local track = mp.get_property(type)
    if track ~= 'no' and track ~= nil then
        local tr = tracks_mpv[type][tonumber(track)]
        if tr then
            return tr.osc_id
        end
    end
    return 0
end

local function track_menu_safe_text(value)
    return tostring(value or '')
        :gsub('[\r\n\t]', ' ')
        :gsub('\\', '/')
        :gsub('{', '(')
        :gsub('}', ')')
end

local language_names = {
    en = 'English', eng = 'English', fr = 'French', fre = 'French', fra = 'French',
    de = 'German', ger = 'German', deu = 'German', es = 'Spanish', spa = 'Spanish',
    it = 'Italian', ita = 'Italian', pt = 'Portuguese', por = 'Portuguese',
    ja = 'Japanese', jpn = 'Japanese', ko = 'Korean', kor = 'Korean',
    zh = 'Chinese', chi = 'Chinese', zho = 'Chinese', ru = 'Russian', rus = 'Russian',
    nl = 'Dutch', dut = 'Dutch', nld = 'Dutch', sv = 'Swedish', swe = 'Swedish',
    no = 'Norwegian', nor = 'Norwegian', nb = 'Norwegian', nob = 'Norwegian',
    da = 'Danish', dan = 'Danish', fi = 'Finnish', fin = 'Finnish',
    pl = 'Polish', pol = 'Polish', tr = 'Turkish', tur = 'Turkish',
    ar = 'Arabic', ara = 'Arabic', he = 'Hebrew', heb = 'Hebrew', hi = 'Hindi', hin = 'Hindi',
    th = 'Thai', tha = 'Thai', id = 'Indonesian', ind = 'Indonesian',
    ms = 'Malay', may = 'Malay', msa = 'Malay', vi = 'Vietnamese', vie = 'Vietnamese',
    cs = 'Czech', cze = 'Czech', ces = 'Czech', hu = 'Hungarian', hun = 'Hungarian',
    el = 'Greek', gre = 'Greek', ell = 'Greek', ro = 'Romanian', rum = 'Romanian', ron = 'Romanian',
    uk = 'Ukrainian', ukr = 'Ukrainian', bg = 'Bulgarian', bul = 'Bulgarian',
    hr = 'Croatian', hrv = 'Croatian', sr = 'Serbian', srp = 'Serbian',
    sk = 'Slovak', slo = 'Slovak', slk = 'Slovak', sl = 'Slovenian', slv = 'Slovenian',
    fa = 'Persian', per = 'Persian', fas = 'Persian', ta = 'Tamil', tam = 'Tamil',
    te = 'Telugu', tel = 'Telugu', tl = 'Filipino', fil = 'Filipino',
}

local codec_names = {
    eac3 = 'E-AC3', ac3 = 'AC3', truehd = 'TrueHD', dts = 'DTS', aac = 'AAC',
    flac = 'FLAC', opus = 'Opus', vorbis = 'Vorbis', mp3 = 'MP3', mp2 = 'MP2',
    pcm_s16le = 'PCM', pcm_s24le = 'PCM', alac = 'ALAC',
    subrip = 'SRT', srt = 'SRT', ass = 'ASS', ssa = 'SSA', webvtt = 'VTT', mov_text = 'Text',
    hdmv_pgs_subtitle = 'PGS', pgssub = 'PGS', dvd_subtitle = 'VobSub', dvdsub = 'VobSub',
    dvb_subtitle = 'DVB',
}

local function channel_label(count)
    count = tonumber(count)
    if not count or count <= 0 then return nil end
    if count == 1 then return 'Mono' end
    if count == 2 then return 'Stereo' end
    if count == 6 then return '5.1' end
    if count == 8 then return '7.1' end
    return count .. ' ch'
end

-- A track label: 'English · 5.1 · E-AC3 · Title', and short tags
-- (DEFAULT, FORCED, SDH, EXTERNAL) that show in grey after it.
local function track_menu_label(type, track, index)
    local lang = tostring(track.lang or ''):lower()
    local language = language_names[lang] or (lang ~= '' and lang ~= 'und' and lang:upper()) or nil

    local parts = {}
    if language then parts[#parts + 1] = language end
    if type == 'audio' then
        local channels = channel_label(track['demux-channel-count'] or track['audio-channels'])
        if channels then parts[#parts + 1] = channels end
    end
    local codec = track.codec and (codec_names[track.codec] or tostring(track.codec):upper()) or nil
    if codec then parts[#parts + 1] = codec end

    local title = track_menu_safe_text(track.title)
    if title ~= '' and title:lower() ~= (language or ''):lower() then
        parts[#parts + 1] = title
    end
    if #parts == 0 then
        parts[1] = string.format('%s %d', nicetypes[type], index)
    end

    local tags = {}
    if track.default then tags[#tags + 1] = 'DEFAULT' end
    if track.forced then tags[#tags + 1] = 'FORCED' end
    if track['hearing-impaired'] or title:upper():find('SDH', 1, true) then tags[#tags + 1] = 'SDH' end
    if track.external then tags[#tags + 1] = 'EXTERNAL' end

    return table.concat(parts, '  ·  '), table.concat(tags, '  ')
end

local function same_episode(a, season, episode)
    return type(a) == 'table'
        and tonumber(a.season) == season
        and tonumber(a.episode) == episode
end

-- Cuts text to about maxchars characters and adds '...'. UTF-8 safe.
local function truncate_menu_text(text, maxchars)
    local function count(value)
        return (value:len() + select(2, value:gsub('[^\128-\193]', '')) * 2) / 3
    end
    if count(text) <= maxchars then return text end
    local limit = math.max(0, maxchars - 3)
    while count(text) > limit do
        text = text:gsub('.[\128-\191]*$', '')
    end
    return text .. '...'
end

local function streamee_current_season(data, playlist_pos)
    if type(data.current) == 'table' and tonumber(data.current.season) then
        return tonumber(data.current.season)
    end
    for _, entry in ipairs(data.episodes) do
        if tonumber(entry.playlist_index) == playlist_pos then
            return tonumber(entry.season)
        end
    end
    return nil
end

-- Season key for files without a season number (for example extras).
local OTHER_SEASON = -1

-- The episode menu model. Streamee publishes the show's episodes (or the
-- files of a season pack) in user-data/streamee-episode-list. Without that
-- list, an MPV playlist of more than one file is shown instead.
-- A show with more than one season gets season tabs; the list shows only
-- the episodes of the open season.
local function episode_menu_model()
    local model = { items = {}, seasons = {}, tabs = false, title = 'PLAYLIST' }
    local playlist_pos = mp.get_property_number('playlist-pos', -1)
    local data = streamee_episode_list

    if type(data) == 'table' and type(data.episodes) == 'table' and #data.episodes > 0 then
        local by_key = {}
        for _, entry in ipairs(data.episodes) do
            local key = tonumber(entry.season) or OTHER_SEASON
            local season = by_key[key]
            if not season then
                season = { key = key, entries = {}, aired = 0, watched = 0 }
                if key == 0 then
                    season.label, season.name = 'SP', 'SPECIALS'
                elseif key == OTHER_SEASON then
                    season.label, season.name = 'MORE', 'MORE'
                else
                    season.label, season.name = 'S' .. key, 'SEASON ' .. key
                end
                by_key[key] = season
                table.insert(model.seasons, season)
            end
            table.insert(season.entries, entry)
            if entry.upcoming ~= true then
                season.aired = season.aired + 1
                if entry.watched == true then season.watched = season.watched + 1 end
            end
        end
        model.tabs = #model.seasons > 1
        model.max_rows = 0
        for _, season in ipairs(model.seasons) do
            model.max_rows = math.max(model.max_rows, #season.entries)
        end

        local current = streamee_current_season(data, playlist_pos) or OTHER_SEASON
        if not by_key[current] then current = model.seasons[1].key end
        local open = state.episode_menu_open_season
        if open == nil or not by_key[open] then open = current end
        model.current_season = current
        model.open_season = open

        for _, entry in ipairs(by_key[open].entries) do
            local season = tonumber(entry.season)
            local episode = tonumber(entry.episode)
            local playlist_index = tonumber(entry.playlist_index)
            local upcoming = entry.upcoming == true

            local selected = false
            if not upcoming then
                if playlist_index then
                    selected = playlist_index == playlist_pos
                else
                    selected = same_episode(data.current, season, episode)
                end
            end

            local title = track_menu_safe_text(entry.title)
            local label = episode and string.format('E%02d', episode) or ''
            if title ~= '' then
                label = label ~= '' and (label .. '  ' .. title) or title
            end
            if label == '' then
                label = 'Episode'
            end

            local note = entry.note and track_menu_safe_text(entry.note) or nil
            local progress = tonumber(entry.progress)
            local reserve = (note and (#note + 4)) or (progress and 7) or 0

            model.items[#model.items + 1] = {
                label = truncate_menu_text(label, episode_menu_title_chars - reserve),
                selected = selected,
                watched = entry.watched == true,
                upcoming = upcoming,
                progress = progress,
                note = note,
                value = {
                    season = season,
                    episode = episode,
                    playlist_index = playlist_index,
                },
            }
        end

        local title = 'EPISODES'
        if type(data.title) == 'string' and data.title ~= '' then
            title = track_menu_safe_text(data.title):upper()
        end
        model.title = truncate_menu_text(title, 24)

        local season = by_key[open]
        local detail
        if season.aired > 0 and season.watched == season.aired then
            detail = 'WATCHED'
        elseif season.watched > 0 then
            detail = string.format('%d/%d WATCHED', season.watched, season.aired)
        else
            detail = string.format('%d %s', season.aired, season.aired == 1 and 'EPISODE' or 'EPISODES')
        end
        model.detail = season.name .. '  ·  ' .. detail
        return model
    end

    local playlist = mp.get_property_native('playlist', {})
    if #playlist > 1 then
        for index, entry in ipairs(playlist) do
            local name = entry.title
            if not name or name == '' then
                name = tostring(entry.filename or ''):gsub('^.*[/\\]', '')
            end
            model.items[#model.items + 1] = {
                label = truncate_menu_text(track_menu_safe_text(name), episode_menu_title_chars),
                selected = (index - 1) == playlist_pos,
                value = { playlist_index = index - 1 },
            }
        end
        model.detail = string.format('%d FILES', #playlist)
    end
    return model
end

local function build_episode_menu_items()
    return episode_menu_model().items
end

-- The position of the playing episode in the published episode list.
local function current_episode_index()
    local data = streamee_episode_list
    if type(data) ~= 'table' or type(data.episodes) ~= 'table' then return nil end
    local playlist_pos = mp.get_property_number('playlist-pos', -1)
    for index, entry in ipairs(data.episodes) do
        local playlist_index = tonumber(entry.playlist_index)
        if playlist_index then
            if playlist_index == playlist_pos then return index end
        elseif same_episode(data.current, tonumber(entry.season), tonumber(entry.episode)) then
            return index
        end
    end
    return nil
end

-- 'S02E05 · Episode title' for a list entry.
local function episode_entry_label(entry)
    local season, episode = tonumber(entry.season), tonumber(entry.episode)
    local code = (season and episode) and string.format('S%02dE%02d', season, episode) or ''
    local title = track_menu_safe_text(entry.title)
    if code ~= '' and title ~= '' then return code .. '  ·  ' .. title end
    return code ~= '' and code or title
end

-- The label of the next (delta 1) or previous (delta -1) episode, if known.
local function adjacent_episode_label(delta)
    local index = current_episode_index()
    if not index then return nil end
    local entry = streamee_episode_list.episodes[index + delta]
    if not entry or entry.upcoming == true then return nil end
    local label = episode_entry_label(entry)
    return label ~= '' and truncate_menu_text(label, 48) or nil
end

-- Season tabs. A tab is as wide as its label. When the tabs do not fit, two
-- arrow buttons scroll them.
local episode_tab_gap = 4
local episode_tab_arrow_w = 26

local function episode_tab_width(season)
    return 22 + 9 * #season.label
end

-- The last tab that fits from tab 'first' in 'avail' pixels.
local function episode_tab_range(seasons, first, avail)
    local x, last = 0, first - 1
    for index = first, #seasons do
        local w = episode_tab_width(seasons[index])
        if x + w > avail then break end
        x = x + w + episode_tab_gap
        last = index
    end
    return last
end

-- The width for tabs, and if the tabs need arrow buttons.
local function episode_tab_space(seasons)
    local avail = episode_menu_width - 28
    if episode_tab_range(seasons, 1, avail) < #seasons then
        return avail - 2 * episode_tab_arrow_w, true
    end
    return avail, false
end

local function episode_tab_max_first(seasons)
    local avail = episode_tab_space(seasons)
    local max_first = #seasons
    while max_first > 1 and episode_tab_range(seasons, max_first - 1, avail) >= #seasons do
        max_first = max_first - 1
    end
    return max_first
end

-- Scrolls the tabs so that the tab of the open season is visible.
local function reveal_episode_tab(model)
    if not model.tabs then return end
    local avail = episode_tab_space(model.seasons)
    local index = 1
    for i, season in ipairs(model.seasons) do
        if season.key == model.open_season then index = i end
    end
    local first = limit_range(1, episode_tab_max_first(model.seasons), state.episode_tab_first or 1)
    if index < first then first = index end
    while first < index and episode_tab_range(model.seasons, first, avail) < index do
        first = first + 1
    end
    state.episode_tab_first = first
end

-- The first list row, so that the selected row is near the centre.
local function centred_first_row(items)
    local selected = 1
    for index, item in ipairs(items) do
        if item.selected then
            selected = index
            break
        end
    end
    local max_first = math.max(1, #items - track_menu_max_visible + 1)
    return limit_range(1, max_first, selected - math.floor(track_menu_max_visible / 2))
end

local function request_streamee_episode(value)
    if type(value) ~= 'table' then return end

    -- A file of the current playlist plays from the playlist. It does not
    -- start a new source search.
    local playlist_index = value.playlist_index
    if playlist_index then
        if playlist_index >= 0 and playlist_index < mp.get_property_number('playlist-count', 0) then
            if playlist_index ~= mp.get_property_number('playlist-pos', -1) then
                mp.commandv('playlist-play-index', tostring(playlist_index))
            end
        else
            show_message('This file is not ready yet.')
        end
        return
    end

    local season, episode = value.season, value.episode
    if not (season and episode) then return end

    local current = type(streamee_episode_list) == 'table' and streamee_episode_list.current or nil
    if same_episode(current, season, episode) then return end

    if not mp.get_property_bool('user-data/streamee-smart-next-available', false) then
        show_message('Episode switching is not available for this source.')
        return
    end

    local direction = 'next'
    if type(current) == 'table' then
        local current_season = tonumber(current.season) or 0
        local current_episode = tonumber(current.episode) or 0
        if season < current_season or (season == current_season and episode < current_episode) then
            direction = 'previous'
        end
    end

    local previous_request = mp.get_property_number('user-data/streamee-smart-next-request', 0)
    local request_id = math.max(previous_request + 1, math.floor(mp.get_time() * 1000))
    mp.set_property('user-data/streamee-smart-episode-target', string.format('%d:%d', season, episode))
    mp.set_property('user-data/streamee-smart-episode-direction', direction)
    mp.set_property_number('user-data/streamee-smart-next-request', request_id)
    show_message(string.format('Finding S%02dE%02d...', season, episode))
end

local function build_track_menu_items(type)
    if type == 'episodes' then
        return build_episode_menu_items()
    end

    local current = mp.get_property(type)
    local items = {
        {
            label = 'Off',
            value = 'no',
            selected = current == nil or current == 'no',
        },
    }

    for index, track in ipairs(tracks_osc[type] or {}) do
        local label, tags = track_menu_label(type, track, index)
        label = truncate_menu_text(label, tags ~= '' and 34 or 42)
        items[#items + 1] = {
            label = label,
            tags = tags ~= '' and tags or nil,
            value = track.id,
            selected = tonumber(current) == tonumber(track.id),
        }
    end

    return items
end

-- The tooltip of the audio or subtitle button: the label of the current track.
local function current_track_tooltip(type)
    local name = type == 'audio' and 'Audio' or 'Subtitles'
    local index = get_track(type)
    local track = index > 0 and (tracks_osc[type] or {})[index] or nil
    if not track then return name .. ': Off' end
    local label, tags = track_menu_label(type, track, index)
    label = truncate_menu_text(label, 46)
    if tags ~= '' then label = label .. '  ·  ' .. tags end
    return name .. ': ' .. label
end

-- Keys that control an open menu.
local track_menu_keys = {
    {'UP', 'streamee-menu-up'}, {'DOWN', 'streamee-menu-down'},
    {'PGUP', 'streamee-menu-page-up'}, {'PGDWN', 'streamee-menu-page-down'},
    {'ENTER', 'streamee-menu-enter'}, {'KP_ENTER', 'streamee-menu-kp-enter'},
    {'LEFT', 'streamee-menu-left'}, {'RIGHT', 'streamee-menu-right'},
}
local add_track_menu_keys -- set after the menu functions

local function close_track_menu()
    if not state.track_menu_type then return end
    state.track_menu_type = nil
    state.track_menu_first = 1
    state.track_menu_focus = nil
    state.track_menu_keyboard = false
    mp.remove_key_binding(track_menu_escape_binding)
    for _, key in ipairs(track_menu_keys) do
        mp.remove_key_binding(key[2])
    end
    request_init()
end

local function scroll_track_menu(delta)
    if not state.track_menu_type then return end
    local count = #build_track_menu_items(state.track_menu_type)
    local max_first = math.max(1, count - track_menu_max_visible + 1)
    state.track_menu_first = limit_range(1, max_first, state.track_menu_first + delta)
    request_init()
end

local function open_track_menu(type)
    if state.track_menu_type == type then
        close_track_menu()
        return
    end

    update_tracklist()
    state.track_menu_type = type
    if type == 'episodes' then
        -- Always open at the season that plays now.
        state.episode_menu_open_season = nil
        state.episode_tab_first = 1
        reveal_episode_tab(episode_menu_model())
    end
    local items = build_track_menu_items(type)
    local selected = 1
    for index, item in ipairs(items) do
        if item.selected then
            selected = index
            break
        end
    end
    local max_first = math.max(1, #items - track_menu_max_visible + 1)
    state.track_menu_first = limit_range(
        1,
        max_first,
        selected - math.floor(track_menu_max_visible / 2)
    )

    state.track_menu_focus = selected
    state.track_menu_keyboard = false

    mp.remove_key_binding(track_menu_escape_binding)
    mp.add_forced_key_binding('ESC', track_menu_escape_binding, close_track_menu)
    add_track_menu_keys()
    show_osc()
    request_init()
end

-- Shows the episodes of one season (a click on a season tab).
local function select_episode_menu_season(key)
    state.episode_menu_open_season = key
    local model = episode_menu_model()
    reveal_episode_tab(model)
    state.track_menu_first = centred_first_row(model.items)
    request_init()
end

local function scroll_episode_tabs(delta)
    local model = episode_menu_model()
    if not model.tabs then return end
    state.episode_tab_first = limit_range(1, episode_tab_max_first(model.seasons),
        (state.episode_tab_first or 1) + delta)
    request_init()
end

-- Keyboard control: Up/Down move the focus, Enter selects, Left/Right
-- change the season tab.
local function move_track_menu_focus(delta)
    local items = build_track_menu_items(state.track_menu_type)
    if #items == 0 then return end
    local focus = limit_range(1, #items, (state.track_menu_focus or 0) + delta)
    state.track_menu_focus = focus
    state.track_menu_keyboard = true
    if focus < state.track_menu_first then
        state.track_menu_first = focus
    elseif focus > state.track_menu_first + track_menu_max_visible - 1 then
        state.track_menu_first = focus - track_menu_max_visible + 1
    end
    show_osc()
    request_init()
end

local function switch_episode_tab(delta)
    if state.track_menu_type ~= 'episodes' then return end
    local model = episode_menu_model()
    if not model.tabs then return end
    for index, season in ipairs(model.seasons) do
        if season.key == model.open_season then
            local target = model.seasons[index + delta]
            if target then
                select_episode_menu_season(target.key)
                state.track_menu_focus = state.track_menu_first
                state.track_menu_keyboard = true
                show_osc()
            end
            return
        end
    end
end

local activate_track_menu_focus -- set after select_track_menu_item

add_track_menu_keys = function ()
    local actions = {
        ['streamee-menu-up'] = function () move_track_menu_focus(-1) end,
        ['streamee-menu-down'] = function () move_track_menu_focus(1) end,
        ['streamee-menu-page-up'] = function () move_track_menu_focus(-track_menu_max_visible) end,
        ['streamee-menu-page-down'] = function () move_track_menu_focus(track_menu_max_visible) end,
        ['streamee-menu-enter'] = function () activate_track_menu_focus() end,
        ['streamee-menu-kp-enter'] = function () activate_track_menu_focus() end,
        ['streamee-menu-left'] = function () switch_episode_tab(-1) end,
        ['streamee-menu-right'] = function () switch_episode_tab(1) end,
    }
    -- LEFT and RIGHT change the season tab only in the episode menu. The
    -- other menus leave them free, so that they still seek.
    local has_tabs = state.track_menu_type == 'episodes'
    for _, key in ipairs(track_menu_keys) do
        mp.remove_key_binding(key[2])
        if has_tabs or (key[1] ~= 'LEFT' and key[1] ~= 'RIGHT') then
            mp.add_forced_key_binding(key[1], key[2], actions[key[2]], {repeatable = true})
        end
    end
end

local function select_track_menu_item(type, value)
    if type == 'episodes' then
        close_track_menu()
        request_streamee_episode(value)
        return
    end
    mp.commandv('set', type, value)
    close_track_menu()
end

activate_track_menu_focus = function ()
    local menu_type = state.track_menu_type
    if not menu_type then return end
    local item = build_track_menu_items(menu_type)[state.track_menu_focus or 0]
    if not item then return end
    if item.upcoming then
        show_message((item.note or 'Not aired yet') .. '.')
        return
    end
    select_track_menu_item(menu_type, item.value)
end

local segment_feedback_yes_binding = 'streamee-segment-feedback-yes'
local segment_feedback_no_binding = 'streamee-segment-feedback-no'
local segment_feedback_dismiss_binding = 'streamee-segment-feedback-dismiss'

local function remove_segment_feedback_bindings()
    mp.remove_key_binding(segment_feedback_yes_binding)
    mp.remove_key_binding(segment_feedback_no_binding)
    mp.remove_key_binding(segment_feedback_dismiss_binding)
end

local function respond_to_segment_feedback(response, hidden_reason)
    local prompt = state.segment_feedback_prompt
    if not prompt then return end

    mp.set_property('user-data/streamee-segment-feedback-response', response)
    mp.set_property(
        'user-data/streamee-segment-feedback-hidden-reason',
        hidden_reason or 'unknown'
    )
    mp.set_property_number(
        'user-data/streamee-segment-feedback-response-request',
        prompt.request_id
    )
    state.segment_feedback_prompt = nil
    if state.segment_feedback_timer then
        state.segment_feedback_timer:kill()
    end
    remove_segment_feedback_bindings()
    request_init()
end

local function show_segment_feedback_prompt(request_id, kind, source, mode, countdown_seconds)
    local numeric_request_id = tonumber(request_id)
    if not numeric_request_id or numeric_request_id <= 0 then return end
    if kind ~= 'intro' and kind ~= 'outro' then return end
    local automatic = mode == 'automatic'
    local countdown = math.max(2, math.min(10, tonumber(countdown_seconds) or 4))

    if state.segment_feedback_prompt then
        respond_to_segment_feedback('dismissed', 'replaced')
    end
    state.segment_feedback_prompt = {
        request_id = numeric_request_id,
        kind = kind,
        source = source or 'local detection',
        automatic = automatic,
        countdown_seconds = countdown,
        shown_at = mp.get_time(),
        rendered = false,
    }

    remove_segment_feedback_bindings()
    mp.add_forced_key_binding('y', segment_feedback_yes_binding,
        function() respond_to_segment_feedback('yes', 'user-response') end)
    mp.add_forced_key_binding('n', segment_feedback_no_binding,
        function() respond_to_segment_feedback('no', 'user-response') end)
    mp.add_forced_key_binding('ESC', segment_feedback_dismiss_binding,
        function()
            respond_to_segment_feedback(
                automatic and 'no' or 'not-sure',
                'user-response'
            )
        end)

    if not state.segment_feedback_timer then
        state.segment_feedback_timer = mp.add_timeout(
            automatic and countdown or 12,
            function()
                respond_to_segment_feedback(
                    automatic and 'automatic' or 'dismissed',
                    automatic and 'countdown-completed' or 'timeout'
                )
            end
        )
    end
    state.segment_feedback_timer:kill()
    state.segment_feedback_timer.timeout = automatic and countdown or 12
    state.segment_feedback_timer:resume()
    show_osc()
    request_init()
end

--
-- Text measurement and panels
--

-- A hidden overlay that measures text, so that panels fit their text.
local text_measure = mp.create_osd_overlay('ass-events')
text_measure.hidden = true
text_measure.compute_bounds = true
local text_width_cache, text_width_cache_size = {}, 0

function measure_text_width(text, style)
    local key = style .. '\1' .. text .. '\1' .. osc_param.playresx
    local cached = text_width_cache[key]
    if cached then return cached end
    text_measure.res_x = math.max(1, math.floor(osc_param.playresx))
    text_measure.res_y = math.max(1, math.floor(osc_param.playresy))
    text_measure.data = '{\\an7\\pos(0,0)}' .. style .. text
    local bounds = text_measure:update()
    local width
    if bounds and bounds.x0 and bounds.x1 and bounds.x1 > bounds.x0 then
        width = bounds.x1 - bounds.x0
    else
        width = text:len() * 9
    end
    if text_width_cache_size > 300 then
        text_width_cache, text_width_cache_size = {}, 0
    end
    text_width_cache[key] = width
    text_width_cache_size = text_width_cache_size + 1
    return width
end

-- A filled rectangle with its top-left corner at (x, y).
function ass_panel_rect(ass, x, y, w, h, style, extra_tags)
    ass:new_event()
    ass:pos(x, y)
    ass:an(7)
    ass:append(style)
    if extra_tags then ass:append(extra_tags) end
    ass:draw_start()
    ass:rect_cw(0, 0, w, h)
    ass:draw_stop()
end

-- A tooltip in a small dark panel, centred on cx. With 'above', the bottom
-- of the panel is at y; else the top of the panel is at y.
function render_tooltip_panel(ass, text, cx, y, above)
    if not text or text == '' then return end
    local w = measure_text_width(text, osc_styles.TooltipText) + 20
    local h = 26
    local x = limit_range(6, osc_param.playresx - w - 6, cx - w / 2)
    local top = above and (y - h) or y
    ass_panel_rect(ass, x, top, w, h, osc_styles.TooltipBg, '{\\1a&H10&\\3a&H60&}')
    ass:new_event()
    ass:pos(x + w / 2, top + h / 2)
    ass:an(5)
    ass:append(osc_styles.TooltipText)
    ass:append(text)
end

--
-- Element Management
--

local elements = {}

function prepare_elements()

    -- remove elements without layout or invisble
    local elements2 = {}
    for n, element in pairs(elements) do
        if not (element.layout == nil) and (element.visible) then
            table.insert(elements2, element)
        end
    end
    elements = elements2

    function elem_compare (a, b)
        return a.layout.layer < b.layout.layer
    end

    table.sort(elements, elem_compare)


    for _,element in pairs(elements) do

        local elem_geo = element.layout.geometry

        -- Calculate the hitbox
        local bX1, bY1, bX2, bY2 = get_hitbox_coords_geo(elem_geo)
        element.hitbox = {x1 = bX1, y1 = bY1, x2 = bX2, y2 = bY2}
        element.mouse_hitbox = nil
        if element.layout.mouse_hitbox_height then
            local mX1, mY1, mX2, mY2 = get_hitbox_coords(
                elem_geo.x,
                elem_geo.y,
                elem_geo.an,
                elem_geo.w,
                element.layout.mouse_hitbox_height
            )
            element.mouse_hitbox = {x1 = mX1, y1 = mY1, x2 = mX2, y2 = mY2}
        end

        local style_ass = assdraw.ass_new()

        -- prepare static elements
        style_ass:append('{}') -- hack to troll new_event into inserting a \n
        style_ass:new_event()
        style_ass:pos(elem_geo.x, elem_geo.y)
        style_ass:an(elem_geo.an)
        style_ass:append(element.layout.style)

        element.style_ass = style_ass

        local static_ass = assdraw.ass_new()


        if (element.type == 'box') then
            --draw box
            static_ass:draw_start()
            ass_draw_rr_h_cw(static_ass, 0, 0, elem_geo.w, elem_geo.h,
                             element.layout.box.radius, element.layout.box.hexagon)
            static_ass:draw_stop()

        elseif (element.type == 'slider') then
            --draw static slider parts
            local slider_lo = element.layout.slider
            -- calculate positions of min and max points
			element.slider.min.ele_pos = user_opts.seekbarhandlesize * elem_geo.h / 2
			element.slider.max.ele_pos = elem_geo.w - element.slider.min.ele_pos
            element.slider.min.glob_pos = element.hitbox.x1 + element.slider.min.ele_pos
            element.slider.max.glob_pos = element.hitbox.x1 + element.slider.max.ele_pos

            static_ass:draw_start()
			-- a hack which prepares the whole slider area to allow center placements such like an=5
			static_ass:rect_cw(0, 0, elem_geo.w, elem_geo.h)
			static_ass:rect_ccw(0, 0, elem_geo.w, elem_geo.h)
            -- marker nibbles
            if not (element.slider.markerF == nil) and (slider_lo.gap > 0) then
                local markers = element.slider.markerF()
                for _,marker in pairs(markers) do
                    if (marker >= element.slider.min.value) and (marker <= element.slider.max.value) then
                        local s = get_slider_ele_pos_for(element, marker)
                        if (slider_lo.gap > 5) then -- draw triangles
                            --top
                            if (slider_lo.nibbles_top) then
                                static_ass:move_to(s - 3, slider_lo.gap - 5)
                                static_ass:line_to(s + 3, slider_lo.gap - 5)
                                static_ass:line_to(s, slider_lo.gap - 1)
                            end
                            --bottom
                            if (slider_lo.nibbles_bottom) then
                                static_ass:move_to(s - 3, elem_geo.h - slider_lo.gap + 5)
								static_ass:line_to(s, elem_geo.h - slider_lo.gap + 1)
                                static_ass:line_to(s + 3, elem_geo.h - slider_lo.gap + 5)
                            end
                        else -- draw 2x1px nibbles
                            --top
                            if (slider_lo.nibbles_top) then
                                static_ass:rect_cw(s - 1, 0, s + 1, slider_lo.gap);
                            end
                            --bottom
                            if (slider_lo.nibbles_bottom) then
                                static_ass:rect_cw(s - 1, elem_geo.h-slider_lo.gap, s + 1, elem_geo.h);
                            end
                        end
                    end
                end
            end

            element.slider.segment_positions = {}
            if element.slider.segmentF then
                local segments = element.slider.segmentF()
                for _, segment in ipairs(segments) do
                    if type(segment.start) == 'number' and
                       type(segment.finish) == 'number' and
                       segment.finish > segment.start then
                        table.insert(element.slider.segment_positions, {
                            start = get_slider_fill_pos_for(element, segment.start),
                            finish = get_slider_fill_pos_for(element, segment.finish),
                            played_style = segment.played_style,
                            unplayed_style = segment.unplayed_style,
                        })
                    end
                end
            end

            element.slider.semantic_segment_positions = {}
            if element.slider.semanticSegmentF then
                local segments = element.slider.semanticSegmentF()
                for _, segment in ipairs(segments) do
                    if type(segment.start) == 'number' and
                       type(segment.finish) == 'number' and
                       segment.finish > segment.start then
                        table.insert(element.slider.semantic_segment_positions, {
                            start = get_slider_fill_pos_for(element, segment.start),
                            finish = get_slider_fill_pos_for(element, segment.finish),
                            played_style = segment.played_style,
                            unplayed_style = segment.unplayed_style,
                        })
                    end
                end
            end
        end

        element.static_ass = static_ass

        -- if the element is supposed to be disabled,
        -- style it accordingly and kill the eventresponders
        if not (element.enabled) then
            element.layout.alpha[1] = 136
            element.eventresponder = nil
        end
        -- gray out the element if it is toggled off
        if (element.off) then
            element.layout.alpha[1] = 136
        end

    end
end

--
-- Element Rendering
--

-- returns nil or a chapter element from the native property chapter-list
function get_chapter(possec)
    local cl = state.chapter_list  -- sorted, get latest before possec, if any

    for n=#cl,1,-1 do
        if possec >= cl[n].time then
            return cl[n]
        end
    end
end

function render_elements(master_ass)
    -- when the slider is dragged or hovered and we have a target chapter name
    -- then we use it instead of the normal title. we calculate it before the
    -- render iterations because the title may be rendered before the slider.
    state.forced_title = nil
    local thumbfast_requested = false
    local tooltip_queue = {}
    if thumbfast.disabled and not state.track_menu_type then
        local se, ae = state.slider_element, elements[state.active_element]
        if user_opts.chapter_fmt ~= "no" and se and (ae == se or (not ae and mouse_hit(se))) then
            local dur = mp.get_property_number("duration", 0)
            if dur > 0 then
                local possec = get_slider_value(se) * dur / 100 -- of mouse pos
                local ch = get_chapter(possec)
                if ch and ch.title and ch.title ~= "" then
                    state.forced_title = string.format(user_opts.chapter_fmt, ch.title)
                end
            end
        end
    end

    for n=1, #elements do
        local element = elements[n]
        local style_ass = assdraw.ass_new()
        style_ass:merge(element.style_ass)
        ass_append_alpha(style_ass, element.layout.alpha, 0)
        -- Menu row backgrounds that show only under the mouse.
        if element.hover_only and not element.hover_focus and not mouse_hit(element) then
            style_ass:append('{\\alpha&HFF&}')
        end

        -- Hover colour for controls.
        if element.hover_style and element.eventresponder and
            state.active_element ~= n and mouse_hit(element) then
            style_ass:append(element.hover_style)
        end

        if element.eventresponder and (state.active_element == n) then
            -- run render event functions
            if not (element.eventresponder.render == nil) then
                element.eventresponder.render(element)
            end
            if mouse_hit(element) then
                -- mouse down styling
                if (element.styledown) then
                    style_ass:append(osc_styles.elementDown)
                end
                if (element.softrepeat) and (state.mouse_down_counter >= 15
                    and state.mouse_down_counter % 5 == 0) then

                    element.eventresponder[state.active_event_source..'_down'](element)
                end
                state.mouse_down_counter = state.mouse_down_counter + 1
            end
        end

        if user_opts.keyboardnavigation and state.highlight_element == element.name then
            style_ass:append(osc_styles.elementHighlight)
        end
        
        local elem_ass = assdraw.ass_new()
        elem_ass:merge(style_ass)
        
        if not (element.type == 'button') then
            elem_ass:merge(element.static_ass)
        end

        if (element.type == 'slider') then

            local slider_lo = element.layout.slider
            local elem_geo = element.layout.geometry
            local s_min = element.slider.min.value
            local s_max = element.slider.max.value
            -- draw pos marker
            local pos = element.slider.posF()
            local seekRanges = element.slider.seekRangesF()
			local rh = user_opts.seekbarhandlesize * elem_geo.h / 2 -- Handle radius
            local xp
            local fill_x
            
            local segments = element.slider.segment_positions or {}
            local has_segments = #segments > 0
            local semantic_segments = element.slider.semantic_segment_positions or {}
            local has_semantic_segments = #semantic_segments > 0

            local is_seekbar = element == state.slider_element
            local hovered = is_seekbar and not state.track_menu_type and
                (mouse_hit(element) or elements[state.active_element] == element)
            if is_seekbar and hovered ~= (state.seekbar_hover or false) then
                -- Make the seekbar taller (layout) while the mouse is on it.
                state.seekbar_hover = hovered
                request_init()
            end
            local show_handle = (not is_seekbar) or hovered

            if pos and not has_segments then
                xp = get_slider_ele_pos_for(element, pos)
                if show_handle then
                    if slider_lo.square_handle then
                        elem_ass:rect_cw(xp - rh, 0, xp + rh, elem_geo.h)
                    else
                        ass_draw_cir_cw(elem_ass, xp, elem_geo.h/2, rh)
                    end
                end
				elem_ass:rect_cw(0, slider_lo.gap, xp, elem_geo.h - slider_lo.gap)
            elseif pos then
                xp = get_slider_ele_pos_for(element, pos)
            end
            if pos then
                fill_x = get_slider_fill_pos_for(element, pos)
            end

            if has_segments then
                local progress_x = fill_x or 0
                elem_ass:draw_stop()

                local grouped_rects = {}
                local style_order = {}

                local function add_segment_rect(style, x1, x2)
                    if not style or x2 <= x1 then return end
                    if not grouped_rects[style] then
                        grouped_rects[style] = {}
                        table.insert(style_order, style)
                    end
                    table.insert(grouped_rects[style], {x1 = x1, x2 = x2})
                end

                for _, segment in ipairs(segments) do
                    local played_end = math.min(segment.finish, progress_x)
                    add_segment_rect(
                        segment.played_style,
                        segment.start,
                        played_end
                    )

                    local unplayed_start = math.max(segment.start, progress_x)
                    add_segment_rect(
                        segment.unplayed_style,
                        unplayed_start,
                        segment.finish
                    )
                end

                -- A chapter-heavy file can contain dozens of segments. Group
                -- rectangles by color so the ASS overlay stays compact and is
                -- not truncated or malformed by the renderer.
                for _, style in ipairs(style_order) do
                    elem_ass:new_event()
                    elem_ass:pos(element.hitbox.x1, element.hitbox.y1)
                    elem_ass:an(7)
                    elem_ass:append(style)
                    ass_append_alpha(elem_ass, element.layout.alpha, 0)
                    elem_ass:draw_start()
                    -- Keep every color group in the seekbar's complete
                    -- coordinate frame. Without this zero-area bounding box,
                    -- ASS aligns each sparse group from its own bounds.
                    elem_ass:rect_cw(0, 0, elem_geo.w, elem_geo.h)
                    elem_ass:rect_ccw(0, 0, elem_geo.w, elem_geo.h)
                    for _, rect in ipairs(grouped_rects[style]) do
                        elem_ass:rect_cw(rect.x1, 0, rect.x2, elem_geo.h)
                    end
                    elem_ass:draw_stop()
                end
            end

            if seekRanges then
				elem_ass:draw_stop()

                if slider_lo.seekrange_style then
                    local inset = slider_lo.seekrange_inset or 0
                    local range_height = elem_geo.h - inset * 2

                    elem_ass:new_event()
                    elem_ass:pos(element.hitbox.x1, element.hitbox.y1)
                    elem_ass:an(7)
                    elem_ass:append(slider_lo.seekrange_style)
                    ass_append_alpha(
                        elem_ass,
                        element.layout.alpha,
                        slider_lo.seekrange_alpha or user_opts.seekrangealpha
                    )
                    elem_ass:draw_start()
                    elem_ass:rect_cw(0, 0, elem_geo.w, elem_geo.h)
                    elem_ass:rect_ccw(0, 0, elem_geo.w, elem_geo.h)
                    for _, range in pairs(seekRanges) do
                        local pstart = get_slider_fill_pos_for(element, range['start'])
                        local pend = get_slider_fill_pos_for(element, range['end'])
                        if slider_lo.seekrange_future_only and fill_x then
                            pstart = math.max(pstart, fill_x)
                        end
                        if pend > pstart and range_height > 0 then
                            if slider_lo.square_ranges then
                                elem_ass:rect_cw(
                                    pstart,
                                    inset,
                                    pend,
                                    elem_geo.h - inset
                                )
                            else
                                ass_draw_rr_h_cw(
                                    elem_ass,
                                    pstart,
                                    inset,
                                    pend,
                                    elem_geo.h - inset,
                                    math.min(range_height / 2, (pend - pstart) / 2),
                                    false
                                )
                            end
                        end
                    end
                    elem_ass:draw_stop()
                else
					elem_ass:merge(element.style_ass)
					ass_append_alpha(elem_ass, element.layout.alpha, user_opts.seekrangealpha)
					elem_ass:merge(element.static_ass)

                    for _, range in pairs(seekRanges) do
                        local pstart = get_slider_ele_pos_for(element, range['start'])
                        local pend = get_slider_ele_pos_for(element, range['end'])
						elem_ass:rect_cw(
                            pstart - rh,
                            slider_lo.gap,
                            pend + rh,
                            elem_geo.h - slider_lo.gap
                        )
                    end
                end
            end


            if has_semantic_segments then
                local progress_x = fill_x or 0
                local semantic_rects, semantic_order = {}, {}
                for _, segment in ipairs(semantic_segments) do
                    for _, part in ipairs({
                        {style = segment.played_style, x1 = segment.start,
                         x2 = math.min(segment.finish, progress_x)},
                        {style = segment.unplayed_style, x1 = math.max(segment.start, progress_x),
                         x2 = segment.finish},
                    }) do
                        if part.style and part.x2 > part.x1 then
                            if not semantic_rects[part.style] then
                                semantic_rects[part.style] = {}
                                table.insert(semantic_order, part.style)
                            end
                            table.insert(semantic_rects[part.style], {x1 = part.x1, x2 = part.x2})
                        end
                    end
                end

                for _, style in ipairs(semantic_order) do
                    if #semantic_rects[style] > 0 then
                        elem_ass:new_event()
                        elem_ass:pos(element.hitbox.x1, element.hitbox.y1)
                        elem_ass:an(7)
                        elem_ass:append(style)
                        ass_append_alpha(elem_ass, element.layout.alpha, 0)
                        elem_ass:draw_start()
                        elem_ass:rect_cw(0, 0, elem_geo.w, elem_geo.h)
                        elem_ass:rect_ccw(0, 0, elem_geo.w, elem_geo.h)
                        for _, rect in ipairs(semantic_rects[style]) do
                            elem_ass:rect_cw(rect.x1, 0, rect.x2, elem_geo.h)
                        end
                        elem_ass:draw_stop()
                    end
                end
            end

            elem_ass:draw_stop()

            local segment_gap = math.max(0, slider_lo.segment_gap or 0)
            if segment_gap > 0 and (has_segments or has_semantic_segments) then
                local boundaries = {}
                local function add_segment_boundaries(segment)
                    for _, boundary in ipairs({segment.start, segment.finish}) do
                        if boundary > 0 and boundary < elem_geo.w then
                            boundaries[math.floor(boundary * 10 + 0.5)] = boundary
                        end
                    end
                end
                for _, segment in ipairs(segments) do add_segment_boundaries(segment) end
                for _, segment in ipairs(semantic_segments) do add_segment_boundaries(segment) end

                elem_ass:new_event()
                elem_ass:pos(element.hitbox.x1, element.hitbox.y1)
                elem_ass:an(7)
                elem_ass:append(slider_lo.segment_gap_style or osc_styles.SeekbarBg)
                ass_append_alpha(
                    elem_ass,
                    element.layout.alpha,
                    slider_lo.segment_gap_alpha or 0
                )
                elem_ass:draw_start()
                elem_ass:rect_cw(0, 0, elem_geo.w, elem_geo.h)
                elem_ass:rect_ccw(0, 0, elem_geo.w, elem_geo.h)
                for _, boundary in pairs(boundaries) do
                    elem_ass:rect_cw(
                        boundary - segment_gap / 2,
                        0,
                        boundary + segment_gap / 2,
                        elem_geo.h
                    )
                end
                elem_ass:draw_stop()
            end

            if (has_segments or has_semantic_segments) and xp and show_handle then
                elem_ass:new_event()
                elem_ass:pos(element.hitbox.x1, element.hitbox.y1)
                elem_ass:an(7)
                elem_ass:append(slider_lo.handle_style or element.layout.style)
                ass_append_alpha(elem_ass, element.layout.alpha, 0)
                elem_ass:draw_start()
                elem_ass:rect_cw(0, 0, elem_geo.w, elem_geo.h)
                elem_ass:rect_ccw(0, 0, elem_geo.w, elem_geo.h)
                if slider_lo.square_handle then
                    elem_ass:rect_cw(xp - rh, 0, xp + rh, elem_geo.h)
                else
                    ass_draw_cir_cw(elem_ass, xp, elem_geo.h / 2, rh)
                end
                elem_ass:draw_stop()
            end
            
            -- add tooltip
            if not (element.slider.tooltipF == nil) then
                -- An open menu has priority: no seek time or thumbnail
                -- shows under it.
                if mouse_hit(element) and not state.track_menu_type then
                    local sliderpos = get_slider_value(element)
                    local tooltiplabel = element.slider.tooltipF(sliderpos)
                    local an = slider_lo.tooltip_an
                    local ty
                    if (an == 2) then
                        ty = element.hitbox.y1
                    else
                        ty = element.hitbox.y1 + elem_geo.h/2
                    end

                    local tx = get_virt_mouse_pos()
                    if (slider_lo.adjust_tooltip) then
                        if (an == 2) then
                            if (sliderpos < (s_min + 3)) then
                                an = an - 1
                            elseif (sliderpos > (s_max - 3)) then
                                an = an + 1
                            end
                        elseif (sliderpos > (s_max-s_min)/2) then
                            an = an + 1
                            tx = tx - 5
                        else
                            an = an - 1
                            tx = tx + 10
                        end
                    end

                    -- tooltip label, in a panel above the seekbar
                    table.insert(tooltip_queue, {tooltiplabel, tx, element.hitbox.y1 - 6, true})
                    
                    -- thumbnail
                    if not thumbfast.disabled then
                        local osd_w = mp.get_property_number("osd-width")
                        if osd_w then
                            local r_w, r_h = get_virt_scale_factor()

                            local tooltip_font_size = 18
                            local thumbPad = 4
                            local thumbMarginX = 18 / r_w
                            -- Above the time panel (26 px high, 6 px gap).
                            local thumbMarginY = 40
                            local thumbX = math.min(osd_w - thumbfast.width - thumbMarginX, math.max(thumbMarginX, tx / r_w - thumbfast.width / 2))
                            local thumbY = (ty - thumbMarginY) / r_h - thumbfast.height

                            thumbX = math.floor(thumbX + 0.5)
                            thumbY = math.floor(thumbY + 0.5)

                            mp.commandv("script-message-to", "thumbfast", "thumb",
                                mp.get_property_number("duration", 0) * (sliderpos / 100),
                                thumbX,
                                thumbY
                            )
                            thumbfast_requested = true

                            local se, ae = state.slider_element, elements[state.active_element]
                            if user_opts.chapter_fmt ~= "no" and se and (ae == se or (not ae and mouse_hit(se))) then
                                local dur = mp.get_property_number("duration", 0)
                                if dur > 0 then
                                    local possec = get_slider_value(se) * dur / 100 -- of mouse pos
                                    local ch = get_chapter(possec)
                                    if ch and ch.title and ch.title ~= "" then
                                        elem_ass:new_event()
                                        elem_ass:pos((thumbX + thumbfast.width / 2) * r_w, thumbY * r_h - tooltip_font_size)
                                        elem_ass:an(an)
                                        elem_ass:append(slider_lo.tooltip_style)
                                        ass_append_alpha(elem_ass, slider_lo.alpha, 0)
                                        elem_ass:append(string.format(user_opts.chapter_fmt, ch.title))
                                    end
                                end
                            end
                        end
                    end
                end
            end

        elseif (element.type == 'button') then

            local buttontext
            if type(element.content) == 'function' then
                buttontext = element.content() -- function objects
            elseif not (element.content == nil) then
                buttontext = element.content -- text objects
            end
			
			buttontext = buttontext:gsub(':%((.?.?.?)%) unknown ', ':%(%1%)')  --gsub('%) unknown %(\'', '')

            local maxchars = element.layout.button.maxchars
            -- 认为1个中文字符约等于1.5个英文字符
            -- local charcount = buttontext:len()-  (buttontext:len()-select(2, buttontext:gsub('[^\128-\193]', '')))/1.5
            local charcount = (buttontext:len() + select(2, buttontext:gsub('[^\128-\193]', ''))*2) / 3
            if not (maxchars == nil) and (charcount > maxchars) then
                local limit = math.max(0, maxchars - 3)
                if (charcount > limit) then
                    while (charcount > limit) do
                        buttontext = buttontext:gsub('.[\128-\191]*$', '')
						charcount = (buttontext:len() + select(2, buttontext:gsub('[^\128-\193]', ''))*2) / 3
                    end
                    buttontext = buttontext .. '...'
                end
            end

            elem_ass:append(buttontext)
            
            -- add tooltip
            if not (element.tooltipF == nil) and element.enabled then
                if mouse_hit(element) then
                    local tooltiplabel = element.tooltipF
                    if type(element.tooltipF) == 'function' then
                        tooltiplabel = element.tooltipF()
                    end
                    local cx = (element.hitbox.x1 + element.hitbox.x2) / 2
                    if element.hitbox.y1 >= osc_param.playresy / 2 then
                        table.insert(tooltip_queue, {tooltiplabel, cx, element.hitbox.y1 - 8, true})
                    else
                        table.insert(tooltip_queue, {tooltiplabel, cx, element.hitbox.y2 + 8, false})
                    end
                end
            end
        end

        master_ass:merge(elem_ass)
    end

    -- Tooltips last, above all controls.
    for _, tip in ipairs(tooltip_queue) do
        render_tooltip_panel(master_ass, tip[1], tip[2], tip[3], tip[4])
    end

    if thumbfast_requested then
        thumbfast_requested_last = true
    else
        clear_thumbfast()
    end
end

function get_chapter_segment_kind(title)
    if type(title) ~= 'string' then return nil end

    local normalized = title:lower()
        :gsub('[^%w]+', ' ')
        :gsub('^%s+', '')
        :gsub('%s+$', '')

    if normalized == 'recap' or normalized:match('^recap%s') or
       normalized:find('previously', 1, true) then
        return 'special'
    end

    if normalized == 'intro' or normalized == 'introduction' or
       normalized == 'opening' or normalized == 'op' or
       normalized:match('^intro%s') or normalized:match('^opening%s') then
        return 'special'
    end

    if normalized == 'credits' or normalized == 'outro' or
       normalized == 'ending' or normalized == 'end credits' or
       normalized == 'closing credits' or normalized == 'ed' or
       normalized:match('%scredits$') then
        return 'special'
    end

    return nil
end

function is_position_cached(possec)
    local cache_state = state.cache_state
    local ranges = cache_state and cache_state['seekable-ranges'] or nil
    if type(possec) ~= 'number' or type(ranges) ~= 'table' then
        return false
    end

    local current_pos = mp.get_property_number('time-pos', nil)
    if current_pos and possec < current_pos then
        return false
    end

    for _, range in ipairs(ranges) do
        local range_start = tonumber(range['start'])
        local range_end = tonumber(range['end'])
        if range_start and range_end and
           possec >= range_start and possec <= range_end then
            return true
        end
    end

    return false
end

function get_detected_segment(possec)
    if type(possec) ~= 'number' then return nil end

    for _, segment in ipairs(state.detected_segments or {}) do
        if possec >= segment.start_sec and possec < segment.end_sec then
            return segment
        end
    end

    return nil
end

--
-- Message display
--

-- pos is 1 based
function limited_list(prop, pos)
    local proplist = mp.get_property_native(prop, {})
    local count = #proplist
    if count == 0 then
        return count, proplist
    end

    local fs = tonumber(mp.get_property('options/osd-font-size'))
    local max = math.ceil(osc_param.unscaled_y*0.75 / fs)
    if max % 2 == 0 then
        max = max - 1
    end
    local delta = math.ceil(max / 2) - 1
    local begi = math.max(math.min(pos - delta, count - max + 1), 1)
    local endi = math.min(begi + max - 1, count)

    local reslist = {}
    for i=begi, endi do
        local item = proplist[i]
        item.current = (i == pos) and true or nil
        table.insert(reslist, item)
    end
    return count, reslist
end

function get_playlist()
    local pos = mp.get_property_number('playlist-pos', 0) + 1
    local count, limlist = limited_list('playlist', pos)
    if count == 0 then
        return texts.nolist
    end

    local message = string.format(texts.playlist .. ' [%d/%d]:\n', pos, count)
    for i, v in ipairs(limlist) do
        local title = v.title
        local _, filename = utils.split_path(v.filename)
        if title == nil then
            title = filename
        end
        message = string.format('%s %s %s\n', message,
            (v.current and '●' or '○'), title)
    end
    return message
end

function get_chapterlist()
    local pos = mp.get_property_number('chapter', 0) + 1
    local count, limlist = limited_list('chapter-list', pos)
    if count == 0 then
        return texts.nochapter
    end

    local message = string.format(texts.chapter.. ' [%d/%d]:\n', pos, count)
    for i, v in ipairs(limlist) do
        local time = mp.format_time(v.time)
        local title = v.title
        if title == nil then
            title = string.format(texts.chapter .. ' %02d', i)
        end
        message = string.format('%s[%s] %s %s\n', message, time,
            (v.current and '●' or '○'), title)
    end
    return message
end

function show_message(text, duration)

    -- Script messages send the duration (seconds) as text.
    duration = tonumber(duration)
    if duration == nil or duration <= 0 then
        duration = tonumber(mp.get_property('options/osd-duration')) / 1000
    end

    -- cut the text short, otherwise the following functions
    -- may slow down massively on huge input
    text = string.sub(text, 0, 4000)

    -- replace actual linebreaks with ASS linebreaks
    text = string.gsub(text, '\n', '\\N')

    state.message_text = text

    if not state.message_hide_timer then
        state.message_hide_timer = mp.add_timeout(0, request_tick)
    end
    state.message_hide_timer:kill()
    state.message_hide_timer.timeout = duration
    state.message_hide_timer:resume()
    request_tick()
end

local function measure_message_width(text)
    return measure_text_width(text, osc_styles.MessageText)
end

-- One-line messages show in a panel at the top centre. It does not cover
-- the controls or the subtitles.
local function render_message_panel(ass, text, panel_y)
    local text_w = measure_message_width(text)
    local panel_w = math.min(osc_param.playresx - 40, text_w + 44)
    local panel_h = 40
    local panel_x = (osc_param.playresx - panel_w) / 2
    panel_y = panel_y or 22

    ass:new_event()
    ass:pos(panel_x, panel_y)
    ass:an(7)
    ass:append(osc_styles.MessageBg)
    ass:append('{\\1a&H1C&\\3a&H60&}')
    ass:draw_start()
    ass_draw_rr_h_cw(ass, 0, 0, panel_w, panel_h, 2, false)
    ass:draw_stop()

    ass:new_event()
    ass:pos(panel_x, panel_y)
    ass:an(7)
    ass:append(osc_styles.MessageAccent)
    ass:draw_start()
    ass:rect_cw(0, 0, 3, panel_h)
    ass:draw_stop()

    ass:new_event()
    ass:pos(panel_x + 3 + (panel_w - 3) / 2, panel_y + panel_h / 2)
    ass:an(5)
    ass:append(osc_styles.MessageText)
    ass:append(text)
end

-- A panel with a volume icon, a bar and the volume in per cent.
local function render_volume_panel(ass, y)
    local volume = mp.get_property_number('volume', 0)
    local muted = mp.get_property_bool('mute', false)
    local panel_w, panel_h = 300, 40
    local panel_x = (osc_param.playresx - panel_w) / 2
    ass_panel_rect(ass, panel_x, y, panel_w, panel_h, osc_styles.MessageBg, '{\\1a&H1C&\\3a&H60&}')
    ass_panel_rect(ass, panel_x, y, 3, panel_h, osc_styles.MessageAccent)

    ass:new_event()
    ass:pos(panel_x + 30, y + panel_h / 2)
    ass:an(5)
    ass:append(osc_styles.PanelIcon)
    ass:append(muted and icons.volume_mute or icons.volume)

    local bar_x, bar_w = panel_x + 54, 180
    ass_panel_rect(ass, bar_x, y + panel_h / 2 - 2, bar_w, 4, osc_styles.PanelTrack)
    if not muted then
        local fill = math.max(0, math.min(1, volume / 100)) * bar_w
        if fill > 0 then
            ass_panel_rect(ass, bar_x, y + panel_h / 2 - 2, fill, 4, osc_styles.MessageAccent)
        end
    end

    ass:new_event()
    ass:pos(panel_x + panel_w - 16, y + panel_h / 2)
    ass:an(6)
    ass:append(osc_styles.MessageText)
    ass:append(muted and 'Muted' or string.format('%d%%', math.floor(volume + 0.5)))
end

-- Buffering (centre) and volume (top) panels.
function render_status_panels(ass, message_shown)
    if state.buffering then
        local percent = tonumber(state.buffering_percent)
        local text = 'Buffering'
        if percent and percent > 0 and percent < 100 then
            text = string.format('Buffering  ·  %d%%', percent)
        end
        render_message_panel(ass, text, osc_param.playresy / 2 - 20)
    end
    if (state.volume_panel_until or 0) > mp.get_time() then
        render_volume_panel(ass, message_shown and 70 or 22)
    end
end

function render_message(ass)
    if state.message_hide_timer and state.message_hide_timer:is_enabled() and
       state.message_text
    then
        local _, lines = string.gsub(state.message_text, '\\N', '')
        if lines == 0 and state.message_text:len() <= 160 then
            render_message_panel(ass, state.message_text)
            return true
        end

        local fontsize = tonumber(mp.get_property('options/osd-font-size'))
        local outline = tonumber(mp.get_property('options/osd-border-size'))
        local maxlines = math.ceil(osc_param.unscaled_y*0.75 / fontsize)
        local counterscale = osc_param.playresy / osc_param.unscaled_y

        fontsize = fontsize * counterscale / math.max(0.65 + math.min(lines/maxlines, 1), 1)
        outline = outline * counterscale / math.max(0.75 + math.min(lines/maxlines, 1)/2, 1)

        local style = '{\\bord' .. outline .. '\\fs' .. fontsize .. '}'


        ass:new_event()
        ass:append(style .. state.message_text)
    else
        state.message_text = nil
    end
end

--
-- Initialisation and Layout
--

function new_element(name, type)
    elements[name] = {}
    elements[name].type = type
    elements[name].name = name

    -- add default stuff
    elements[name].eventresponder = {}
    elements[name].visible = true
    elements[name].enabled = true
    elements[name].softrepeat = false
    elements[name].styledown = (type == 'button')
    elements[name].state = {}

    if (type == 'slider') then
        elements[name].slider = {min = {value = 0}, max = {value = 100}}
    end


    return elements[name]
end

function add_layout(name)
    if not (elements[name] == nil) then
        -- new layout
        elements[name].layout = {}

        -- set layout defaults
        elements[name].layout.layer = 50
        elements[name].layout.alpha = {[1] = 0, [2] = 255, [3] = 255, [4] = 255}

        if (elements[name].type == 'button') then
            elements[name].layout.button = {
                maxchars = nil,
            }
        elseif (elements[name].type == 'slider') then
            -- slider defaults
            elements[name].layout.slider = {
                border = 1,
                gap = 1,
                nibbles_top = true,
                nibbles_bottom = true,
                adjust_tooltip = true,
                tooltip_style = '',
                tooltip_an = 2,
                alpha = {[1] = 0, [2] = 255, [3] = 88, [4] = 255},
            }
        elseif (elements[name].type == 'box') then
            elements[name].layout.box = {radius = 0, hexagon = false}
        end

        return elements[name].layout
    else
        msg.error('Can\'t add_layout to element \''..name..'\', doesn\'t exist.')
    end
end

-- Window Controls
function window_controls()
    local wc_geo = {
        x = 0,
        y = 32,
        an = 1,
        w = osc_param.playresx,
        h = 32,
    }

    local controlbox_w = window_control_box_width
    local titlebox_w = wc_geo.w - controlbox_w

    -- Default alignment is 'right'
    local controlbox_left = wc_geo.w - controlbox_w
    local titlebox_left = wc_geo.x
    local titlebox_right = wc_geo.w - controlbox_w

    add_area('window-controls',
             get_hitbox_coords(controlbox_left, wc_geo.y, wc_geo.an,
                               controlbox_w, wc_geo.h))

    local lo

    local button_y = wc_geo.y - (wc_geo.h / 2)
    local first_geo =
        {x = controlbox_left + 27, y = button_y, an = 5, w = 40, h = wc_geo.h}
    local second_geo =
        {x = controlbox_left + 69, y = button_y, an = 5, w = 40, h = wc_geo.h}
    local third_geo =
        {x = controlbox_left + 115, y = button_y, an = 5, w = 40, h = wc_geo.h}

    -- Window control buttons use symbols in the custom mpv osd font
    -- because the official unicode codepoints are sufficiently
    -- exotic that a system might lack an installed font with them,
    -- and libass will complain that they are not present in the
    -- default font, even if another font with them is available.

    -- Close: ??
    ne = new_element('close', 'button')
    ne.content = '\238\132\149'
    ne.eventresponder['mbtn_left_up'] =
        function () mp.commandv('quit') end
    lo = add_layout('close')
    lo.geometry = third_geo
    lo.style = osc_styles.WinCtrl
    lo.alpha[3] = 0

    -- Minimize: ??
    ne = new_element('minimize', 'button')
    ne.content = '\\n\238\132\146'
    ne.eventresponder['mbtn_left_up'] =
        function () mp.commandv('cycle', 'window-minimized') end
    lo = add_layout('minimize')
    lo.geometry = first_geo
    lo.style = osc_styles.WinCtrl
    lo.alpha[3] = 0
    
    -- Maximize: ?? /??
    ne = new_element('maximize', 'button')
    if state.maximized or state.fullscreen then
        ne.content = '\238\132\148'
    else
        ne.content = '\238\132\147'
    end
    ne.eventresponder['mbtn_left_up'] =
        function ()
            if state.fullscreen then
                mp.commandv('cycle', 'fullscreen')
            else
                mp.commandv('cycle', 'window-maximized')
            end
        end
    lo = add_layout('maximize')
    lo.geometry = second_geo
    lo.style = osc_styles.WinCtrl
    lo.alpha[3] = 0
end

--
-- Layouts
--

local layouts = {}

-- Default layout
layouts = function ()

    local osc_geo = {w, h}

	osc_geo.w = osc_param.playresx
	osc_geo.h = 180

    -- origin of the controllers, left/bottom corner
    local posX = 0
    local posY = osc_param.playresy

    osc_param.areas = {} -- delete areas

    -- area for active mouse input
    if state.track_menu_type or state.segment_feedback_prompt then
        add_area('input', 0, 0, osc_param.playresx, osc_param.playresy)
    else
        add_area('input', get_hitbox_coords(posX, posY, 1, osc_geo.w, 110))
    end
    add_area('topinput', 18, 18, 148, 52)

    -- area for show/hide
    add_area('showhide', 0, 0, osc_param.playresx, osc_param.playresy)

    -- fetch values
    local osc_w, osc_h=
        osc_geo.w, osc_geo.h

	--
    -- Controller Background
    --
	local lo

	new_element('TransBg', 'box')
	lo = add_layout('TransBg')
	lo.geometry = {x = posX, y = posY, an = 7, w = osc_w, h = 1}
	lo.style = osc_styles.TransBg
	lo.layer = 10
	lo.alpha[3] = 0
	
    --
    -- Alignment
    --
	local refX = osc_w / 2
	local refY = posY
	local geo
	
    --
    -- Seekbar
    --
    new_element('seekbarbg', 'box')
    lo = add_layout('seekbarbg')
    lo.geometry = {x = refX, y = refY - 97, an = 5, w = osc_geo.w - 50, h = state.seekbar_hover and 10 or 7}
    lo.layer = 13
    lo.style = osc_styles.SeekbarBg
    lo.alpha[1] = 72
    lo.alpha[3] = 72

    lo = add_layout('seekbar')
    lo.geometry = {x = refX, y = refY - 97, an = 5, w = osc_geo.w - 50, h = state.seekbar_hover and 10 or 7}
	lo.mouse_hitbox_height = 24
	lo.style = osc_styles.SeekbarFg
    lo.slider.gap = 0
    lo.slider.segment_gap = 3
    lo.slider.segment_gap_style = osc_styles.SeekbarSegmentGap
    lo.slider.segment_gap_alpha = 0
    lo.slider.square_handle = true
    lo.slider.square_ranges = true
    lo.slider.handle_style = osc_styles.SeekbarHandle
    lo.slider.seekrange_style = osc_styles.SeekbarCached
    lo.slider.seekrange_alpha = 145
    lo.slider.seekrange_inset = 0.5
    lo.slider.seekrange_future_only = true
    lo.slider.tooltip_style = osc_styles.Tooltip
    lo.slider.tooltip_an = 2

    local showjump = user_opts.showjump
    local offset = showjump and 60 or 0
    

	-- buttons
    lo = add_layout('pl_prev')
    lo.geometry = {x = refX - 60, y = refY - 40 , an = 5, w = 30, h = 24}
    lo.style = osc_styles.Ctrl2
			
    lo = add_layout('playpause')
    lo.geometry = {x = refX, y = refY - 40 , an = 5, w = 45, h = 45}
    lo.style = osc_styles.Ctrl1	

    lo = add_layout('pl_next')
    lo.geometry = {x = refX + 60, y = refY - 40 , an = 5, w = 30, h = 24}
    lo.style = osc_styles.Ctrl2


	-- Time
    lo = add_layout('tc_left')
    lo.geometry = {x = 25, y = refY - 84, an = 7, w = 220, h = 20}
    lo.style = osc_styles.Time	
	
    lo = add_layout('tc_right')
    lo.geometry = {x = osc_geo.w - 25 , y = refY -84, an = 9, w = 160, h = 20}
    lo.style = osc_styles.Time	

    lo = add_layout('cy_audio')
	lo.geometry = {x = 87, y = refY - 40, an = 5, w = 24, h = 24}
    lo.style = osc_styles.Ctrl3 .. (state.track_menu_type == 'audio' and osc_styles.ControlActive or '')
    lo.visible = (osc_param.playresx >= 540)

    lo = add_layout('hdr_button_border')
    lo.geometry = {x = 147, y = refY - 40, an = 5, w = 44, h = 24}
    if streamee_hdr_state == 'on' then
        -- On: a filled accent button.
        lo.style = osc_styles.StatusButtonOn
        lo.alpha[1] = 0
    else
        lo.style = osc_styles.StatusButtonBorder
        lo.alpha[1] = 255
        lo.alpha[3] = 136
    end
    lo.layer = 49
    lo.box.radius = 1

    lo = add_layout('tog_hdr')
    lo.geometry = {x = 147, y = refY - 40, an = 5, w = 44, h = 24}
    lo.style = osc_styles.StatusButton
    lo.visible = (osc_param.playresx >= 700)

    lo = add_layout('svp_button_border')
    lo.geometry = {x = 217, y = refY - 40, an = 5, w = 44, h = 24}
    lo.style = osc_styles.StatusButtonBorder
    lo.layer = 49
    lo.alpha[1] = 255
    lo.alpha[3] = 136
    lo.box.radius = 1

    lo = add_layout('restart_svp')
    lo.geometry = {x = 217, y = refY - 40, an = 5, w = 44, h = 24}
    lo.style = osc_styles.StatusButton
    lo.visible = streamee_svp_enabled and (osc_param.playresx >= 700)
	
    lo = add_layout('cy_sub')
    lo.geometry = {x = 37, y = refY - 40, an = 5, w = 24, h = 24}
    lo.style = osc_styles.Ctrl3 .. (state.track_menu_type == 'sub' and osc_styles.ControlActive or '')
    lo.visible = (osc_param.playresx >= 600)

    if state.track_menu_type and elements['track_menu_bg'] then
        local is_episodes = state.track_menu_type == 'episodes'
        local model = is_episodes and episode_menu_model() or nil
        local menu_w = is_episodes and episode_menu_width or track_menu_width
        local item_count = model and #model.items or #build_track_menu_items(state.track_menu_type)
        local visible_count = math.min(track_menu_max_visible, item_count - state.track_menu_first + 1)
        -- With season tabs, the list keeps the height of the longest season,
        -- so that the tabs stay under the mouse when the season changes.
        local list_rows = visible_count
        if model and model.tabs then
            list_rows = math.min(track_menu_max_visible, math.max(visible_count, model.max_rows))
        end
        local header_height = 32
        local tab_height = (model and model.tabs) and 34 or 0
        local row_h = track_menu_row_height
        local footer_height = elements['track_menu_footer_line'] and 42 or 0
        local menu_height = header_height + tab_height + list_rows * row_h + 8 + footer_height
        local anchor_x = 37
        if state.track_menu_type == 'audio' then
            anchor_x = 87
        elseif is_episodes then
            anchor_x = osc_geo.w - 137
        end
        -- In a narrow window the left edge wins, so the menu stays on the screen.
        local menu_x = math.max(12, math.min(osc_param.playresx - menu_w - 12,
            anchor_x - menu_w / 2))
        -- The menu stays above the seekbar, so that it does not cover it.
        local menu_bottom = refY - 114
        local menu_y = math.max(12, menu_bottom - menu_height)
        local list_top = menu_y + header_height + tab_height

        lo = add_layout('track_menu_bg')
        lo.geometry = {x = menu_x, y = menu_y, an = 7, w = menu_w, h = menu_height}
        lo.style = osc_styles.TrackMenuBg
        lo.layer = 80
        -- Almost opaque: the menu covers the media title.
        lo.alpha[1] = 6
        lo.alpha[3] = 42
        lo.box.radius = 2

        lo = add_layout('track_menu_title')
        lo.geometry = {x = menu_x + 14, y = menu_y + header_height / 2, an = 4, w = menu_w * 0.5, h = header_height}
        lo.style = osc_styles.TrackMenuTitle
        lo.layer = 81
        if not is_episodes then
            lo.button.maxchars = 40
        end

        if elements['track_menu_title_detail'] then
            lo = add_layout('track_menu_title_detail')
            lo.geometry = {x = menu_x + menu_w - 14, y = menu_y + header_height / 2, an = 6, w = menu_w * 0.45, h = header_height}
            lo.style = osc_styles.TrackMenuDetail
            lo.layer = 81
        end

        -- Season tabs: a row of buttons under the title, with a line under
        -- the open season.
        if tab_height > 0 and elements['track_menu_tabbase'] then
            local tab_top = menu_y + header_height
            local tab_h = 28
            local avail, arrows = episode_tab_space(model.seasons)
            local first = state.episode_tab_first or 1
            local last_tab = episode_tab_range(model.seasons, first, avail)
            local x = menu_x + 14 + (arrows and episode_tab_arrow_w or 0)

            lo = add_layout('track_menu_tabbase')
            lo.geometry = {x = menu_x + 10, y = tab_top + tab_height - 2, an = 7, w = menu_w - 20, h = 1}
            lo.style = osc_styles.TrackMenuDivider
            lo.layer = 81

            for index = first, last_tab do
                local w = episode_tab_width(model.seasons[index])
                local tab = elements['track_menu_tab_' .. index]

                lo = add_layout('track_menu_tabhover_' .. index)
                lo.geometry = {x = x, y = tab_top + 2, an = 7, w = w, h = tab_h}
                lo.style = osc_styles.TrackMenuRowHover
                lo.layer = 81
                lo.alpha[1] = 232
                lo.box.radius = 1

                lo = add_layout('track_menu_tab_' .. index)
                lo.geometry = {x = x + w / 2, y = tab_top + 2 + tab_h / 2, an = 5, w = w, h = tab_h}
                if tab.season_tab_active then
                    lo.style = osc_styles.SeasonTabActive
                elseif tab.season_tab_current then
                    lo.style = osc_styles.SeasonTabCurrent
                elseif tab.season_tab_watched then
                    lo.style = osc_styles.SeasonTabWatched
                else
                    lo.style = osc_styles.SeasonTab
                end
                lo.layer = 82

                if tab.season_tab_active and elements['track_menu_tabline'] then
                    lo = add_layout('track_menu_tabline')
                    lo.geometry = {x = x, y = tab_top + tab_height - 3, an = 7, w = w, h = 3}
                    lo.style = osc_styles.TrackMenuRowSelected
                    lo.layer = 82
                end
                x = x + w + episode_tab_gap
            end

            if arrows then
                lo = add_layout('track_menu_tab_prev')
                lo.geometry = {x = menu_x + 14 + episode_tab_arrow_w / 2 - 4, y = tab_top + 2 + tab_h / 2, an = 5, w = episode_tab_arrow_w, h = tab_h}
                lo.style = osc_styles.SeasonTabArrow
                lo.layer = 82
                lo = add_layout('track_menu_tab_next')
                lo.geometry = {x = menu_x + menu_w - 14 - episode_tab_arrow_w / 2 + 4, y = tab_top + 2 + tab_h / 2, an = 5, w = episode_tab_arrow_w, h = tab_h}
                lo.style = osc_styles.SeasonTabArrow
                lo.layer = 82
            end
        end

        if elements['track_menu_scroll_track'] then
            local track_h = visible_count * row_h
            local thumb_h = math.max(18, track_h * track_menu_max_visible / item_count)
            local max_first = math.max(1, item_count - track_menu_max_visible + 1)
            local thumb_y = list_top + (track_h - thumb_h) * (state.track_menu_first - 1) / math.max(1, max_first - 1)

            lo = add_layout('track_menu_scroll_track')
            lo.geometry = {x = menu_x + menu_w - 5, y = list_top, an = 7, w = 2, h = track_h}
            lo.style = osc_styles.TrackMenuDivider
            lo.layer = 81

            lo = add_layout('track_menu_scroll_thumb')
            lo.geometry = {x = menu_x + menu_w - 5, y = thumb_y, an = 7, w = 2, h = thumb_h}
            lo.style = osc_styles.TrackMenuScrollThumb
            lo.layer = 82
        end

        local row = 0
        local last = math.min(item_count, state.track_menu_first + track_menu_max_visible - 1)
        for item_index = state.track_menu_first, last do
            local row_top = list_top + row * row_h
            local row_name = 'track_menu_item_' .. item_index
            local element = elements[row_name]

            local function add_row_box(name, style, alpha)
                if not elements[name] then return end
                lo = add_layout(name)
                lo.geometry = {x = menu_x + 6, y = row_top + 1, an = 7, w = menu_w - 14, h = row_h - 2}
                lo.style = style
                lo.layer = 81
                lo.alpha[1] = alpha
                lo.box.radius = 1
            end
            add_row_box('track_menu_selbg_' .. item_index, osc_styles.TrackMenuRowSelected, 206)
            add_row_box('track_menu_hover_' .. item_index, osc_styles.TrackMenuRowHover, 232)

            lo = add_layout(row_name)
            lo.geometry = {
                x = menu_x + 14,
                y = row_top + row_h / 2,
                an = 4,
                w = menu_w - 28,
                h = row_h,
            }
            if element.track_menu_upcoming then
                lo.style = osc_styles.TrackMenuItemMuted
            elseif element.track_menu_selected then
                lo.style = osc_styles.TrackMenuItemSelected
            elseif element.track_menu_watched then
                lo.style = osc_styles.TrackMenuItemWatched
            else
                lo.style = osc_styles.TrackMenuItem
            end
            lo.layer = 82
            -- Episode rows are cut to length when they are made, because
            -- they contain icon tags.
            -- Rows are cut to length when they are made (they contain tags).
            lo.button.maxchars = nil
            row = row + 1
        end

        if footer_height > 0 then
            local footer_top = list_top + list_rows * row_h + 6
            local centre_y = footer_top + footer_height / 2
            local right = menu_x + menu_w - 14

            lo = add_layout('track_menu_footer_line')
            lo.geometry = {x = menu_x + 10, y = footer_top, an = 7, w = menu_w - 20, h = 1}
            lo.style = osc_styles.TrackMenuDivider
            lo.layer = 81

            lo = add_layout('track_menu_delay_label')
            lo.geometry = {x = menu_x + 14, y = centre_y, an = 4, w = 80, h = 28}
            lo.style = osc_styles.TrackMenuDetail
            lo.layer = 82

            local controls = {
                {'plus', right - 15, 30},
                {'value', right - 30 - 6 - 45, 90},
                {'minus', right - 30 - 6 - 90 - 6 - 15, 30},
            }
            for _, control in ipairs(controls) do
                local name, cx, w = control[1], control[2], control[3]
                if elements['track_menu_delay_' .. name .. '_bg'] then
                    lo = add_layout('track_menu_delay_' .. name .. '_bg')
                    lo.geometry = {x = cx, y = centre_y, an = 5, w = w, h = 26}
                    lo.style = osc_styles.StatusButtonBorder
                    lo.layer = 81
                    lo.alpha[1] = 255
                    lo.alpha[3] = 136
                    lo.box.radius = 1
                end
                lo = add_layout('track_menu_delay_' .. name)
                lo.geometry = {x = cx, y = centre_y, an = 5, w = w, h = 26}
                lo.style = osc_styles.TrackMenuItem
                lo.layer = 82
            end
        end
    end

    if state.segment_feedback_prompt and elements['segment_feedback_bg'] then
        local automatic = elements['segment_feedback_kicker'] ~= nil
        local function add_button(name, cx, cy, w, primary, muted)
            lo = add_layout(name .. '_bg')
            lo.geometry = {x = cx, y = cy, an = 5, w = w, h = 32}
            if primary then
                lo.style = osc_styles.StatusButtonOn
                lo.alpha[1] = 0
            else
                lo.style = osc_styles.StatusButtonBorder
                lo.alpha[1] = 255
                lo.alpha[3] = 136
            end
            lo.layer = 91
            lo.box.radius = 1
            lo = add_layout(name)
            lo.geometry = {x = cx, y = cy, an = 5, w = w, h = 32}
            lo.style = muted and osc_styles.CardButtonMuted or osc_styles.CardButton
            lo.layer = 92
        end

        if automatic then
            -- Card at the bottom right, above the seekbar.
            local card_w = math.min(380, osc_param.playresx - 40)
            local card_h = 128
            local card_x = osc_param.playresx - card_w - 24
            local card_y = refY - 124 - card_h
            local inner_x = card_x + 18
            state.segment_feedback_card_w = card_w

            lo = add_layout('segment_feedback_bg')
            lo.geometry = {x = card_x, y = card_y, an = 7, w = card_w, h = card_h}
            lo.style = osc_styles.SegmentFeedbackBg
            lo.layer = 90
            lo.alpha[1] = 10
            lo.alpha[3] = 42
            lo.box.radius = 2

            lo = add_layout('segment_feedback_kicker')
            lo.geometry = {x = inner_x, y = card_y + 24, an = 4, w = card_w - 36, h = 20}
            lo.style = osc_styles.CardKicker
            lo.layer = 91

            lo = add_layout('segment_feedback_title')
            lo.geometry = {x = inner_x, y = card_y + 50, an = 4, w = card_w - 36, h = 26}
            lo.style = osc_styles.CardTitle
            lo.layer = 91
            lo.button.maxchars = 34

            local button_y = card_y + card_h - 32
            add_button('segment_feedback_yes', inner_x + 55, button_y, 110, true)
            add_button('segment_feedback_no', inner_x + 110 + 10 + 65, button_y, 130, false, true)

            lo = add_layout('segment_feedback_progress')
            lo.geometry = {x = card_x, y = card_y + card_h - 3, an = 7, w = card_w, h = 3}
            lo.style = osc_styles.CardProgress
            lo.layer = 93
        else
            local prompt_width = math.min(540, osc_param.playresx - 40)
            local prompt_height = 112
            local prompt_x = refX - prompt_width / 2
            local prompt_y = math.max(30, refY - 255)
            local button_count = elements['segment_feedback_unsure'] and 3 or 2
            local button_width = math.min(140, (prompt_width - 56) / button_count)
            local button_gap = 10
            local buttons_width = button_width * button_count + button_gap * (button_count - 1)
            local button_x = refX - buttons_width / 2 + button_width / 2

            lo = add_layout('segment_feedback_bg')
            lo.geometry = {x = prompt_x, y = prompt_y, an = 7, w = prompt_width, h = prompt_height}
            lo.style = osc_styles.SegmentFeedbackBg
            lo.layer = 90
            lo.alpha[1] = 10
            lo.alpha[3] = 42
            lo.box.radius = 2

            lo = add_layout('segment_feedback_title')
            lo.geometry = {x = refX, y = prompt_y + 30, an = 5, w = prompt_width - 24, h = 28}
            lo.style = osc_styles.SegmentFeedbackTitle
            lo.layer = 91

            local button_y = prompt_y + prompt_height - 32
            add_button('segment_feedback_yes', button_x, button_y, button_width, true)
            add_button('segment_feedback_no', button_x + button_width + button_gap, button_y, button_width, false)
            if elements['segment_feedback_unsure'] then
                add_button('segment_feedback_unsure', button_x + (button_width + button_gap) * 2,
                    button_y, button_width, false, true)
            end
        end
    end

	lo = add_layout('tog_fs')
    lo.geometry = {x = osc_geo.w - 37, y = refY - 40, an = 5, w = 24, h = 24}
    lo.style = osc_styles.Ctrl3
    lo.visible = (osc_param.playresx >= 540)    

	lo = add_layout('tog_info')
    lo.geometry = {x = osc_geo.w - 87, y = refY - 40, an = 5, w = 24, h = 24}
    lo.style = osc_styles.Ctrl3
    lo.visible = (osc_param.playresx >= 600)

    lo = add_layout('episode_list')
    lo.geometry = {x = osc_geo.w - 137, y = refY - 40, an = 5, w = 24, h = 24}
    lo.style = osc_styles.Ctrl3 .. (state.track_menu_type == 'episodes' and osc_styles.ControlActive or '')
    lo.visible = (osc_param.playresx >= 600)
    
    -- With the file name line, the title lines move up.
    local file_line = elements['title_file'] and elements['title_file'].has_line
    local title_y = file_line and (refY - 134) or (refY - 124)
    if file_line then
        lo = add_layout('title_file')
        lo.geometry = { x = 25, y = refY - 113, an = 1, w = osc_geo.w - 50, h = 18 }
        lo.style = osc_styles.TitleFile
        lo.alpha[3] = 0
        lo.button.maxchars = (osc_geo.w - 50) / 6.5
    end

    geo = { x = 25, y = title_y, an = 1, w = osc_geo.w - 50, h = 40 }
    lo = add_layout('title')
    lo.geometry = geo
    lo.style = string.format('%s{\\clip(%f,%f,%f,%f)}', osc_styles.Title,
								geo.x, geo.y - geo.h, geo.x + geo.w , geo.y + 5)
	lo.alpha[3] = 0
    lo.button.maxchars = geo.w / 18

    lo = add_layout('title_show')
    lo.geometry = { x = 25, y = title_y - 38, an = 1, w = osc_geo.w - 50, h = 22 }
    lo.style = osc_styles.TitleShow
    lo.alpha[3] = 0
    lo.button.maxchars = geo.w / 11
end

-- Validate string type user options
function validate_user_opts()
    if user_opts.windowcontrols ~= 'auto' and
       user_opts.windowcontrols ~= 'yes' and
       user_opts.windowcontrols ~= 'no' then
        msg.warn('windowcontrols cannot be \'' ..
                user_opts.windowcontrols .. '\'. Ignoring.')
        user_opts.windowcontrols = 'auto'
    end
end

function update_options(list)
    validate_user_opts()
    request_tick()
    visibility_mode(user_opts.visibility, true)
    update_duration_watch()
    request_init()
end

-- OSC INIT
function osc_init()
    msg.debug('osc_init')

    -- set canvas resolution according to display aspect and scaling setting
    local baseResY = 720
    local display_w, display_h, display_aspect = mp.get_osd_size()
    local scale = 1

    if (mp.get_property('video') == 'no') then -- dummy/forced window
        scale = user_opts.scaleforcedwindow
    elseif state.fullscreen then
        scale = user_opts.scalefullscreen
    else
        scale = user_opts.scalewindowed
    end

    if user_opts.vidscale then
        osc_param.unscaled_y = baseResY
    else
        osc_param.unscaled_y = display_h
    end
    osc_param.playresy = osc_param.unscaled_y / scale
    if (display_aspect > 0) then
        osc_param.display_aspect = display_aspect
    end
    osc_param.playresx = osc_param.playresy * osc_param.display_aspect

    -- stop seeking with the slider to prevent skipping files
    state.active_element = nil

    elements = {}

    -- some often needed stuff
    local pl_count = mp.get_property_number('playlist-count', 0)
    local have_pl = (pl_count > 1)
    local pl_pos = mp.get_property_number('playlist-pos', 0) + 1
    local have_smart_next = mp.get_property_bool('user-data/streamee-smart-next-available', false)
    local have_ch = (mp.get_property_number('chapters', 0) > 0)
    local loop = mp.get_property('loop-playlist', 'no')

    local ne

    -- playlist buttons
    -- prev
    ne = new_element('pl_prev', 'button')

    ne.content = icons.previous
    ne.enabled = (pl_pos > 1) or (loop ~= 'no') or have_smart_next
    ne.eventresponder['mbtn_left_up'] =
        function ()
            if (pl_pos > 1) or (loop ~= 'no') then
                mp.commandv('playlist-prev', 'weak')
                return
            end

            if have_smart_next then
                local previous_request = mp.get_property_number('user-data/streamee-smart-next-request', 0)
                local request_id = math.max(previous_request + 1, math.floor(mp.get_time() * 1000))
                mp.set_property('user-data/streamee-smart-episode-direction', 'previous')
                mp.set_property_number('user-data/streamee-smart-next-request', request_id)
                show_message('Finding previous episode...')
            end
        end
    ne.eventresponder['mbtn_right_up'] =
        function () show_message(get_playlist()) end

    --next
    ne = new_element('pl_next', 'button')

    ne.content = icons.next
    ne.enabled = (have_pl and (pl_pos < pl_count)) or (loop ~= 'no') or have_smart_next
    ne.eventresponder['mbtn_left_up'] =
        function ()
            if (have_pl and (pl_pos < pl_count)) or (loop ~= 'no') then
                mp.commandv('playlist-next', 'weak')
                return
            end

            if have_smart_next then
                local previous_request = mp.get_property_number('user-data/streamee-smart-next-request', 0)
                local request_id = math.max(previous_request + 1, math.floor(mp.get_time() * 1000))
                mp.set_property('user-data/streamee-smart-episode-direction', 'next')
                mp.set_property_number('user-data/streamee-smart-next-request', request_id)
                show_message('Finding next episode...')
            end
        end
    ne.eventresponder['mbtn_right_up'] =
        function () show_message(get_playlist()) end


    --play control buttons
    --playpause
    ne = new_element('playpause', 'button')

    ne.content = function ()
        if mp.get_property('pause') == 'yes' then
            return (icons.play)
        else
            return (icons.pause)
        end
    end
    ne.eventresponder['mbtn_left_up'] =
        function () mp.commandv('cycle', 'pause') end
    --ne.eventresponder['mbtn_right_up'] =
    --    function () mp.commandv('script-binding', 'open-file-dialog') end

    if user_opts.showjump then
        local jumpamount = user_opts.jumpamount
        local jumpmode = user_opts.jumpmode
        local icons = jumpicons.default
        if user_opts.jumpiconnumber then
            icons = jumpicons[jumpamount] or jumpicons.default
        end

        --jumpback
        ne = new_element('jumpback', 'button')

        ne.softrepeat = true
        ne.content = icons[1]
        ne.eventresponder['mbtn_left_down'] =
            --function () mp.command('seek -5') end
            function () mp.commandv('seek', -jumpamount, jumpmode) end
        ne.eventresponder['shift+mbtn_left_down'] =
            function () mp.commandv('frame-back-step') end
        ne.eventresponder['mbtn_right_down'] =
            --function () mp.command('seek -60') end
            function () mp.commandv('seek', -60, jumpmode) end
        ne.eventresponder['enter'] =
            --function () mp.command('seek -5') end
            function () mp.commandv('seek', -jumpamount, jumpmode) end


        --jumpfrwd
        ne = new_element('jumpfrwd', 'button')

        ne.softrepeat = true
        ne.content = icons[2]
        ne.eventresponder['mbtn_left_down'] =
            --function () mp.command('seek +5') end
            function () mp.commandv('seek', jumpamount, jumpmode) end
        ne.eventresponder['shift+mbtn_left_down'] =
            function () mp.commandv('frame-step') end
        ne.eventresponder['mbtn_right_down'] =
            --function () mp.command('seek +60') end
            function () mp.commandv('seek', 60, jumpmode) end
        ne.eventresponder['enter'] =
            --function () mp.command('seek +5') end
            function () mp.commandv('seek', jumpamount, jumpmode) end
    end
    

    --skipback
    ne = new_element('skipback', 'button')

    ne.softrepeat = true
    ne.content = icons.backward
    ne.enabled = (have_ch) -- disables button when no chapters available.
    ne.eventresponder['mbtn_left_down'] =
        --function () mp.command('seek -5') end
        --function () mp.commandv('seek', -5, 'relative', 'keyframes') end
        function () mp.commandv("add", "chapter", -1) end
    --ne.eventresponder['shift+mbtn_left_down'] =
        --function () mp.commandv('frame-back-step') end
    ne.eventresponder['mbtn_right_down'] =
        function () show_message(get_chapterlist()) end
        --function () mp.command('seek -60') end
        --function () mp.commandv('seek', -60, 'relative', 'keyframes') end
    ne.eventresponder['enter'] =
        --function () mp.command('seek -5') end
        --function () mp.commandv('seek', -5, 'relative', 'keyframes') end
        function () mp.commandv("add", "chapter", -1) end

    --skipfrwd
    ne = new_element('skipfrwd', 'button')

    ne.softrepeat = true
    ne.content = icons.forward
    ne.enabled = (have_ch) -- disables button when no chapters available.
    ne.eventresponder['mbtn_left_down'] =
        --function () mp.command('seek +5') end
        --function () mp.commandv('seek', 5, 'relative', 'keyframes') end
        function () mp.commandv("add", "chapter", 1) end
    --ne.eventresponder['shift+mbtn_left_down'] =
        --function () mp.commandv('frame-step') end
    ne.eventresponder['mbtn_right_down'] =
        function () show_message(get_chapterlist()) end
        --function () mp.command('seek +60') end
        --function () mp.commandv('seek', 60, 'relative', 'keyframes') end
    ne.eventresponder['enter'] =
        --function () mp.command('seek +5') end
        --function () mp.commandv('seek', 5, 'relative', 'keyframes') end
        function () mp.commandv("add", "chapter", 1) end

    --
    update_tracklist()
    
    --cy_audio
    ne = new_element('cy_audio', 'button')
    ne.enabled = (#tracks_osc.audio > 0)
    ne.off = (get_track('audio') == 0)
    ne.visible = (osc_param.playresx >= 540)
    ne.content = icons.volume
    ne.tooltip_style = osc_styles.Tooltip
    ne.tooltipF = function () return current_track_tooltip('audio') end
    ne.eventresponder['mbtn_left_up'] =
        function () open_track_menu('audio') end
    ne.eventresponder['mbtn_right_up'] =
        function () close_track_menu(); set_track('audio', 1) end
    ne.eventresponder['enter'] =
        function () open_track_menu('audio') end

    --cy_sub
    ne = new_element('cy_sub', 'button')
    ne.enabled = (#tracks_osc.sub > 0)
    ne.off = (get_track('sub') == 0)
    ne.visible = (osc_param.playresx >= 600)
    ne.content = icons.sub
    ne.tooltip_style = osc_styles.Tooltip
    ne.tooltipF = function () return current_track_tooltip('sub') end
    ne.eventresponder['mbtn_left_up'] =
        function () open_track_menu('sub') end
    ne.eventresponder['mbtn_right_up'] =
        function () close_track_menu(); set_track('sub', 1) end
    ne.eventresponder['enter'] =
        function () open_track_menu('sub') end

    if state.track_menu_type then
        local menu_type = state.track_menu_type
        local model = menu_type == 'episodes' and episode_menu_model() or nil
        local menu_items = model and model.items or build_track_menu_items(menu_type)
        local menu_empty
        if model then
            menu_empty = #menu_items == 0
        else
            menu_empty = #menu_items <= 1 and #(tracks_osc[menu_type] or {}) == 0
        end
        if menu_empty then
            close_track_menu()
        else
            local max_first = math.max(1, #menu_items - track_menu_max_visible + 1)
            state.track_menu_first = limit_range(1, max_first, state.track_menu_first)
            local last = math.min(#menu_items, state.track_menu_first + track_menu_max_visible - 1)

            ne = new_element('track_menu_bg', 'box')
            -- Absorb clicks on the header and padding above the seekbar.
            ne.eventresponder['mbtn_left_down'] = function () end
            ne.eventresponder['wheel_up_press'] = function () scroll_track_menu(-1) end
            ne.eventresponder['wheel_down_press'] = function () scroll_track_menu(1) end

            ne = new_element('track_menu_title', 'button')
            if menu_type == 'audio' then
                ne.content = 'AUDIO TRACKS'
            elseif model then
                ne.content = model.title
            else
                ne.content = 'SUBTITLES'
            end
            -- Not a control: a click on the title does nothing.
            ne.eventresponder['mbtn_left_up'] = function () end

            if model and model.detail then
                ne = new_element('track_menu_title_detail', 'button')
                ne.content = model.detail
                ne.eventresponder['mbtn_left_up'] = function () end
            end

            -- A scrollbar when the list is longer than the menu.
            if #menu_items > track_menu_max_visible then
                new_element('track_menu_scroll_track', 'box')
                new_element('track_menu_scroll_thumb', 'box')
            end

            -- Season tabs.
            if model and model.tabs then
                local avail, arrows = episode_tab_space(model.seasons)
                local first = limit_range(1, episode_tab_max_first(model.seasons), state.episode_tab_first or 1)
                local last_tab = episode_tab_range(model.seasons, first, avail)
                state.episode_tab_first = first

                new_element('track_menu_tabbase', 'box')
                local function scroll_tabs(element, delta)
                    element.eventresponder['wheel_up_press'] = function () scroll_episode_tabs(-delta) end
                    element.eventresponder['wheel_down_press'] = function () scroll_episode_tabs(delta) end
                end
                for index = first, last_tab do
                    local season = model.seasons[index]
                    local hover = new_element('track_menu_tabhover_' .. index, 'box')
                    hover.hover_only = true
                    local tab = new_element('track_menu_tab_' .. index, 'button')
                    tab.content = season.label
                    tab.season_tab_active = season.key == model.open_season
                    tab.season_tab_current = season.key == model.current_season
                    tab.season_tab_watched = season.aired > 0 and season.watched == season.aired
                    tab.eventresponder['mbtn_left_up'] = function ()
                        select_episode_menu_season(season.key)
                    end
                    scroll_tabs(tab, 1)
                    if tab.season_tab_active then
                        new_element('track_menu_tabline', 'box')
                    end
                end
                if arrows then
                    ne = new_element('track_menu_tab_prev', 'button')
                    ne.content = icons.caret_left
                    ne.enabled = first > 1
                    ne.eventresponder['mbtn_left_up'] = function () scroll_episode_tabs(-1) end
                    scroll_tabs(ne, 1)
                    ne = new_element('track_menu_tab_next', 'button')
                    ne.content = icons.caret_right
                    ne.enabled = last_tab < #model.seasons
                    ne.eventresponder['mbtn_left_up'] = function () scroll_episode_tabs(1) end
                    scroll_tabs(ne, 1)
                end
            end

            -- Subtitle delay row at the bottom of the subtitle menu.
            if menu_type == 'sub' then
                new_element('track_menu_footer_line', 'box')
                ne = new_element('track_menu_delay_label', 'button')
                ne.content = 'DELAY'
                ne.eventresponder['mbtn_left_up'] = function () end
                for _, spec in ipairs({{'minus', '−', -0.1}, {'plus', '+', 0.1}}) do
                    new_element('track_menu_delay_' .. spec[1] .. '_bg', 'box')
                    ne = new_element('track_menu_delay_' .. spec[1], 'button')
                    ne.content = spec[2]
                    ne.hover_style = osc_styles.ControlHover
                    ne.tooltip_style = osc_styles.Tooltip
                    ne.tooltipF = spec[3] < 0 and 'Subtitles 100 ms earlier' or 'Subtitles 100 ms later'
                    local delta = spec[3]
                    ne.eventresponder['mbtn_left_up'] = function () adjust_sub_delay(delta) end
                end
                ne = new_element('track_menu_delay_value', 'button')
                ne.content = function ()
                    local delay = mp.get_property_number('sub-delay', 0) * 1000
                    if math.abs(delay) < 0.5 then return '0 ms' end
                    return string.format('%+.0f ms', delay)
                end
                ne.hover_style = osc_styles.ControlHover
                ne.tooltip_style = osc_styles.Tooltip
                ne.tooltipF = 'Reset to 0 ms'
                ne.eventresponder['mbtn_left_up'] = function ()
                    mp.set_property_number('sub-delay', 0)
                    show_message('Subtitle delay: 0 ms')
                end
            end

            -- An icon from the icon font, then the menu font again.
            local function menu_icon(glyph, size, text_size)
                return string.format('{\\fnmaterial-design-iconic-font\\fs%d}%s{\\fn%s\\fs%d}   ',
                    size, glyph, user_opts.font, text_size)
            end

            for item_index = state.track_menu_first, last do
                local item = menu_items[item_index]
                local row_name = 'track_menu_item_' .. item_index

                -- Background boxes: one shows on hover, one marks the current row.
                local hover = new_element('track_menu_hover_' .. item_index, 'box')
                hover.hover_only = true
                hover.hover_focus = state.track_menu_keyboard and item_index == state.track_menu_focus
                if item.selected then
                    new_element('track_menu_selbg_' .. item_index, 'box')
                end

                local row = new_element(row_name, 'button')
                row.track_menu_item = true
                if model then
                    row.track_menu_selected = item.selected
                    row.track_menu_watched = item.watched
                    row.track_menu_upcoming = item.upcoming
                    local glyph = icons.circle
                    if item.selected then
                        glyph = icons.circle_dot
                    elseif item.watched then
                        glyph = icons.check
                    end
                    local text = menu_icon(glyph, 15, 17) .. item.label
                    if item.progress then
                        text = text .. string.format('{\\1c&H356BFF&}   %d%%', item.progress)
                    elseif item.note then
                        text = text .. '   ·   ' .. item.note
                    end
                    row.content = text
                    if item.upcoming then
                        row.eventresponder['mbtn_left_up'] = function ()
                            show_message((item.note or 'Not aired yet') .. '.')
                        end
                    else
                        row.eventresponder['mbtn_left_up'] = function ()
                            select_track_menu_item(menu_type, item.value)
                        end
                    end
                else
                    row.track_menu_selected = item.selected
                    row.content = menu_icon(item.selected and icons.circle_dot or icons.circle, 15, 17)
                        .. item.label
                        .. (item.tags and ('   ' .. osc_styles.TrackTag .. item.tags) or '')
                    row.eventresponder['mbtn_left_up'] = function ()
                        select_track_menu_item(menu_type, item.value)
                    end
                end
            end
        end
    end

    -- Windows HDR toggle for the monitor currently containing the MPV window.
    -- The Tauri MPV IPC watcher handles the request and publishes the resulting
    -- state back through user-data/streamee-hdr-state.
    ne = new_element('hdr_button_border', 'box')
    ne.visible = (osc_param.playresx >= 700)

    ne = new_element('tog_hdr', 'button')
    ne.visible = (osc_param.playresx >= 700)
    ne.content = 'HDR'
    ne.off = (streamee_hdr_state ~= 'on')
    ne.tooltip_style = osc_styles.Tooltip
    ne.tooltipF = function ()
        if streamee_hdr_state == 'on' then
            return 'Windows HDR: On (playback monitor)'
        elseif streamee_hdr_state == 'unsupported' then
            return 'Windows HDR: Unsupported on this monitor'
        end
        return 'Windows HDR: Off (playback monitor)'
    end
    ne.eventresponder['mbtn_left_up'] = function ()
        local request = mp.get_property_number('user-data/streamee-hdr-toggle-request', 0)
        mp.set_property_number('user-data/streamee-hdr-toggle-request', request + 1)
    end
    ne.eventresponder['enter'] = ne.eventresponder['mbtn_left_up']

    -- Restart SVP when its MPV integration is enabled in Streamee Settings.
    ne = new_element('svp_button_border', 'box')
    ne.visible = streamee_svp_enabled and (osc_param.playresx >= 700)

    ne = new_element('restart_svp', 'button')
    ne.visible = streamee_svp_enabled and (osc_param.playresx >= 700)
    ne.content = 'SVP'
    ne.tooltip_style = osc_styles.Tooltip
    ne.tooltipF = function () return 'Restart SVP' end
    ne.eventresponder['mbtn_left_up'] = function ()
        local request = mp.get_property_number('user-data/streamee-svp-restart-request', 0)
        mp.set_property_number('user-data/streamee-svp-restart-request', request + 1)
    end
    ne.eventresponder['enter'] = ne.eventresponder['mbtn_left_up']
    
    -- vol_ctrl
    ne = new_element('vol_ctrl', 'button')
    ne.enabled = (get_track('audio')>0)
    ne.visible = (osc_param.playresx >= 650) and user_opts.volumecontrol
    ne.content = function ()
        if (state.mute) then
            return (icons.volume_mute)
        else
            return (icons.volume)
        end
    end
    ne.eventresponder['mbtn_left_up'] =
        function () mp.commandv('cycle', 'mute') end
    ne.eventresponder["wheel_up_press"] =
        function () mp.commandv("osd-auto", "add", "volume", 5) end
    ne.eventresponder["wheel_down_press"] =
        function () mp.commandv("osd-auto", "add", "volume", -5) end
    
    --tog_fs
    ne = new_element('tog_fs', 'button')
    ne.content = function ()
        if (state.fullscreen) then
            return (icons.minimize)
        else
            return (icons.fullscreen)
        end
    end
    ne.visible = (osc_param.playresx >= 540)
    ne.eventresponder['mbtn_left_up'] =
        function () mp.commandv('cycle', 'fullscreen') end

    --episode_list
    ne = new_element('episode_list', 'button')
    ne.content = icons.episodes
    ne.visible = (osc_param.playresx >= 600)
    ne.enabled = #build_episode_menu_items() > 0
    ne.tooltip_style = osc_styles.Tooltip
    ne.tooltipF = function () return 'Episodes' end
    ne.eventresponder['mbtn_left_up'] =
        function () open_track_menu('episodes') end
    ne.eventresponder['enter'] =
        function () open_track_menu('episodes') end

    --tog_info
    ne = new_element('tog_info', 'button')
    ne.content = icons.info
    ne.visible = (osc_param.playresx >= 600)
    ne.eventresponder['mbtn_left_up'] =
        function () mp.commandv('script-binding', 'stats/display-stats-toggle') end

    -- title
    ne = new_element('title', 'button')
    ne.content = function ()
        if not state.forced_title then
            local index = current_episode_index()
            if index then
                local label = episode_entry_label(streamee_episode_list.episodes[index])
                if label ~= '' then return label end
            end
        end
        local title = state.forced_title or
                      mp.command_native({"expand-text", user_opts.title})
        if state.paused then
			title = title:gsub('\\n', ' '):gsub('\\$', ''):gsub('{','\\{')
		else
			title = title:gsub('\\n', ' '):gsub('\\$', ''):gsub('{','\\{') --title = ' '
		end
        return not (title == '') and title or ' '
    end
    ne.visible = osc_param.playresy >= 320 and user_opts.showtitle
    
    -- The full file name (media title), small, under the episode title. It
    -- shows only when the title line shows the episode in place of it.
    ne = new_element('title_file', 'button')
    ne.has_line = current_episode_index() ~= nil
    ne.content = function ()
        if state.forced_title then return ' ' end
        local file = mp.command_native({"expand-text", user_opts.title}) or ''
        file = file:gsub('\\n', ' '):gsub('\\$', ''):gsub('{', '\\{')
        return file ~= '' and file or ' '
    end
    ne.visible = ne.has_line and osc_param.playresy >= 320 and user_opts.showtitle

    -- The show name, small, above the episode title.
    ne = new_element('title_show', 'button')
    ne.content = function ()
        local data = streamee_episode_list
        if type(data) == 'table' and type(data.title) == 'string' and data.title ~= '' and
            current_episode_index() and not state.forced_title then
            return track_menu_safe_text(data.title):upper()
        end
        return ' '
    end
    ne.visible = osc_param.playresy >= 320 and user_opts.showtitle

    --seekbar
    ne = new_element('seekbar', 'slider')

    ne.enabled = not (mp.get_property('percent-pos') == nil)
    state.slider_element = ne.enabled and ne or nil  -- used for forced_title
    ne.slider.segmentF = function ()
        local duration = mp.get_property_number('duration', nil)
        if not duration or duration <= 0 then return {} end

        local chapters = state.chapter_list or {}
        local chapter_segments = {}
        local starts = {}

        for _, chapter in ipairs(chapters) do
            if type(chapter.time) == 'number' and
               chapter.time >= 0 and chapter.time < duration then
                table.insert(starts, {
                    time = chapter.time,
                    title = chapter.title,
                })
            end
        end

        if #starts == 0 then return {} end

        if starts[1].time > 0 then
            table.insert(starts, 1, {time = 0, title = nil})
        end

        local seekbar_width = state.slider_element and
            state.slider_element.layout and
            state.slider_element.layout.geometry.w or 0
        local alternate = false

        for n, chapter in ipairs(starts) do
            local finish = starts[n + 1] and starts[n + 1].time or duration
            if finish > chapter.time then
                local special = get_chapter_segment_kind(chapter.title) == 'special'
                local visual_width = (finish - chapter.time) / duration * seekbar_width
                table.insert(chapter_segments, {
                    start = chapter.time / duration * 100,
                    finish = finish / duration * 100,
                    played_style = special and osc_styles.SeekbarChapterSpecial or
                        (alternate and osc_styles.SeekbarChapterB or osc_styles.SeekbarChapterA),
                    unplayed_style = special and osc_styles.SeekbarChapterSpecialDim or
                        (alternate and osc_styles.SeekbarChapterDimB or osc_styles.SeekbarChapterDimA),
                })

                -- Keep very short chapters seekable without turning a dense
                -- chapter list into a high-contrast barcode.
                if not special and visual_width >= 6 then
                    alternate = not alternate
                end
            end
        end

        return chapter_segments
    end
    ne.slider.semanticSegmentF = function ()
        local duration = mp.get_property_number('duration', nil)
        if not duration or duration <= 0 then return {} end

        local segments = {}
        for _, segment in ipairs(state.detected_segments or {}) do
            local start_sec = math.max(0, segment.start_sec)
            local end_sec = math.min(duration, segment.end_sec)
            if end_sec > start_sec then
                local colours = {
                    intro = {osc_styles.SeekbarIntro, osc_styles.SeekbarIntroDim},
                    recap = {osc_styles.SeekbarRecap, osc_styles.SeekbarRecapDim},
                    outro = {osc_styles.SeekbarOutro, osc_styles.SeekbarOutroDim},
                }
                local colour = colours[segment.kind] or
                    {osc_styles.SeekbarChapterSpecial, osc_styles.SeekbarChapterSpecialDim}
                table.insert(segments, {
                    start = start_sec / duration * 100,
                    finish = end_sec / duration * 100,
                    played_style = colour[1],
                    unplayed_style = colour[2],
                })
            end
        end
        return segments
    end
    ne.slider.posF =
        function () return mp.get_property_number('percent-pos', nil) end
    ne.slider.tooltipF = function (pos)
        local duration = mp.get_property_number('duration', nil)
        if not ((duration == nil) or (pos == nil)) then
            local possec = duration * (pos / 100)
            local label = mp.format_time(possec)
            local detected_segment = get_detected_segment(possec)
            if detected_segment then
                local detected_labels = {
                    intro = 'Intro',
                    recap = 'Recap',
                    outro = 'Outro',
                }
                label = label .. ' · ' .. (detected_labels[detected_segment.kind] or 'Segment')
            end
            if is_position_cached(possec) then
                label = label .. ' · Cached'
            end
            return label
        else
            return ''
        end
    end
    ne.slider.seekRangesF = function()
        if not user_opts.seekrange then
            return nil
        end
        local cache_state = state.cache_state
        if not cache_state then
            return nil
        end
        local duration = mp.get_property_number('duration', nil)
        if (duration == nil) or duration <= 0 then
            return nil
        end
        local ranges = cache_state['seekable-ranges']
        if #ranges == 0 then
            return nil
        end
        local nranges = {}
        for _, range in pairs(ranges) do
            nranges[#nranges + 1] = {
                ['start'] = 100 * range['start'] / duration,
                ['end'] = 100 * range['end'] / duration,
            }
        end
        return nranges
    end
    ne.eventresponder['mouse_move'] = --keyframe seeking when mouse is dragged
        function (element)
			if not element.state.mbtnleft then return end -- allow drag for mbtnleft only!
            -- mouse move events may pile up during seeking and may still get
            -- sent when the user is done seeking, so we need to throw away
            -- identical seeks
            local seekto = get_slider_value(element)
            if (element.state.lastseek == nil) or
                (not (element.state.lastseek == seekto)) then
                    local flags = 'absolute-percent'
                    if not user_opts.seekbarkeyframes then
                        flags = flags .. '+exact'
                    end
                    mp.commandv('seek', seekto, flags)
                    element.state.lastseek = seekto
            end

        end
    ne.eventresponder['mbtn_left_down'] = --exact seeks on single clicks
        function (element)
			mp.commandv('seek', get_slider_value(element), 'absolute-percent', 'exact')
			element.state.mbtnleft = true
		end
	ne.eventresponder['mbtn_left_up'] =
		function (element) element.state.mbtnleft = false end
    ne.eventresponder['mbtn_right_down'] = --seeks to chapter start
        function (element)
			local duration = mp.get_property_number('duration', nil)
			if not (duration == nil) then
				local chapters = mp.get_property_native('chapter-list', {})
				if #chapters > 0 then
					local pos = get_slider_value(element)
					local ch = #chapters
					for n = 1, ch do
						if chapters[n].time / duration * 100 >= pos then
							ch = n - 1
							break
						end
					end
					mp.commandv('set', 'chapter', ch - 1)
					--if chapters[ch].title then show_message(chapters[ch].time) end
				end
			end
		end
    ne.eventresponder['reset'] =
        function (element) element.state.lastseek = nil end

    --volumebar
    ne = new_element('volumebar', 'slider')
    ne.visible = (osc_param.playresx >= 700) and user_opts.volumecontrol
    ne.enabled = (get_track('audio')>0)
    ne.slider.markerF = function ()
        return {}
    end
    ne.slider.seekRangesF = function()
      return nil
    end
    ne.slider.posF =
        function ()
            local val = mp.get_property_number('volume', nil)
            return val*val/100
        end
    ne.eventresponder['mouse_move'] =
        function (element)
            if not element.state.mbtnleft then return end -- allow drag for mbtnleft only!
            local seekto = get_slider_value(element)
            if (element.state.lastseek == nil) or
                (not (element.state.lastseek == seekto)) then
                    mp.commandv('set', 'volume', 10*math.sqrt(seekto))
                    element.state.lastseek = seekto
            end
        end
    ne.eventresponder['mbtn_left_down'] = --exact seeks on single clicks
        function (element)
            local seekto = get_slider_value(element)
            mp.commandv('set', 'volume', 10*math.sqrt(seekto))
            element.state.mbtnleft = true
        end
    ne.eventresponder['mbtn_left_up'] =
        function (element) element.state.mbtnleft = false end
    ne.eventresponder['reset'] =
        function (element) element.state.lastseek = nil end
    ne.eventresponder["wheel_up_press"] =
        function () mp.commandv("osd-auto", "add", "volume", 5) end
    ne.eventresponder["wheel_down_press"] =
        function () mp.commandv("osd-auto", "add", "volume", -5) end
    
    -- tc_left: position and duration
    ne = new_element('tc_left', 'button')
    ne.content = function ()
        local full = state.fulltime
        local position = mp.get_property_osd(full and 'playback-time/full' or 'playback-time') or '--:--'
        if mp.get_property_number('duration', 0) > 0 then
            return position .. '  /  ' .. mp.get_property_osd(full and 'duration/full' or 'duration')
        end
        return position
    end
    ne.eventresponder["mbtn_left_up"] = function ()
        state.fulltime = not state.fulltime
        request_init()
    end
    -- tc_right: the clock time when the video ends, or the time left
    ne = new_element('tc_right', 'button')
    ne.content = function ()
        if (mp.get_property_number('duration', 0) <= 0) then return ' ' end
        if state.rightTC_trem then
            return '-' .. mp.get_property_osd('playtime-remaining')
        end
        local remaining = mp.get_property_number('playtime-remaining', 0)
        return 'Ends ' .. os.date('%H:%M', os.time() + math.floor(remaining + 0.5))
    end
    ne.eventresponder['mbtn_left_up'] =
        function () state.rightTC_trem = not state.rightTC_trem end

    if state.segment_feedback_prompt then
        local automatic = state.segment_feedback_prompt.automatic
        new_element('segment_feedback_bg', 'box')

        -- An automatic prompt is an 'Up Next' / 'Skipping intro' card with
        -- a countdown bar. A question is a card with answer buttons.
        if automatic then
            ne = new_element('segment_feedback_kicker', 'button')
            ne.content = function ()
                local prompt = state.segment_feedback_prompt
                if not prompt then return '' end
                local remaining = math.max(
                    1,
                    math.ceil(prompt.countdown_seconds - (mp.get_time() - prompt.shown_at))
                )
                local label = prompt.kind == 'intro' and 'SKIPPING INTRO' or 'UP NEXT'
                return label .. '  ·  ' .. remaining .. ' s'
            end
            ne.styledown = false

            ne = new_element('segment_feedback_progress', 'button')
            ne.content = function ()
                local prompt = state.segment_feedback_prompt
                local w = state.segment_feedback_card_w or 0
                if not prompt or w <= 0 then return '' end
                local left = 1 - (mp.get_time() - prompt.shown_at) / prompt.countdown_seconds
                local bar = math.max(0, math.min(1, left)) * w
                return string.format('{\\p1}m 0 0 l %.1f 0 %.1f 3 0 3{\\p0}', bar, bar)
            end
            ne.styledown = false
        end

        ne = new_element('segment_feedback_title', 'button')
        ne.content = function ()
            local prompt = state.segment_feedback_prompt
            if not prompt then return '' end
            if prompt.automatic then
                if prompt.kind == 'outro' then
                    return adjacent_episode_label(1) or 'Next episode'
                end
                return 'Learned intro  ·  ' .. prompt.source
            end
            if prompt.kind == 'intro' then
                return 'Is this the intro?  ·  ' .. prompt.source
            end
            return 'Does the outro start here?  ·  ' .. prompt.source
        end
        ne.styledown = false

        new_element('segment_feedback_yes_bg', 'box')
        ne = new_element('segment_feedback_yes', 'button')
        ne.content = function ()
            local prompt = state.segment_feedback_prompt
            if prompt and prompt.automatic then
                return prompt.kind == 'intro' and 'Skip now' or 'Play now'
            end
            return prompt and prompt.kind == 'intro' and 'Yes, skip' or 'Yes, next'
        end
        ne.eventresponder['mbtn_left_up'] =
            function () respond_to_segment_feedback('yes', 'user-response') end

        new_element('segment_feedback_no_bg', 'box')
        ne = new_element('segment_feedback_no', 'button')
        ne.content = function ()
            local prompt = state.segment_feedback_prompt
            return prompt and prompt.automatic and 'Keep watching' or 'No'
        end
        ne.hover_style = osc_styles.ControlHover
        ne.eventresponder['mbtn_left_up'] =
            function () respond_to_segment_feedback('no', 'user-response') end

        if not automatic then
            new_element('segment_feedback_unsure_bg', 'box')
            ne = new_element('segment_feedback_unsure', 'button')
            ne.content = 'Not sure'
            ne.hover_style = osc_styles.ControlHover
            ne.eventresponder['mbtn_left_up'] =
                function () respond_to_segment_feedback('not-sure', 'user-response') end
        end
    end

    -- Hover colour and tooltips for the control buttons.
    for _, name in ipairs({'pl_prev', 'playpause', 'pl_next', 'cy_audio', 'cy_sub',
                           'episode_list', 'tog_info', 'tog_fs', 'vol_ctrl',
                           'tc_left', 'tc_right'}) do
        if elements[name] then
            elements[name].hover_style = osc_styles.ControlHover
            elements[name].tooltip_style = osc_styles.Tooltip
        end
    end
    elements['playpause'].tooltipF = function ()
        return state.paused and 'Play' or 'Pause'
    end
    elements['pl_next'].tooltipF = function ()
        local label = adjacent_episode_label(1)
        if label then return 'Next: ' .. label end
        return (pl_count > 1) and 'Next file' or 'Next episode'
    end
    elements['pl_prev'].tooltipF = function ()
        local label = adjacent_episode_label(-1)
        if label then return 'Previous: ' .. label end
        return (pl_count > 1) and 'Previous file' or 'Previous episode'
    end
    elements['tog_info'].tooltipF = 'Statistics'
    elements['tog_fs'].tooltipF = function ()
        return state.fullscreen and 'Exit fullscreen' or 'Fullscreen'
    end

    -- load layout
    layouts()

    -- load window controls
    if window_controls_enabled() then
        window_controls()
    end

    --do something with the elements
    prepare_elements()
end

function shutdown()
    clear_thumbfast()
    mp.remove_key_binding(track_menu_escape_binding)
    remove_segment_feedback_bindings()
    if state.segment_feedback_timer then
        state.segment_feedback_timer:kill()
    end
end

--
-- Other important stuff
--

local function force_hide_idle_cursor()
    if state.cursor_forced_hidden then return end

    state.cursor_autohide_restore = mp.get_property('cursor-autohide', '1000')
    state.cursor_forced_hidden = true
    state.cursor_restore_generation = state.cursor_restore_generation + 1
    mp.set_property('cursor-autohide', 'always')
end

local function restore_cursor_autohide_on_mouse_move()
    if not state.cursor_forced_hidden then return end

    local restore = state.cursor_autohide_restore or '1000'
    state.cursor_forced_hidden = false
    state.cursor_autohide_restore = nil
    state.cursor_restore_generation = state.cursor_restore_generation + 1
    local generation = state.cursor_restore_generation

    if restore == 'always' then return end

    -- Make the real movement visible immediately, then restore the user's
    -- configured timer on the next tick so MPV resumes its normal behavior.
    mp.set_property('cursor-autohide', 'no')
    if restore ~= 'no' then
        mp.add_timeout(0, function()
            if not state.cursor_forced_hidden and
               state.cursor_restore_generation == generation then
                mp.set_property('cursor-autohide', restore)
            end
        end)
    end
end

function show_osc()
    -- show when disabled can happen (e.g. mouse_move) due to async/delayed unbinding
    if not state.enabled then return end

    msg.trace('show_osc')
    --remember last time of invocation (mouse move)
    state.showtime = mp.get_time()

    osc_visible(true)
    
    if user_opts.keyboardnavigation == true then
        osc_enable_key_bindings()
    end

    if (user_opts.fadeduration > 0) then
        state.anitype = nil
    end
end

function hide_osc()
    msg.trace('hide_osc')
    close_track_menu()
    clear_thumbfast()
    if not state.enabled then
        -- typically hide happens at render() from tick(), but now tick() is
        -- no-op and won't render again to remove the osc, so do that manually.
        state.osc_visible = false
        render_wipe()
        if user_opts.keyboardnavigation == true then
            osc_disable_key_bindings()
        end
    elseif (user_opts.fadeduration > 0) then
        if not(state.osc_visible == false) then
            state.anitype = 'out'
            request_tick()
        end
    else
        osc_visible(false)
    end
end

function osc_visible(visible)
    if state.osc_visible ~= visible then
        state.osc_visible = visible
    end
    request_tick()
end

function pause_state(name, enabled)
    state.paused = enabled
    mp.add_timeout(0.1, function() state.osd:update() end) 
    if user_opts.showonpause then
		if enabled then
			state.lastvisibility = user_opts.visibility
			visibility_mode("always", true)
			show_osc()
		else
			visibility_mode(state.lastvisibility, true)
		end
	end
    request_tick()
end

function cache_state(name, st)
    state.cache_state = st
    request_tick()
end

-- Request that tick() is called (which typically re-renders the OSC).
-- The tick is then either executed immediately, or rate-limited if it was
-- called a small time ago.
function request_tick()
    if state.tick_timer == nil then
        state.tick_timer = mp.add_timeout(0, tick)
    end

    if not state.tick_timer:is_enabled() then
        local now = mp.get_time()
        local timeout = tick_delay - (now - state.tick_last_time)
        if timeout < 0 then
            timeout = 0
        end
        state.tick_timer.timeout = timeout
        state.tick_timer:resume()
    end
end

function mouse_leave()
    close_track_menu()
    if not state.segment_feedback_prompt and get_hidetimeout() >= 0 then
        hide_osc()
    end
    -- reset mouse position
    state.last_mouseX, state.last_mouseY = nil, nil
    state.mouse_in_window = false
end

function request_init()
    state.initREQ = true
    request_tick()
end

-- Like request_init(), but also request an immediate update
function request_init_resize()
    request_init()
    -- ensure immediate update
    state.tick_timer:kill()
    state.tick_timer.timeout = 0
    state.tick_timer:resume()
end

function render_wipe()
    msg.trace('render_wipe()')
    state.osd:remove()
end

function render()
    msg.trace('rendering')
    local current_screen_sizeX, current_screen_sizeY, aspect = mp.get_osd_size()
    local mouseX, mouseY = get_virt_mouse_pos()
    local now = mp.get_time()

    -- check if display changed, if so request reinit
    if not (state.mp_screen_sizeX == current_screen_sizeX
        and state.mp_screen_sizeY == current_screen_sizeY) then

        request_init_resize()

        state.mp_screen_sizeX = current_screen_sizeX
        state.mp_screen_sizeY = current_screen_sizeY
    end

    -- init management
    if state.active_element then
        -- mouse is held down on some element - keep ticking and igore initReq
        -- till it's released, or else the mouse-up (click) will misbehave or
        -- get ignored. that's because osc_init() recreates the osc elements,
        -- but mouse handling depends on the elements staying unmodified
        -- between mouse-down and mouse-up (using the index active_element).
        request_tick()
    elseif state.initREQ then
        osc_init()
        state.initREQ = false

        -- store initial mouse position
        if (state.last_mouseX == nil or state.last_mouseY == nil)
            and not (mouseX == nil or mouseY == nil) then

            state.last_mouseX, state.last_mouseY = mouseX, mouseY
        end
    end


    -- fade animation
    if not(state.anitype == nil) then

        if (state.anistart == nil) then
            state.anistart = now
        end

        if (now < state.anistart + (user_opts.fadeduration/1000)) then

            if (state.anitype == 'in') then --fade in
                osc_visible(true)
                state.animation = scale_value(state.anistart,
                    (state.anistart + (user_opts.fadeduration/1000)),
                    255, 0, now)
            elseif (state.anitype == 'out') then --fade out
                state.animation = scale_value(state.anistart,
                    (state.anistart + (user_opts.fadeduration/1000)),
                    0, 255, now)
            end

        else
            if (state.anitype == 'out') then
                osc_visible(false)
            end
            state.anistart = nil
            state.animation = nil
            state.anitype =  nil
        end
    else
        state.anistart = nil
        state.animation = nil
        state.anitype =  nil
    end

    --mouse show/hide area
    for k,cords in pairs(osc_param.areas['showhide']) do
        set_virt_mouse_area(cords.x1, cords.y1, cords.x2, cords.y2, 'showhide')
    end
    if osc_param.areas['showhide_wc'] then
        for k,cords in pairs(osc_param.areas['showhide_wc']) do
            set_virt_mouse_area(cords.x1, cords.y1, cords.x2, cords.y2, 'showhide_wc')
        end
    else
        set_virt_mouse_area(0, 0, 0, 0, 'showhide_wc')
    end
    do_enable_keybindings()

    --mouse input area
    local mouse_over_osc = false

    for _,cords in ipairs(osc_param.areas['input']) do
        if state.osc_visible then -- activate only when OSC is actually visible
            set_virt_mouse_area(cords.x1, cords.y1, cords.x2, cords.y2, 'input')
        end
        if state.osc_visible ~= state.input_enabled then
            if state.osc_visible then
                mp.enable_key_bindings('input')
            else
                mp.disable_key_bindings('input')
            end
            state.input_enabled = state.osc_visible
        end

        if (mouse_hit_coords(cords.x1, cords.y1, cords.x2, cords.y2)) then
            mouse_over_osc = true
        end
    end

    if osc_param.areas['topinput'] then
        for _,cords in ipairs(osc_param.areas['topinput']) do
            if state.osc_visible then
                set_virt_mouse_area(cords.x1, cords.y1, cords.x2, cords.y2, 'topinput')
            end

            if state.osc_visible ~= state.topinput_enabled then
                if state.osc_visible then
                    mp.enable_key_bindings('topinput')
                else
                    mp.disable_key_bindings('topinput')
                end
                state.topinput_enabled = state.osc_visible
            end

            if (mouse_hit_coords(cords.x1, cords.y1, cords.x2, cords.y2)) then
                mouse_over_osc = true
            end
        end
    end

    if osc_param.areas['window-controls'] then
        for _,cords in ipairs(osc_param.areas['window-controls']) do
            if state.osc_visible then -- activate only when OSC is actually visible
                set_virt_mouse_area(cords.x1, cords.y1, cords.x2, cords.y2, 'window-controls')
            end

            if (mouse_hit_coords(cords.x1, cords.y1, cords.x2, cords.y2)) then
                mouse_over_osc = true
            end
        end
        set_window_controls_enabled(state.osc_visible)
    else
        set_window_controls_enabled(false)
    end

    if osc_param.areas['window-controls-title'] then
        for _,cords in ipairs(osc_param.areas['window-controls-title']) do
            if (mouse_hit_coords(cords.x1, cords.y1, cords.x2, cords.y2)) then
                mouse_over_osc = true
            end
        end
    end

    -- autohide
    if not state.segment_feedback_prompt and
       not (state.showtime == nil) and (get_hidetimeout() >= 0) then
        local timeout = state.showtime + (get_hidetimeout()/1000) - now
        if timeout <= 0 then
            if (state.active_element == nil) and not (mouse_over_osc) then
                hide_osc()
                force_hide_idle_cursor()
            end
        else
            -- the timer is only used to recheck the state and to possibly run
            -- the code above again
            if not state.hide_timer then
                state.hide_timer = mp.add_timeout(0, tick)
            end
            state.hide_timer.timeout = timeout
            -- re-arm
            state.hide_timer:kill()
            state.hide_timer:resume()
        end
    end


    -- actual rendering
    local ass = assdraw.ass_new()

    -- Messages and status panels
    local message_shown = render_message(ass)
    render_status_panels(ass, message_shown)

    -- Countdowns and status panels need a redraw several times a second.
    if (state.segment_feedback_prompt and state.segment_feedback_prompt.automatic) or
        state.buffering or (state.volume_panel_until or 0) > now then
        if not state.animation_timer then
            state.animation_timer = mp.add_timeout(0.1, request_tick)
        end
        state.animation_timer:kill()
        state.animation_timer:resume()
    end

    -- actual OSC
    if state.osc_visible then
        render_elements(ass)
    end

    -- submit
    set_osd(osc_param.playresy * osc_param.display_aspect,
            osc_param.playresy, ass.text)
    if state.segment_feedback_prompt and
       not state.segment_feedback_prompt.rendered then
        state.segment_feedback_prompt.rendered = true
        mp.set_property_number(
            'user-data/streamee-segment-feedback-rendered-request',
            state.segment_feedback_prompt.request_id
        )
    end
end

--
-- Eventhandling
--

local function element_has_action(element, action)
    return element and element.eventresponder and
        element.eventresponder[action]
end

function process_event(source, what)
    local action = string.format('%s%s', source,
        what and ('_' .. what) or '')

    if source == 'mbtn_left' and what == 'down' and state.track_menu_type then
        local inside_track_menu = false
        for n = 1, #elements do
            local element = elements[n]
            if mouse_hit(element) and
                (element.name:match('^track_menu_') or
                 element.name == 'cy_audio' or element.name == 'cy_sub' or
                 element.name == 'episode_list') then
                inside_track_menu = true
                break
            end
        end
        if not inside_track_menu then
            close_track_menu()
            return
        end
    end

    if what == 'down' or what == 'press' then

        -- Elements are sorted by drawing layer; only the topmost target owns the event.
        for n = #elements, 1, -1 do

            if mouse_hit(elements[n]) and
                elements[n].eventresponder and
                (elements[n].eventresponder[source .. '_up'] or
                    elements[n].eventresponder[action]) then

                if what == 'down' then
                    state.active_element = n
                    state.active_event_source = source
                end
                -- fire the down or press event if the element has one
                if element_has_action(elements[n], action) then
                    elements[n].eventresponder[action](elements[n])
                end
                break
            end
        end

    elseif what == 'up' then

        if elements[state.active_element] then
            local n = state.active_element

            if n == 0 then
                --click on background (does not work)
            elseif element_has_action(elements[n], action) and
                mouse_hit(elements[n]) then

                elements[n].eventresponder[action](elements[n])
            end

            --reset active element
            if element_has_action(elements[n], 'reset') then
                elements[n].eventresponder['reset'](elements[n])
            end

        end
        state.active_element = nil
        state.mouse_down_counter = 0

    elseif source == 'mouse_move' then

        restore_cursor_autohide_on_mouse_move()
        state.mouse_in_window = true

        local mouseX, mouseY = get_virt_mouse_pos()
        if (user_opts.minmousemove == 0) or
            (not ((state.last_mouseX == nil) or (state.last_mouseY == nil)) and
                ((math.abs(mouseX - state.last_mouseX) >= user_opts.minmousemove)
                    or (math.abs(mouseY - state.last_mouseY) >= user_opts.minmousemove)
                )
            ) then
            show_osc()
        end
        state.last_mouseX, state.last_mouseY = mouseX, mouseY

        local n = state.active_element
        if element_has_action(elements[n], action) then
            elements[n].eventresponder[action](elements[n])
        end
    end

    -- ensure rendering after any (mouse) event - icons could change etc
    request_tick()
end

local logo_lines = {
    -- White border
    "{\\c&HE5E5E5&\\p6}m 895 10 b 401 10 0 410 0 905 0 1399 401 1800 895 1800 1390 1800 1790 1399 1790 905 1790 410 1390 10 895 10 {\\p0}",
    -- Purple fill
    "{\\c&H682167&\\p6}m 925 42 b 463 42 87 418 87 880 87 1343 463 1718 925 1718 1388 1718 1763 1343 1763 880 1763 418 1388 42 925 42{\\p0}",
    -- Darker fill
    "{\\c&H430142&\\p6}m 1605 828 b 1605 1175 1324 1456 977 1456 631 1456 349 1175 349 828 349 482 631 200 977 200 1324 200 1605 482 1605 828{\\p0}",
    -- White fill
    "{\\c&HDDDBDD&\\p6}m 1296 910 b 1296 1131 1117 1310 897 1310 676 1310 497 1131 497 910 497 689 676 511 897 511 1117 511 1296 689 1296 910{\\p0}",
    -- Triangle
    "{\\c&H691F69&\\p6}m 762 1113 l 762 708 b 881 776 1000 843 1119 911 1000 978 881 1046 762 1113{\\p0}",
}

local santa_hat_lines = {
    -- Pompoms
    "{\\c&HC0C0C0&\\p6}m 500 -323 b 491 -322 481 -318 475 -311 465 -312 456 -319 446 -318 434 -314 427 -304 417 -297 410 -290 404 -282 395 -278 390 -274 387 -267 381 -265 377 -261 379 -254 384 -253 397 -244 409 -232 425 -228 437 -228 446 -218 457 -217 462 -216 466 -213 468 -209 471 -205 477 -203 482 -206 491 -211 499 -217 508 -222 532 -235 556 -249 576 -267 584 -272 584 -284 578 -290 569 -305 550 -312 533 -309 523 -310 515 -316 507 -321 505 -323 503 -323 500 -323{\\p0}",
    "{\\c&HE0E0E0&\\p6}m 315 -260 b 286 -258 259 -240 246 -215 235 -210 222 -215 211 -211 204 -188 177 -176 172 -151 170 -139 163 -128 154 -121 143 -103 141 -81 143 -60 139 -46 125 -34 129 -17 132 -1 134 16 142 30 145 56 161 80 181 96 196 114 210 133 231 144 266 153 303 138 328 115 373 79 401 28 423 -24 446 -73 465 -123 483 -174 487 -199 467 -225 442 -227 421 -232 402 -242 384 -254 364 -259 342 -250 322 -260 320 -260 317 -261 315 -260{\\p0}",
    -- Main cap
    "{\\c&H0000F0&\\p6}m 1151 -523 b 1016 -516 891 -458 769 -406 693 -369 624 -319 561 -262 526 -252 465 -235 479 -187 502 -147 551 -135 588 -111 1115 165 1379 232 1909 761 1926 800 1952 834 1987 858 2020 883 2053 912 2065 952 2088 1000 2146 962 2139 919 2162 836 2156 747 2143 662 2131 615 2116 567 2122 517 2120 410 2090 306 2089 199 2092 147 2071 99 2034 64 1987 5 1928 -41 1869 -86 1777 -157 1712 -256 1629 -337 1578 -389 1521 -436 1461 -476 1407 -509 1343 -507 1284 -515 1240 -519 1195 -521 1151 -523{\\p0}",
    -- Cap shadow
    "{\\c&H0000AA&\\p6}m 1657 248 b 1658 254 1659 261 1660 267 1669 276 1680 284 1689 293 1695 302 1700 311 1707 320 1716 325 1726 330 1735 335 1744 347 1752 360 1761 371 1753 352 1754 331 1753 311 1751 237 1751 163 1751 90 1752 64 1752 37 1767 14 1778 -3 1785 -24 1786 -45 1786 -60 1786 -77 1774 -87 1760 -96 1750 -78 1751 -65 1748 -37 1750 -8 1750 20 1734 78 1715 134 1699 192 1694 211 1689 231 1676 246 1671 251 1661 255 1657 248 m 1909 541 b 1914 542 1922 549 1917 539 1919 520 1921 502 1919 483 1918 458 1917 433 1915 407 1930 373 1942 338 1947 301 1952 270 1954 238 1951 207 1946 214 1947 229 1945 239 1939 278 1936 318 1924 356 1923 362 1913 382 1912 364 1906 301 1904 237 1891 175 1887 150 1892 126 1892 101 1892 68 1893 35 1888 2 1884 -9 1871 -20 1859 -14 1851 -6 1854 9 1854 20 1855 58 1864 95 1873 132 1883 179 1894 225 1899 273 1908 362 1910 451 1909 541{\\p0}",
    -- Brim and tip pompom
    "{\\c&HF8F8F8&\\p6}m 626 -191 b 565 -155 486 -196 428 -151 387 -115 327 -101 304 -47 273 2 267 59 249 113 219 157 217 213 215 265 217 309 260 302 285 283 373 264 465 264 555 257 608 252 655 292 709 287 759 294 816 276 863 298 903 340 972 324 1012 367 1061 394 1125 382 1167 424 1213 462 1268 482 1322 506 1385 546 1427 610 1479 662 1510 690 1534 725 1566 752 1611 796 1664 830 1703 880 1740 918 1747 986 1805 1005 1863 991 1897 932 1916 880 1914 823 1945 777 1961 725 1979 673 1957 622 1938 575 1912 534 1862 515 1836 473 1790 417 1755 351 1697 305 1658 266 1633 216 1593 176 1574 138 1539 116 1497 110 1448 101 1402 77 1371 37 1346 -16 1295 15 1254 6 1211 -27 1170 -62 1121 -86 1072 -104 1027 -128 976 -133 914 -130 851 -137 794 -162 740 -181 679 -168 626 -191 m 2051 917 b 1971 932 1929 1017 1919 1091 1912 1149 1923 1214 1970 1254 2000 1279 2027 1314 2066 1325 2139 1338 2212 1295 2254 1238 2281 1203 2287 1158 2282 1116 2292 1061 2273 1006 2229 970 2206 941 2167 938 2138 918{\\p0}",
}

-- called by mpv on every frame
function tick()
    if (not state.enabled) then return end

    if (state.idle) then
	   
        -- render idle message
        msg.trace('idle message')
        local _, _, display_aspect = mp.get_osd_size()
        local display_h = 360
        local display_w = display_h * display_aspect
        -- logo is rendered at 2^(6-1) = 32 times resolution with size 1800x1800
        local icon_x, icon_y = (display_w - 1800 / 32) / 2, 140
        local line_prefix = ('{\\rDefault\\an7\\1a&H00&\\bord0\\shad0\\pos(%f,%f)}'):format(icon_x, icon_y)

        local ass = assdraw.ass_new()
        -- mpv logo
        if user_opts.idlescreen then
            for i, line in ipairs(logo_lines) do
                ass:new_event()
                ass:append(line_prefix .. line)
            end
        end

        -- Santa hat
        if is_december and user_opts.idlescreen and not user_opts.greenandgrumpy then
            for i, line in ipairs(santa_hat_lines) do
                ass:new_event()
                ass:append(line_prefix .. line)
            end
        end
   
        if user_opts.idlescreen then
            ass:new_event()
            ass:pos(display_w / 2, icon_y + 65)
            ass:an(8)
            ass:append(texts.welcome)
        end
        set_osd(display_w, display_h, ass.text)

        if state.showhide_enabled then
            mp.disable_key_bindings('showhide')
            mp.disable_key_bindings('showhide_wc')
            state.showhide_enabled = false
        end


    elseif (state.fullscreen and user_opts.showfullscreen)
        or (not state.fullscreen and user_opts.showwindowed) then

        -- render the OSC
        render()
    else
        -- Flush OSD
        set_osd(osc_param.playresy, osc_param.playresy, '')
    end

    state.tick_last_time = mp.get_time()

    if state.anitype ~= nil then
        -- state.anistart can be nil - animation should now start, or it can
        -- be a timestamp when it started. state.idle has no animation.
        if not state.idle and
           (not state.anistart or
            mp.get_time() < 1 + state.anistart + user_opts.fadeduration/1000)
        then
            -- animating or starting, or still within 1s past the deadline
            request_tick()
        else
            kill_animation()
        end
    end
end

function do_enable_keybindings()
    if state.enabled then
        if not state.showhide_enabled then
            mp.enable_key_bindings('showhide', 'allow-vo-dragging+allow-hide-cursor')
            mp.enable_key_bindings('showhide_wc', 'allow-vo-dragging+allow-hide-cursor')
        end
        state.showhide_enabled = true
    end
end

function enable_osc(enable)
    state.enabled = enable
    if enable then
        do_enable_keybindings()
    else
        hide_osc() -- acts immediately when state.enabled == false
        if state.showhide_enabled then
            mp.disable_key_bindings('showhide')
            mp.disable_key_bindings('showhide_wc')
        end
        state.showhide_enabled = false
    end
end

-- duration is observed for the sole purpose of updating chapter markers
-- positions. live streams with chapters are very rare, and the update is also
-- expensive (with request_init), so it's only observed when we have chapters
-- and the user didn't disable the livemarkers option (update_duration_watch).
function on_duration() request_init() end

local duration_watched = false
function update_duration_watch()
    local want_watch = user_opts.livemarkers and
                       (mp.get_property_number("chapters", 0) or 0) > 0 and
                       true or false  -- ensure it's a boolean

    if (want_watch ~= duration_watched) then
        if want_watch then
            mp.observe_property("duration", nil, on_duration)
        else
            mp.unobserve_property(on_duration)
        end
        duration_watched = want_watch
    end
end

validate_user_opts()
update_duration_watch()

local function update_detected_segments(_, segments)
    local detected_segments = {}
    if type(segments) == 'table' then
        for _, segment in ipairs(segments) do
            local kind = type(segment) == 'table' and segment.kind or nil
            local start_sec = type(segment) == 'table' and tonumber(segment.start_sec) or nil
            local end_sec = type(segment) == 'table' and tonumber(segment.end_sec) or nil
            if (kind == 'intro' or kind == 'recap' or kind == 'outro') and
               start_sec and end_sec and start_sec >= 0 and end_sec > start_sec then
                table.insert(detected_segments, {
                    kind = kind,
                    start_sec = start_sec,
                    end_sec = end_sec,
                })
            end
        end
    end
    table.sort(detected_segments, function(a, b) return a.start_sec < b.start_sec end)
    state.detected_segments = detected_segments
    request_init()
end

-- Volume panel: shows for 1.5 s when the volume or mute changes. Changes
-- in the first seconds of a file (restored settings) do not show it.
state.volume_quiet_until = mp.get_time() + 3
local function on_volume_change()
    local now = mp.get_time()
    if now < (state.volume_quiet_until or 0) then return end
    state.volume_panel_until = now + 1.5
    request_tick()
end
mp.observe_property('volume', 'number', on_volume_change)
mp.observe_property('mute', 'bool', on_volume_change)

mp.observe_property('paused-for-cache', 'bool', function (_, value)
    state.buffering = value == true
    request_tick()
end)
mp.observe_property('cache-buffering-state', 'number', function (_, value)
    state.buffering_percent = value
    if state.buffering then request_tick() end
end)

local function on_start_file()
    state.volume_quiet_until = mp.get_time() + 3
    state.detected_segments = {}
    -- The app sends the new current episode after a different file loads.
    -- Until then, no row is marked as current, and the old episode can be
    -- selected again.
    if streamee_episode_list and mp.get_property('path') ~= streamee_episode_list_path then
        streamee_episode_list.current = nil
    end
    request_init()
end

mp.register_event('shutdown', shutdown)
mp.register_event('start-file', on_start_file)
mp.observe_property('track-list', nil, request_init)
mp.observe_property('playlist', nil, request_init)
mp.observe_property('user-data/streamee-smart-next-available', 'bool', request_init)
mp.observe_property('user-data/streamee-detected-segments', 'native', update_detected_segments)
mp.observe_property('user-data/streamee-episode-list', 'native', function(_, value)
    if type(value) == 'string' then
        value = value ~= '' and utils.parse_json(value) or nil
    end
    streamee_episode_list = type(value) == 'table' and value or nil
    streamee_episode_list_path = mp.get_property('path')
    request_init()
end)
mp.observe_property("chapter-list", "native", function(_, list)
    list = list or {}  -- safety, shouldn't return nil
    table.sort(list, function(a, b) return a.time < b.time end)
    state.chapter_list = list
    update_duration_watch()
    request_init()
end)

mp.register_script_message('osc-message', show_message)
mp.register_script_message('streamee-file-info', show_file_info_panel)
mp.register_script_message('streamee-help', show_help_panel)
mp.register_script_message('streamee-subtitle-lines', open_subtitle_lines)
mp.register_script_message(
    'streamee-segment-feedback-prompt',
    show_segment_feedback_prompt
)
mp.register_script_message('osc-chapterlist', function(dur)
    show_message(get_chapterlist(), dur)
end)
mp.register_script_message('osc-playlist', function(dur)
    show_message(get_playlist(), dur)
end)
mp.register_script_message('osc-tracklist', function(dur)
    local msg = {}
    for k,v in pairs(nicetypes) do
        table.insert(msg, get_tracklist(k))
    end
    show_message(table.concat(msg, '\n\n'), dur)
end)

mp.observe_property('fullscreen', 'bool',
    function(name, val)
        state.fullscreen = val
        request_init_resize()
    end
)
mp.observe_property('mute', 'bool',
    function(name, val)
        state.mute = val
    end
)
mp.observe_property('border', 'bool',
    function(name, val)
        state.border = val
        request_init_resize()
    end
)
mp.observe_property('window-maximized', 'bool',
    function(name, val)
        state.maximized = val
        request_init_resize()
    end
)
mp.observe_property('idle-active', 'bool',
    function(name, val)
        state.idle = val
        request_tick()
    end
)
mp.observe_property('pause', 'bool', pause_state)
mp.observe_property('demuxer-cache-state', 'native', cache_state)
mp.observe_property('vo-configured', 'bool', function(name, val)
    request_tick()
end)
mp.observe_property('playback-time', 'number', function(name, val)
    request_tick()
end)
mp.observe_property('osd-dimensions', 'native', function(name, val)
    -- (we could use the value instead of re-querying it all the time, but then
    --  we might have to worry about property update ordering)
    request_init_resize()
end)
mp.register_event('file-loaded', function()
    if get_hidetimeout() >= 0 then
        -- A replacement MPV window can become visible without receiving a real
        -- mouse event. Start the ordinary OSC idle countdown for the new file.
        state.showtime = mp.get_time()
        request_tick()
    end
end)

-- mouse show/hide bindings
mp.set_key_bindings({
    {'mouse_move',              function(e) process_event('mouse_move', nil) end},
    {'mouse_leave',             mouse_leave},
}, 'showhide', 'force')
mp.set_key_bindings({
    {'mouse_move',              function(e) process_event('mouse_move', nil) end},
    {'mouse_leave',             mouse_leave},
}, 'showhide_wc', 'force')
do_enable_keybindings()

--mouse input bindings
mp.set_key_bindings({
    {"mbtn_left",           function(e) process_event("mbtn_left", "up") end,
                            function(e) process_event("mbtn_left", "down")  end},
    {"shift+mbtn_left",     function(e) process_event("shift+mbtn_left", "up") end,
                            function(e) process_event("shift+mbtn_left", "down")  end},
    {"mbtn_right",          function(e) process_event("mbtn_right", "up") end,
                            function(e) process_event("mbtn_right", "down")  end},
    -- alias to shift_mbtn_left for single-handed mouse use
    {"mbtn_mid",            function(e) process_event("shift+mbtn_left", "up") end,
                            function(e) process_event("shift+mbtn_left", "down")  end},
    {"wheel_up",            function(e) process_event("wheel_up", "press") end},
    {"wheel_down",          function(e) process_event("wheel_down", "press") end},
    {"mbtn_left_dbl",       "ignore"},
    {"shift+mbtn_left_dbl", "ignore"},
    {"mbtn_right_dbl",      "ignore"},
}, "input", "force")
mp.enable_key_bindings('input')

mp.set_key_bindings({
    {"mbtn_left",           function(e) process_event("mbtn_left", "up") end,
                            function(e) process_event("mbtn_left", "down")  end},
    {"shift+mbtn_left",     function(e) process_event("shift+mbtn_left", "up") end,
                            function(e) process_event("shift+mbtn_left", "down")  end},
    {"mbtn_right",          function(e) process_event("mbtn_right", "up") end,
                            function(e) process_event("mbtn_right", "down")  end},
    {"mbtn_mid",            function(e) process_event("shift+mbtn_left", "up") end,
                            function(e) process_event("shift+mbtn_left", "down")  end},
    {"wheel_up",            function(e) process_event("wheel_up", "press") end},
    {"wheel_down",          function(e) process_event("wheel_down", "press") end},
    {"mbtn_left_dbl",       "ignore"},
    {"shift+mbtn_left_dbl", "ignore"},
    {"mbtn_right_dbl",      "ignore"},
}, 'topinput', 'force')
mp.enable_key_bindings('topinput')

mp.set_key_bindings({
    {'mbtn_left',           function(e) process_event('mbtn_left', 'up') end,
                            function(e) process_event('mbtn_left', 'down')  end},
}, 'window-controls', 'force')
mp.enable_key_bindings('window-controls')

function get_hidetimeout()
    if user_opts.visibility == 'always' then
        return -1 -- disable autohide
    end
    return user_opts.hidetimeout
end

function always_on(val)
    if state.enabled then
        if val then
            show_osc()
        else
            hide_osc()
        end
    end
end

-- mode can be auto/always/never/cycle
-- the modes only affect internal variables and not stored on its own.
function visibility_mode(mode, no_osd)
    if mode == "cycle" then
        if not state.enabled then
            mode = "auto"
        elseif user_opts.visibility ~= "always" then
            mode = "always"
        else
            mode = "never"
        end
    end

    if mode == 'auto' then
        always_on(false)
        enable_osc(true)
    elseif mode == 'always' then
        enable_osc(true)
        always_on(true)
    elseif mode == 'never' then
        enable_osc(false)
    else
        msg.warn('Ignoring unknown visibility mode \"' .. mode .. '\"')
        return
    end

	user_opts.visibility = mode
    mp.set_property_native("user-data/osc/visibility", mode)

    if not no_osd and tonumber(mp.get_property('osd-level')) >= 1 then
        mp.osd_message('OSC visibility: ' .. mode)
    end

    -- Reset the input state on a mode change. The input state will be
    -- recalcuated on the next render cycle, except in 'never' mode where it
    -- will just stay disabled.
    mp.disable_key_bindings('input')
    mp.disable_key_bindings('window-controls')
    state.input_enabled = false
    state.topinput_enabled = false
    state.window_controls_enabled = false
    request_tick()
end

function adjust_sub_delay(delta_seconds)
    mp.commandv('add', 'sub-delay', delta_seconds)
    local delay = mp.get_property_number('sub-delay', 0)
    show_message(string.format('Subtitle delay: %+.0f ms', delay * 1000))
end

local function format_duration_text(seconds)
    if not seconds or seconds <= 0 then
        return 'Unknown'
    end
    return mp.format_time(seconds)
end

local function format_track_label(track, fallback)
    if not track then
        return fallback
    end

    local parts = {}
    if track.title and track.title ~= '' then
        parts[#parts + 1] = track.title
    elseif fallback then
        parts[#parts + 1] = fallback
    end
    if track.lang and track.lang ~= '' then
        parts[#parts + 1] = '[' .. track.lang:upper() .. ']'
    end
    if track.codec and track.codec ~= '' then
        parts[#parts + 1] = '(' .. track.codec .. ')'
    end
    return table.concat(parts, ' ')
end

local function find_selected_track(tracks, track_type)
    for _, track in ipairs(tracks or {}) do
        if track.type == track_type and track.selected then
            return track
        end
    end
    return nil
end

local function has_ffmpeg_in_path()
    local path_env = os.getenv('PATH') or ''
    for entry in path_env:gmatch('[^;]+') do
        entry = entry:gsub('^%s+', ''):gsub('%s+$', ''):gsub('"', '')
        if entry ~= '' then
            if utils.file_info(utils.join_path(entry, 'ffmpeg.exe')) or
               utils.file_info(utils.join_path(entry, 'ffmpeg.com')) then
                return true
            end
        end
    end
    return false
end

function show_file_info_panel()
    local path = mp.get_property('path', 'Unknown')
    local title = mp.get_property('media-title', '') or ''
    local filename = mp.get_property('filename', '') or ''
    local duration = format_duration_text(mp.get_property_number('duration', 0))
    local track_list = mp.get_property_native('track-list', {})
    local video = find_selected_track(track_list, 'video')
    local audio = find_selected_track(track_list, 'audio')
    local sub = find_selected_track(track_list, 'sub')
    local chapters = mp.get_property_number('chapters', 0)
    local playlist_pos = mp.get_property_number('playlist-pos', -1)
    local playlist_count = mp.get_property_number('playlist-count', 0)

    local lines = {
        'File info',
        'Title: ' .. (title ~= '' and title or 'Unknown'),
        'File: ' .. (filename ~= '' and filename or 'Unknown'),
        'Path: ' .. path,
        'Duration: ' .. duration,
        string.format('Playlist: %d/%d', playlist_pos + 1, playlist_count),
        'Chapters: ' .. chapters,
    }

    if video then
        local resolution = ''
        if video['demux-w'] and video['demux-h'] then
            resolution = string.format('%dx%d', video['demux-w'], video['demux-h'])
        end
        local video_line = format_track_label(video, 'Video')
        if resolution ~= '' then
            video_line = video_line .. ' ' .. resolution
        end
        lines[#lines + 1] = 'Video: ' .. video_line
    end

    if audio then
        lines[#lines + 1] = 'Audio: ' .. format_track_label(audio, 'Audio')
    end

    if sub then
        lines[#lines + 1] = 'Subtitles: ' .. format_track_label(sub, 'Subtitles')
    end

    show_message(table.concat(lines, '\n'))
end

function show_help_panel()
    show_message(table.concat({
        'Streamee Help',
        'Right click: menu',
        'Mouse wheel: volume',
        'Subtitle delay buttons: -100 / +100',
        'a / l / m: audio, subtitles, mute',
        'SPACE: pause',
        'LEFT / RIGHT: seek',
        'g-m: help, g-r: file info',
    }, '\n'))
end

function open_subtitle_lines()
    if has_ffmpeg_in_path() then
        mp.commandv('keypress', 'g-l')
    else
        show_message('Subtitle lines requires ffmpeg.exe in PATH.')
    end
end


-- KeyboardControl
--

local osc_key_bindings = {}

function osc_kb_control_up()
    visibility_mode('always', true)
    local keyboard_controls = build_keyboard_controls()
    local rows = {}
    local active_row_index = 0
    local active_row_name = nil

    local row_index = -1
    for row_name, row_controls in pairs(keyboard_controls) do
        row_index = row_index + 1
        rows[row_index] = row_name
        for i, control in pairs(row_controls) do
            if control == state.highlight_element then
                active_row_index = row_index
                active_row_name = row_name
            end
        end
    end

    if active_row_index - 1 < 0 then
        return
    end

    local next_row_index = active_row_index - 1

    local new_active_row_name = rows[next_row_index]
    local new_active_row = keyboard_controls[new_active_row_name]

    for i, control in pairs(new_active_row) do
        state.highlight_element = control
        return
    end
end

function osc_kb_control_down()
    visibility_mode('always', true)
    local keyboard_controls = build_keyboard_controls()
    local rows = {}
    local active_row_index = 0
    local active_row_name = nil

    local row_index = -1
    for row_name, row_controls in pairs(keyboard_controls) do
        row_index = row_index + 1
        rows[row_index] = row_name
        for i, control in pairs(row_controls) do
            if control == state.highlight_element then
                active_row_index = row_index
                active_row_name = row_name
            end
        end
    end

    if active_row_index + 1 > #rows then
        return
    end

    local next_row_index = active_row_index + 1

    local new_active_row_name = rows[next_row_index]
    local new_active_row = keyboard_controls[new_active_row_name]

    for i, control in pairs(new_active_row) do
        state.highlight_element = control
        return
    end

end

function osc_kb_control_left()
    visibility_mode('always', true)
    local keyboard_controls = build_keyboard_controls()
    
    local active_control_name = nil
    for row_name, row_controls in pairs(keyboard_controls) do
        local controls = {}
        local controls_index = -1
        for i, control in pairs(row_controls) do
            controls_index = controls_index + 1
            controls[controls_index] = control
            if control == state.highlight_element then
                active_control_index = controls_index
                active_control_name = control
            end
        end

        if active_control_name == 'seekbar' then
            mp.commandv('seek', -5, 'exact', 'keyframes')
            return
        end

        if active_control_name then
            if active_control_index - 1 < 0 then
                return
            end
        
            local next_control_index = active_control_index - 1
            state.highlight_element = controls[next_control_index]
            return
        end
    end

end

function osc_kb_control_right()
    visibility_mode('always', true)
    local keyboard_controls = build_keyboard_controls()
    
    local active_control_name = nil
    for row_name, row_controls in pairs(keyboard_controls) do
        local controls = {}
        local controls_index = -1
        for i, control in pairs(row_controls) do
            controls_index = controls_index + 1
            controls[controls_index] = control
            if control == state.highlight_element then
                active_control_index = controls_index
                active_control_name = control
            end
        end

        if active_control_name == 'seekbar' then
            mp.commandv('seek', 5, 'exact', 'keyframes')
            return
        end

        if active_control_name then
            if active_control_index + 1 > #controls then
                return
            end
        
            local next_control_index = active_control_index + 1
            state.highlight_element = controls[next_control_index]
            return
        end
    end

end

function osc_kb_control_back()
    visibility_mode('auto', true)
end

function osc_kb_control_enter()
    visibility_mode('always', true)
    for n = 1, #elements do
        if elements[n].name == state.highlight_element then
            
            local action = 'enter'
            if element_has_action(elements[n], action) then
                elements[n].eventresponder[action](elements[n])
                return
            end

            local action = 'mbtn_left_up'
            if element_has_action(elements[n], action) then
                elements[n].eventresponder[action](elements[n])
                return
            end
        end
    end

end

function osc_add_key_binding(key, name, fn, flags)
	osc_key_bindings[#osc_key_bindings + 1] = name
	mp.add_forced_key_binding(key, name, fn, flags)
end

-- This is based on code from https://github.com/darsain/uosc
function osc_enable_key_bindings()
	osc_key_bindings = {}
	-- The `mp.set_key_bindings()` method would be easier here, but that
	-- doesn't support 'repeatable' flag, so we are stuck with this monster.
	osc_add_key_binding('up',              'osc-kb-control-prev1',        osc_kb_control_up, 'repeatable')
	osc_add_key_binding('down',            'osc-kb-control-next1',        osc_kb_control_down, 'repeatable')
	osc_add_key_binding('left',            'osc-kb-control-left1',        osc_kb_control_left, 'repeatable')
	osc_add_key_binding('right',           'osc-kb-control-right1',      osc_kb_control_right, 'repeatable')
	osc_add_key_binding('enter',      'osc-kb-control-select-alt3', osc_kb_control_enter, 'repeatable')
	osc_add_key_binding('esc',        'osc-kb-control-close',       osc_kb_control_back, 'repeatable')
end

function osc_disable_key_bindings()
	for _, name in ipairs(osc_key_bindings) do mp.remove_key_binding(name) end
	osc_key_bindings = {}
end



visibility_mode(user_opts.visibility, true)
mp.register_script_message('osc-visibility', visibility_mode)
mp.add_key_binding(nil, 'visibility', function() visibility_mode('cycle') end)
mp.register_script_message('streamee-hdr-state', function(next_state)
    streamee_hdr_state = next_state or 'off'
    request_init()
    request_tick()
end)
mp.register_script_message('streamee-svp-enabled', function(enabled)
    streamee_svp_enabled = (enabled == 'true')
    request_init()
    request_tick()
end)

mp.register_script_message("thumbfast-info", function(json)
    local data = utils.parse_json(json)
    if type(data) ~= "table" or not data.width or not data.height then
        msg.error("thumbfast-info: received json didn't produce a table with thumbnail information")
    else
        thumbfast = data
    end
end)

set_virt_mouse_area(0, 0, 0, 0, 'input')
set_virt_mouse_area(0, 0, 0, 0, 'window-controls')
