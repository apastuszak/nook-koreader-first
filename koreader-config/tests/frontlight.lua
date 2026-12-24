--[[
Offline tests for koreader-config/patches/2-nook-frontlight-widget.lua.

The patch is loaded against stand-ins for KOReader's Device, PowerD and android
module. The PowerD stand-in uses the formulas of KOReader's AndroidPowerD and
BasePowerD (frontend/device/android/powerd.lua and generic/powerd.lua at
7c38cf1/98d22cc). The Nook stand-in models what was measured on a GlowLight 4
(firmware 8.1.6.103, 2026-12-01) under KOReader's Tolino light driver:

  * Android's screen_brightness accepts 0..255 (the driver's range), but the
    LED driver's range is 0..100 and the firmware ignores values above it,
    leaving the light at its last valid level;
  * on wake-up the firmware restores the light from screen_brightness, and a
    value above 100 leaves the light at 0;
  * hold-Home sets front_light_mode to 0 (remembering the level, setting
    screen_brightness to 0) and back to 1 (restoring that level); while it is 0
    the light stays off, and writing 1 turns it on at screen_brightness.

The FrontLightWidget stand-in follows KOReader's (b44e9b7, unchanged in
98d22cc): every pan or tap event calls setFrontLightIntensity, which sets the
light through PowerD:setIntensity. A fake clock drives UIManager:scheduleIn.

The Nook's own warm-light service is modelled from ADB checks on a GlowLight 4
(2026-12-23): its Auto mode changes the LED's colour at its own times and on
wake-up, Manual re-applies its stored value, and KOReader's driver writes the
colour directly.

A fake JNIEnv models the raw JNI calls the patch makes to read and write
front_light_mode and to start the warm-light service; each can be made to throw, and the tests fail on any JNI call
not allowed while an exception is pending.

Usage: luajit koreader-config/tests/frontlight.lua   (from the repo root; `make check` runs it)
--]]

-- luacheck: globals io
local PATCH = os.getenv("FRONTLIGHT_PATCH") or "koreader-config/patches/2-nook-frontlight-widget.lua"
local LED_MAX_FILE = "/sys/class/backlight/lm3630a_led/max_brightness"
local LED_COLOR_FILE = "/sys/class/backlight/lm3630a_led/color"

local nook        -- the simulated device
local logs        -- logger lines
local shown       -- widgets shown through UIManager

local function newNook(o)
    o = o or {}
    return {
        manufacturer = o.manufacturer or "barnesandnoble",
        model = o.model or "bnrv1100",
        android = o.android ~= false,
        frontlight = o.frontlight ~= false,
        setting = o.setting or 91,             -- screen_brightness
        android_min = o.android_min or 0,
        android_max = o.android_max or 255,    -- TolinoRootController.getMaxBrightness
        led_max = o.led_max == nil and 100 or o.led_max,  -- false: no LED node
        led = o.led or math.min(o.setting or 91, 100),
        getter_fails = o.getter_fails,
        writes = {},
        switch_calls = 0,
        mode = o.mode or 1,                    -- front_light_mode
        remembered = nil,                      -- the level hold-Home restores
        -- Warm light: the LED's colour (0..10; 0 warmest) and the Nook's own service.
        warmth_device = o.warmth_device ~= false,
        color = o.color == nil and 1 or o.color,   -- false: no colour node
        ctm_mode = o.ctm_mode or 1,            -- the service's mode: 0 Manual, 1 Auto
        manual = o.manual or 88,               -- its Manual value, 0..100
        auto_value = o.auto_value or 88,       -- what Auto would set now, 0..100
        service_missing = o.service_missing,
        service_calls = {},
        warmth_writes = 0,
        throw_at_load = o.throw_at_load,
    }
end

-- The firmware applies a new screen_brightness to the LED only if it fits.
local function applyLight()
    if nook.mode == 0 then
        nook.led = 0
    elseif nook.setting <= (nook.led_max or 100) then
        nook.led = nook.setting
    end
end

local function writeSetting(value)
    table.insert(nook.writes, value)
    nook.setting = value
    applyLight()
end

local function sleepAndWake()
    nook.led = 0
    if nook.mode == 1 and nook.setting <= (nook.led_max or 100) then nook.led = nook.setting end
end

-- The Nook's warm-light service (com.nook.partner/.service.GlowLightService),
-- as measured over ADB on a GlowLight 4 (2026-12-23): the LED gets value / 10,
-- rounded down; a mode change re-applies that mode's value; Auto's sunrise and
-- sunset steps and every wake-up set the LED from the service's own value.
local function serviceApply()
    if nook.ctm_mode == 0 then nook.color = math.floor(nook.manual / 10)
    elseif nook.ctm_mode == 1 then nook.color = math.floor(nook.auto_value / 10) end
end
local function startNookService(intent)
    if nook.service_missing or not intent.component or intent.component.pkg ~= "com.nook.partner"
            or intent.component.cls ~= "com.nook.partner.service.GlowLightService" then
        return nil
    end
    table.insert(nook.service_calls, { action = intent.action, extras = intent.extras })
    if intent.action == "action_set_ctm_mode" then
        nook.ctm_mode = intent.extras.extra_ctm_mode
        serviceApply()
    elseif intent.action == "action_set_color_temperature" then
        local value = intent.extras.extra_color_temperature
        if nook.ctm_mode == 0 then nook.manual = value else nook.auto_value = value end
        nook.color = math.floor(value / 10)
    else
        error("unexpected service action " .. tostring(intent.action))
    end
    return { kind = "component" }
end
local function autoStep(value)          -- Auto's sunrise or sunset alarm
    nook.auto_value = value
    if nook.ctm_mode == 1 then serviceApply() end
end
local function wakeReapply() serviceApply() end

local function holdHome()
    if nook.mode == 1 then
        nook.remembered, nook.mode, nook.setting = nook.setting, 0, 0
    else
        nook.mode, nook.setting = 1, nook.remembered or nook.setting
    end
    applyLight()
end

-- Fake JNIEnv for Settings.System.getInt/putInt("front_light_mode").
local SAFE_WHILE_PENDING = { ExceptionCheck = true, ExceptionClear = true, DeleteLocalRef = true }
local throw_at, pending, violations
local function enter(fn)
    if pending and not SAFE_WHILE_PENDING[fn] then table.insert(violations, fn) end
    if throw_at == fn then
        pending = true
        return true
    end
    return false
end
local env = {}
env[0] = {
    ExceptionCheck = function() enter("ExceptionCheck") return pending and 1 or 0 end,
    ExceptionClear = function() enter("ExceptionClear") pending = nil end,
    DeleteLocalRef = function() enter("DeleteLocalRef") end,
    GetObjectClass = function() if enter("GetObjectClass") then return nil end return { name = "context" } end,
    GetMethodID = function(_, cls, name, sig)
        if enter("GetMethodID") then return nil end
        local known = {
            getContentResolver = "()Landroid/content/ContentResolver;",
            setComponent = "(Landroid/content/ComponentName;)Landroid/content/Intent;",
            putExtra = "(Ljava/lang/String;I)Landroid/content/Intent;",
            startService = "(Landroid/content/Intent;)Landroid/content/ComponentName;",
        }
        if name == "<init>" then
            assert(cls.name == "android/content/Intent" and sig == "(Ljava/lang/String;)V"
                or cls.name == "android/content/ComponentName" and sig == "(Ljava/lang/String;Ljava/lang/String;)V",
                "constructor " .. tostring(cls.name) .. sig)
        else
            assert(known[name] == sig, "method " .. name .. sig)
        end
        return { name = name }
    end,
    CallObjectMethod = function(_, obj, mid, a, b)
        if enter("CallObjectMethod") then return nil end
        if mid.name == "getContentResolver" then return { name = "resolver" } end
        if mid.name == "setComponent" then obj.component = a return obj end
        if mid.name == "putExtra" then
            assert(type(b) == "cdata", "putExtra value must be cast to an int")
            obj.extras[a.str] = tonumber(b)
            return obj
        end
        if mid.name == "startService" then return startNookService(a) end
        error("CallObjectMethod " .. tostring(mid.name))
    end,
    FindClass = function(_, name)
        if enter("FindClass") then return nil end
        assert(name == "android/provider/Settings$System" or name == "android/content/Intent"
            or name == "android/content/ComponentName", "class " .. name)
        return { name = name }
    end,
    NewObject = function(_, cls, _, a, b)
        if enter("NewObject") then return nil end
        if cls.name == "android/content/Intent" then return { action = a.str, extras = {} } end
        return { pkg = a.str, cls = b.str }
    end,
    NewStringUTF = function(_, text)
        if enter("NewStringUTF") then return nil end
        return { str = text }
    end,
    GetStaticMethodID = function(_, _, name)
        if enter("GetStaticMethodID:" .. name) then return nil end
        return { name = name }
    end,
    CallStaticIntMethod = function(_, _, mid, resolver, key, default)
        if enter("CallStaticIntMethod") then return 0 end
        assert(mid.name == "getInt" and resolver.name == "resolver" and key.str == "front_light_mode", "getInt args")
        assert(tonumber(default) == 1, "default")
        return nook.mode
    end,
    CallStaticBooleanMethod = function(_, _, mid, _, key, value)
        if enter("CallStaticBooleanMethod") then return 0 end
        assert(mid.name == "putInt" and key.str == "front_light_mode", "putInt args")
        nook.mode = tonumber(value)
        applyLight()
        return 1
    end,
}
local jni = { env = env }
function jni:context(_, fn)                     -- KOReader's JNI:context: no exception handling
    local results = { fn(self) }
    return unpack(results)
end

local android = {}
local function buildAndroid()
    for k in pairs(android) do android[k] = nil end
    android.prop = { manufacturer = nook.manufacturer, model = nook.model }
    android.jni = jni
    android.app = { activity = { vm = "vm", clazz = { kind = "context" } } }
    android.getScreenMinBrightness = function()
        if nook.getter_fails then error("JNI failure") end
        return nook.android_min
    end
    android.getScreenMaxBrightness = function() return nook.android_max end
    android.isWarmthDevice = function() return nook.warmth_device end
    -- TolinoRootController writes the LED's colour directly (KOReader 10 = raw 0).
    android.setScreenWarmth = function(w)
        nook.warmth_writes = nook.warmth_writes + 1
        nook.color = 10 - w
    end
    android.getScreenBrightness = function() return nook.setting end
    android.setScreenBrightness = function(v)
        assert(v == math.floor(v), "non-integer brightness " .. tostring(v))
        assert(v >= 0 and v <= nook.android_max, "TolinoRootController rejects " .. v)
        writeSetting(v)
    end
    -- TolinoRootController.enableFrontlightSwitch: nudges the setting and
    -- back, then (the file it reads is missing on the Nook) tries `su`.
    android.enableFrontlightSwitch = function()
        nook.switch_calls = nook.switch_calls + 1
        -- The 4 Plus has NookGL4plusController, whose routine does nothing.
        if nook.model:lower() == "bnrv1300" then return true end
        local start = nook.setting
        local nudge = start > 127 and start - 3 or start + 3
        writeSetting(nudge)
        writeSetting(start)
        return true
    end
end

-- KOReader's AndroidPowerD + BasePowerD, reduced to the frontlight parts.
local function newPowerD()
    local p = { fl_min = 0, fl_max = 100, is_fl_on = false }
    function p:frontlightIntensityHW()
        return math.floor(android.getScreenBrightness() / self.bright_diff * self.fl_max)
    end
    function p:_decideFrontlightState() self.is_fl_on = self.fl_intensity > self.fl_min end
    function p:updateResumeFrontlightState() self.fl_was_on = self.is_fl_on end
    function p:setIntensityHW(intensity)
        android.enableFrontlightSwitch()
        self.fl_intensity = intensity
        android.setScreenBrightness(math.floor(intensity * self.bright_diff / self.fl_max))
        self:_decideFrontlightState()
    end
    -- BasePowerD:setIntensity, reduced: skips an unchanged level, writes, broadcasts.
    p.state_changes = 0
    function p:frontlightIntensity() return self.fl_intensity end
    function p:setIntensity(intensity)
        if intensity == self:frontlightIntensity() then return false end
        self.fl_intensity = intensity
        self:setIntensityHW(intensity)
        self.state_changes = self.state_changes + 1
        return true
    end
    function p:turnOffFrontlightHW() android.setScreenBrightness(self.fl_min) end
    function p:turnOnFrontlightHW()
        android.enableFrontlightSwitch()
        android.setScreenBrightness(math.floor(self.fl_intensity * self.bright_diff / self.fl_max))
    end
    -- AndroidPowerD:init (the 7c38cf1 formula), then BasePowerD:new's reading.
    local min_bright = android.getScreenMinBrightness()
    p.bright_diff = android.getScreenMaxBrightness() - min_bright
    if min_bright ~= p.fl_min then
        p.fl_min = math.ceil(min_bright * p.fl_max / p.bright_diff)
    end
    p.fl_intensity = p:frontlightIntensityHW()
    p:_decideFrontlightState()
    p:updateResumeFrontlightState()
    return p
end

local Device = {}
local real_open = io.open

-- Fake clock (KOReader's ui/time uses microsecond fts numbers) and scheduler.
local clock, tasks = 0, {}
local fake_time = {
    now = function() return clock end,
    s = function(sec) return math.floor(sec * 1e6) end,
    to_s = function(fts) return fts / 1e6 end,
}
local function advance(sec)
    local target = clock + fake_time.s(sec)
    while true do
        table.sort(tasks, function(a, b) return a.at < b.at end)
        local task = tasks[1]
        if not task or task.at > target then break end
        table.remove(tasks, 1)
        clock = task.at
        task.fn(unpack(task.args))
    end
    clock = target
end

-- KOReader's FrontLightWidget, reduced to the brightness path.
local function newFrontLightWidgetClass()
    local W = {}
    W.__index = W
    function W:new(t)
        t = t or {}
        setmetatable(t, W)
        t.kind = "FrontLightWidget"
        t.powerd = Device.powerd
        t.fl = { min = 0, max = 100, cur = Device.powerd and Device.powerd.fl_intensity or 0 }
        t.refreshes = 0
        t.shown = true
        return t
    end
    function W:setFrontLightIntensity(intensity)
        self.fl.cur = intensity
        if self.fl.cur == self.fl.min then
            self.powerd:toggleFrontlight()
        else
            self.powerd:setIntensity(self.fl.cur)
        end
        self.fl.cur = self.powerd:frontlightIntensity()
    end
    function W:refreshBrightnessWidgets() self.refreshes = self.refreshes + 1 end
    -- onTapProgress, with the position already turned into a level.
    function W:onTapProgress(level)
        self:setFrontLightIntensity(level)
        self:refreshBrightnessWidgets()
        return true
    end
    W.onPanProgress = W.onTapProgress
    return W
end
local FLW

local function load(o)
    nook = newNook(o)
    logs, shown = {}, {}
    buildAndroid()
    for k in pairs(Device) do Device[k] = nil end
    Device.isAndroid = function() return nook.android end
    Device.hasFrontlight = function() return nook.frontlight end
    local getter_fails = nook.getter_fails
    nook.getter_fails = false        -- KOReader's own init succeeded
    Device.powerd = nook.android and newPowerD() or nil
    nook.getter_fails = getter_fails
    nook.writes = {}
    nook.switch_calls = 0
    throw_at, pending, violations = nook.throw_at_load, nil, {}

    package.loaded["device"] = Device
    package.loaded["android"] = nook.android and android or nil
    package.preload["android"] = function() error("module 'android' not found") end
    clock, tasks = 0, {}
    package.loaded["ui/uimanager"] = {
        nextTick = function(_, fn) fn() end,
        show = function(_, w) table.insert(shown, w) end,
        scheduleIn = function(_, sec, fn, ...)
            table.insert(tasks, { at = clock + fake_time.s(sec), fn = fn, args = { ... } })
        end,
        unschedule = function(_, fn)
            for i = #tasks, 1, -1 do if tasks[i].fn == fn then table.remove(tasks, i) end end
        end,
        isWidgetShown = function(_, w) return w.shown end,
    }
    package.loaded["ui/time"] = fake_time
    FLW = newFrontLightWidgetClass()
    package.loaded["ui/widget/frontlightwidget"] = FLW
    local function log(level) return function(...) table.insert(logs, level .. " " .. table.concat({ ... }, " ")) end end
    package.loaded["logger"] = { info = log("info"), warn = log("warn"), dbg = log("dbg") }

    io.open = function(path, mode)
        if path == LED_MAX_FILE then
            if not nook.led_max then return nil, "No such file or directory" end
            local value = nook.led_max
            return { read = function() return value end, close = function() end }
        end
        if path == LED_COLOR_FILE then
            if not nook.color then return nil, "No such file or directory" end
            local value = nook.color
            return { read = function() return value end, close = function() end }
        end
        return real_open(path, mode)
    end
    local ok, err = pcall(dofile, PATCH)
    throw_at = nil
    assert(ok, "patch raised: " .. tostring(err))
    return Device.powerd
end

local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("PASS " .. name)
    else
        failed = failed + 1
        print("FAIL " .. name .. ": " .. tostring(err))
    end
end
local function eq(actual, expected, what)
    if actual ~= expected then
        error(string.format("%s: expected %s, got %s", what, tostring(expected), tostring(actual)), 2)
    end
end
local function dialogReplaced()
    Device:showLightDialog()
    eq(shown[#shown] and shown[#shown].kind, "FrontLightWidget", "light dialog")
end
local function anyLog(pattern)
    for _, line in ipairs(logs) do if line:find(pattern) then return true end end
    return false
end

test("the stand-in reproduces the bug without the range fix", function()
    nook = newNook{ setting = 50 }
    buildAndroid()
    local p = newPowerD()
    eq(p.bright_diff, 255, "stock range")
    p:setIntensityHW(100)              -- slider at the top
    eq(nook.setting, 255, "setting written")
    eq(nook.led, 50, "LED ignores the value")
    sleepAndWake()
    eq(nook.led, 0, "light after wake-up")
end)

test("GlowLight 4: range set to the LED's, slider top reaches full", function()
    local p = load{ setting = 91 }
    eq(p.bright_diff, 100, "bright_diff")
    eq(#nook.writes, 0, "no write needed for 91")
    eq(p.fl_intensity, 91, "intensity read with the new range")
    p:setIntensityHW(100)
    eq(nook.setting, 100, "setting at the top")
    eq(nook.led, 100, "LED at the top")
    p:setIntensityHW(40)
    eq(nook.led, 40, "LED follows the slider")
    dialogReplaced()
end)

test("GlowLight 4: one write per slider step, no switch routine", function()
    local p = load{ setting = 40 }
    for level = 41, 60 do p:setIntensityHW(level) end
    eq(nook.switch_calls, 0, "switch routine calls")
    eq(#nook.writes, 20, "writes for 20 steps")
    eq(nook.led, 60, "LED")
    p:turnOffFrontlightHW()
    p:turnOnFrontlightHW()
    eq(nook.switch_calls, 0, "switch routine calls after off/on")
    eq(nook.led, 60, "LED after off/on")
end)

test("GlowLight 4 Plus keeps KOReader's switch routine", function()
    local p = load{ model = "bnrv1300", setting = 40 }
    p:setIntensityHW(50)
    eq(nook.switch_calls, 1, "switch routine calls")
end)

test("GlowLight 4: raising the light after hold-Home turned it off", function()
    local p = load{ setting = 51 }
    holdHome()
    eq(nook.mode, 0, "switch off")
    eq(nook.led, 0, "light off")
    p:setIntensityHW(99)
    eq(nook.mode, 1, "switch back on")
    eq(nook.led, 99, "light at KOReader's level")
    assert(anyLog("turned the Nook's light switch back on"), "logged")
    holdHome()                                  -- off again...
    eq(nook.led, 0, "off again")
    holdHome()                                  -- ...and on: KOReader's level, not the old one
    eq(nook.led, 99, "hold-Home restores KOReader's level")
    eq(#violations, 0, "JNI calls while an exception was pending")
end)

test("GlowLight 4: KOReader's own off leaves the Nook's switch alone", function()
    local p = load{ setting = 60 }
    local reads = 0
    local get = env[0].CallStaticIntMethod
    env[0].CallStaticIntMethod = function(...) reads = reads + 1 return get(...) end
    p:turnOffFrontlightHW()
    env[0].CallStaticIntMethod = get
    eq(reads, 0, "light switch reads for off")
    eq(nook.mode, 1, "switch")
    eq(nook.led, 0, "light off")
    p:turnOnFrontlightHW()
    eq(nook.led, 60, "light back on")
end)

test("GlowLight 4: light switch already on is only read", function()
    local p = load{ setting = 40 }
    local puts = 0
    local put = env[0].CallStaticBooleanMethod
    env[0].CallStaticBooleanMethod = function(...) puts = puts + 1 return put(...) end
    p:setIntensityHW(50)
    env[0].CallStaticBooleanMethod = put
    eq(puts, 0, "putInt calls")
    eq(nook.led, 50, "LED")
end)

for _, step in ipairs{ "GetObjectClass", "GetMethodID", "CallObjectMethod", "FindClass", "NewStringUTF",
        "GetStaticMethodID:getInt", "CallStaticIntMethod", "GetStaticMethodID:putInt", "CallStaticBooleanMethod" } do
    test("JNI failure at " .. step .. " is cleared and logged once", function()
        local p = load{ setting = 51 }
        holdHome()
        throw_at = step
        p:setIntensityHW(70)
        p:setIntensityHW(80)
        eq(pending, nil, "exception left pending")
        eq(#violations, 0, "JNI calls while an exception was pending: " .. table.concat(violations, ","))
        eq(nook.setting, 80, "brightness still written")
        local warnings = 0
        for _, line in ipairs(logs) do if line:find("could not check the Nook's light switch") then warnings = warnings + 1 end end
        eq(warnings, 1, "warnings")
        throw_at = nil
        p:setIntensityHW(90)
        eq(nook.mode, 1, "switch on once JNI works")
        eq(nook.led, 90, "LED")
    end)
end

test("GlowLight 4 Plus: raising the light after hold-Home turned it off", function()
    local p = load{ model = "bnrv1300", android_max = 100, setting = 70 }
    eq(p.bright_diff, 100, "its own driver's range")
    holdHome()
    p:setIntensityHW(89)
    eq(nook.mode, 1, "switch back on")
    eq(nook.led, 89, "light at KOReader's level")
    holdHome()
    holdHome()
    eq(nook.led, 89, "hold-Home restores KOReader's level")
    eq(#violations, 0, "JNI calls while an exception was pending")
end)

test("other Android readers: brightness calls are not wrapped", function()
    load{ manufacturer = "rakuten", model = "bnrv1100" }
    local calls = 0
    local get = env[0].CallStaticIntMethod
    env[0].CallStaticIntMethod = function(...) calls = calls + 1 return get(...) end
    Device.powerd:setIntensityHW(50)
    env[0].CallStaticIntMethod = get
    eq(calls, 0, "light switch reads")
end)

-- A drag: one pan event every 10 ms, one level apart.
local function drag(widget, from, to)
    local step = from <= to and 1 or -1
    for level = from, to, step do
        widget:onPanProgress(level)
        advance(0.01)
    end
end

for _, model in ipairs{ "bnrv1100", "bnrv1300" } do
    test(model .. ": dragging writes at most every 0.15 s and ends where the finger stopped", function()
        local p = load{ model = model, android_max = model == "bnrv1300" and 100 or nil, setting = 40 }
        local w = FLW:new{}
        drag(w, 41, 100)                       -- 60 events over 0.6 s
        eq(w.fl.cur, 100, "bar follows the finger")
        assert(#nook.writes <= 6, "writes during the drag: " .. #nook.writes)
        advance(0.2)
        eq(nook.setting, 100, "last position applied")
        eq(nook.led, 100, "LED")
        eq(p.fl_intensity, 100, "PowerD")
        assert(p.state_changes <= 6, "broadcasts: " .. p.state_changes)
        local writes = #nook.writes
        advance(1)
        eq(#nook.writes, writes, "nothing more after the drag")
    end)
end

test("mid-drag, the bar shows the finger's level before the light catches up", function()
    load{ setting = 40 }
    local w = FLW:new{}
    w:onPanProgress(50)                        -- written at once
    advance(0.05)
    w:onPanProgress(70)                        -- within 0.15 s: pending
    eq(w.fl.cur, 70, "bar")
    eq(nook.setting, 50, "light not yet")
    advance(0.15)
    eq(nook.setting, 70, "light caught up")
end)

test("taps and buttons stay immediate", function()
    load{ setting = 40 }
    local w = FLW:new{}
    w:onTapProgress(50)
    w:onTapProgress(55)
    w:setFrontLightIntensity(60)               -- the + button path
    eq(#nook.writes, 3, "writes")
    eq(nook.led, 60, "LED")
end)

test("a tap after a drag wins over the drag's pending position", function()
    load{ setting = 40 }
    local w = FLW:new{}
    drag(w, 41, 60)
    w:onTapProgress(20)
    advance(0.5)
    eq(nook.setting, 20, "the tap's level")
end)

test("closing the dialog mid-drag still applies the last position, without a redraw", function()
    load{ setting = 40 }
    local w = FLW:new{}
    drag(w, 41, 60)
    local refreshes = w.refreshes
    w.shown = false
    advance(0.5)
    eq(nook.setting, 60, "last position applied")
    eq(w.refreshes, refreshes, "no redraw of a closed dialog")
end)

test("other Android readers: the slider is not throttled", function()
    load{ manufacturer = "rakuten", model = "bnrv1100", setting = 40 }
    local w = FLW:new{}
    drag(w, 41, 60)
    eq(Device.powerd.state_changes, 20, "one brightness change per event")
end)

test("GlowLight 4: light survives sleep at the top of the slider", function()
    local p = load{ setting = 20 }
    p:setIntensityHW(100)
    sleepAndWake()
    eq(nook.led, 100, "light after wake-up")
end)

test("GlowLight 4: a leftover value above 100 is lowered once", function()
    local p = load{ setting = 255, led = 3 }
    eq(nook.writes[1], 100, "lowered to the maximum")
    eq(#nook.writes, 1, "one write")
    eq(nook.led, 100, "LED applied")
    eq(p.fl_intensity, 100, "intensity")
    eq(p.is_fl_on, true, "light counted as on")
    eq(p.fl_was_on, true, "resume state refreshed")
    sleepAndWake()
    eq(nook.led, 100, "light after wake-up")
    assert(anyLog("lowered screen_brightness from 255 to 100"), "logged")
end)

test("GlowLight 4: off stays off and turns back on at its level", function()
    local p = load{ setting = 0, led = 0 }
    eq(p.is_fl_on, false, "off")
    eq(#nook.writes, 0, "nothing written")
    p:setIntensityHW(70)
    p:turnOffFrontlightHW()
    eq(nook.led, 0, "off")
    p:turnOnFrontlightHW()
    eq(nook.led, 70, "back on at its level")
end)

test("GlowLight 4e (bnrv1000) and upper-case properties are handled", function()
    local p = load{ model = "BNRV1000", manufacturer = "BarnesAndNoble" }
    eq(p.bright_diff, 100, "bright_diff")
end)

test("GlowLight 4 Plus is left alone", function()
    local p = load{ model = "bnrv1300", setting = 127 }
    eq(p.bright_diff, 255, "bright_diff")
    eq(#nook.writes, 0, "nothing written")
    dialogReplaced()
end)

test("other Android readers are left alone", function()
    local p = load{ manufacturer = "rakuten", model = "bnrv1100", setting = 200 }
    eq(p.bright_diff, 255, "bright_diff")
    eq(#nook.writes, 0, "nothing written")
end)

test("nothing to correct when Android's range already matches", function()
    local p = load{ android_max = 100, setting = 80 }
    eq(p.bright_diff, 100, "bright_diff")
    eq(#nook.writes, 0, "nothing written")
    eq(p.fl_intensity, 80, "intensity untouched")
    assert(not anyLog("range set to"), "range left as KOReader set it")
end)

test("missing LED node: left alone with a warning", function()
    local p = load{ led_max = false, setting = 127 }
    eq(p.bright_diff, 255, "bright_diff")
    eq(#nook.writes, 0, "nothing written")
    assert(anyLog("^warn .*no LED brightness range"), "warned")
    dialogReplaced()
end)

test("a failing Android call does not break the patch", function()
    local p = load{ getter_fails = true, setting = 127 }
    eq(p.bright_diff, 255, "bright_diff unchanged")
    eq(#nook.writes, 0, "nothing written")
    assert(anyLog("^warn .*could not correct"), "warned")
    dialogReplaced()
end)

test("non-zero Android minimum scales fl_min like AndroidPowerD:init", function()
    local p = load{ android_min = 5, setting = 50 }
    eq(p.bright_diff, 95, "bright_diff")
    eq(p.fl_min, math.ceil(5 * 100 / 95), "fl_min")
end)

test("no frontlight: left alone", function()
    local p = load{ frontlight = false, setting = 127 }
    eq(p.bright_diff, 255, "bright_diff")
    eq(#nook.writes, 0, "nothing written")
end)

test("not Android: the patch does nothing", function()
    load{ android = false }
    eq(Device.showLightDialog, nil, "dialog not replaced")
end)

-- Warm light (GlowLight 4 and 4e).
local function actions()
    local list = {}
    for _, call in ipairs(nook.service_calls) do table.insert(list, call.action) end
    return table.concat(list, ",")
end

test("the stand-in reproduces the warmth bug without the fix", function()
    load{ model = "bnrv1300", color = 1 }          -- 4 Plus: not taken over
    eq(#nook.service_calls, 0, "service calls")
    autoStep(100)                                  -- Auto's sunrise step
    eq(nook.color, 10, "Auto turned the warm light off")
end)

test("GlowLight 4: the Nook's warm light is set to Manual at KOReader's warmth", function()
    load{ color = 3, manual = 88 }
    eq(actions(), "action_set_ctm_mode,action_set_color_temperature", "Manual first, then the value")
    eq(nook.service_calls[1].extras.extra_ctm_mode, 0, "Manual")
    eq(nook.ctm_mode, 0, "mode")
    eq(nook.manual, 30, "the Nook's manual value")
    eq(nook.color, 3, "LED at KOReader's warmth")
    assert(anyLog("^info .*set to Manual and follows KOReader"), "logged")
end)

test("GlowLight 4: Auto's steps and wake-up no longer change the warmth", function()
    load{ color = 1 }
    autoStep(100)
    eq(nook.color, 1, "sunrise step ignored in Manual")
    wakeReapply()
    eq(nook.color, 1, "wake-up re-applies KOReader's warmth")
end)

test("GlowLight 4: a warmth change reaches the Nook a second later", function()
    load{ color = 1 }
    local calls = #nook.service_calls
    android.setScreenWarmth(4)
    eq(nook.color, 6, "KOReader's driver wrote the LED")
    eq(#nook.service_calls, calls, "not yet")
    advance(1)
    eq(#nook.service_calls, calls + 1, "sent once")
    eq(nook.manual, 60, "the Nook's manual value")
    wakeReapply()
    eq(nook.color, 6, "wake-up keeps KOReader's warmth")
end)

test("GlowLight 4: a warmth drag is sent once, with the last value", function()
    load{ color = 1 }
    local calls = #nook.service_calls
    for w = 9, 2, -1 do
        android.setScreenWarmth(w)
        advance(0.1)
    end
    advance(1)
    eq(#nook.service_calls, calls + 1, "one service call")
    eq(nook.manual, 80, "last value")
    eq(nook.warmth_writes, 8, "every step still reached the LED")
end)

test("GlowLight 4: no warm-light service: warned once, warmth left alone", function()
    load{ service_missing = true, color = 2 }
    eq(nook.ctm_mode, 1, "mode unchanged")
    assert(anyLog("^warn .*switch the Nook's warm light to Manual: the Nook's warm%-light service was not found"),
        "warned")
    android.setScreenWarmth(5)
    advance(2)
    eq(#tasks, 0, "nothing scheduled")
    eq(nook.color, 5, "KOReader's warmth still works")
end)

test("GlowLight 4: no LED colour node: warned, nothing sent", function()
    load{ color = false }
    eq(#nook.service_calls, 0, "service calls")
    assert(anyLog("^warn .*no LED colour"), "warned")
    dialogReplaced()
end)

test("GlowLight 4 without warmth in KOReader: the Nook's warm light is left alone", function()
    load{ warmth_device = false }
    eq(#nook.service_calls, 0, "service calls")
    eq(nook.ctm_mode, 1, "mode")
end)

test("GlowLight 4e is taken over too", function()
    load{ model = "BNRV1000", color = 4 }
    eq(nook.ctm_mode, 0, "mode")
    eq(nook.manual, 40, "manual value")
end)

test("other Android readers: the warm light is left alone", function()
    load{ manufacturer = "rakuten", model = "bnrv1100" }
    eq(#nook.service_calls, 0, "service calls")
end)

for _, step in ipairs{ "FindClass", "GetMethodID", "NewStringUTF", "NewObject", "CallObjectMethod",
        "GetObjectClass" } do
    test("warm light: JNI failure at " .. step .. " is cleared and logged", function()
        load{ throw_at_load = step, color = 2 }
        eq(pending, nil, "exception left pending")
        eq(#violations, 0, "JNI calls while an exception was pending: " .. table.concat(violations, ","))
        eq(nook.ctm_mode, 1, "mode unchanged")
        assert(anyLog("^warn .*could not switch the Nook's warm light to Manual"), "warned")
        android.setScreenWarmth(5)
        eq(#tasks, 0, "warmth not followed")
        dialogReplaced()
    end)
end

print(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
