-- Use KOReader's own FrontLightWidget (the Kindle/Kobo-style sliders)
-- instead of the native Android light dialog on Android devices.
-- Requires WRITE_SETTINGS to be granted to org.koreader.launcher on the Nook GlowLight 4 and 4 Plus:
--   adb shell appops set org.koreader.launcher WRITE_SETTINGS allow
--
-- On the Nook GlowLight 4, 4e and 4 Plus it also fixes how KOReader drives the
-- light (see the notes below): the brightness range and a slow per-step routine
-- (GlowLight 4 and 4e only), the Nook's own automatic warm light changing the
-- warmth behind KOReader's back (GlowLight 4 and 4e only), the Nook's hold-Home
-- light switch, and too many writes while dragging the brightness slider.
--
-- SPDX-License-Identifier: AGPL-3.0-or-later

local Device = require("device")

if not Device:isAndroid() then
    return
end

local UIManager = require("ui/uimanager")
local logger = require("logger")

function Device:showLightDialog()
    -- Delay to the next tick, like the stock implementation does, so the
    -- event loop can drain the input queue first.
    UIManager:nextTick(function()
        local FrontLightWidget = require("ui/widget/frontlightwidget")
        UIManager:show(FrontLightWidget:new{})
    end)
end

logger.info("nook-frontlight-widget: Device:showLightDialog replaced with FrontLightWidget")

--[[
GlowLight 4 / 4e brightness range.

KOReader's Android launcher drives these Nooks with its Tolino light driver,
which uses Android's screen_brightness on a 0..255 scale. On these Nooks the
setting (and the LED driver, lm3630a_led) only goes to 100: the firmware
ignores any value above 100, so the top 60% of KOReader's slider did nothing.
Worse, on wake-up the firmware restores the light from screen_brightness, and a
value above 100 leaves the light off. (Measured on a GlowLight 4, firmware
8.1.6.103, KOReader nightlies 217 to 362, 2026-12-01.)

So on these models only, and only while Android's range is wider than the LED
driver's, KOReader's PowerD is given the driver's range. KOReader then never
writes a value above 100. A value above 100 left over from before is lowered
to the maximum once. Runs at the "late" patch stage, after PowerD exists, so it
refreshes PowerD's reading of the light afterwards.

Under the same conditions it also turns off the Tolino driver's "frontlight
switch" routine (android.enableFrontlightSwitch), which AndroidPowerD runs
before every brightness change. On these Nooks it can never succeed: it nudges
screen_brightness and back, reads a file the Nook does not have (logging a stack
trace), then tries `su` to press a Tolino light key. That cost every slider
step three brightness writes and a failed process start, and the slider lagged
behind the finger. The Nook's own light switch is the hold-Home toggle, which
the routine cannot touch.

That toggle is the Settings.System value front_light_mode: hold-Home sets it to
0 (light off) and back to 1, and while it is 0 the firmware keeps the light off
whatever screen_brightness says. So raising the light in KOReader after
hold-Home had turned it off did nothing, and the next hold-Home brought back
the firmware's remembered level instead of KOReader's. This also happens on the
GlowLight 4 Plus, whose own KOReader driver does not handle the switch either.
So on all three models, whenever KOReader sets a level above 0 and
front_light_mode is 0, it is set back to 1 (checked over ADB on 2026-12-01: 1
turns the light on at the current screen_brightness). KOReader's own "off"
writes 0 and leaves the switch alone.

Dragging the brightness slider: KOReader's FrontLightWidget sets the light on
every pan event (it only slows down redrawing). Each change writes
screen_brightness, which wakes several Nook services, broadcasts
FrontlightStateChanged to all of KOReader's widgets and reads the level back,
about 30 ms per level on a GlowLight 4 Plus; a drag across the bar sent dozens
in a row and the light and the bar lagged behind the finger. On the three
models, while panning, the light is set at most every PAN_WRITE_INTERVAL_S,
and the last position is always applied. Taps and buttons stay immediate.

GlowLight 4 / 4e warmth. The Nook's own warm-light service
(com.nook.partner/.service.GlowLightService) also sets the LED's colour, and
KOReader's Tolino driver writes the LED directly behind its back. In the Nook's
"Auto" mode the service changes the colour at its own sunrise and sunset times
(04:11 and 14:13 on a GlowLight 4 in December), and, because those alarms
cannot wake the Nook, at the first moment the Nook is awake afterwards: the warm
light could turn off in the middle of a page while KOReader still showed its own
warmth. In every mode the service also re-applies its own value on wake-up.
So, while KOReader manages the warmth, the patch switches the Nook's warm light
to Manual at start-up (the service's action_set_ctm_mode, extra_ctm_mode 0) and
then keeps the Nook's manual value equal to KOReader's: about a second after
KOReader's last warmth change it reads the LED's colour (0..10) and sends it to
the service as action_set_color_temperature (0..100; the LED gets value / 10,
rounded down). Both actions were checked over ADB on a GlowLight 4 on
2026-12-23. The service is exported without a permission. The Nook's own
screens then show Manual; switching them back to Auto lasts until KOReader
next starts.
--]]

local ffi = require("ffi")

local GL4_MODELS = { bnrv1000 = true, bnrv1100 = true }               -- GlowLight 4e, 4
local NOOK_MODELS = { bnrv1000 = true, bnrv1100 = true, bnrv1300 = true } -- and 4 Plus
local PAN_WRITE_INTERVAL_S = 0.15
local LED_MAX_FILE = "/sys/class/backlight/lm3630a_led/max_brightness"
local LED_COLOR_FILE = "/sys/class/backlight/lm3630a_led/color"
local WARMTH_SYNC_DELAY_S = 1
local NOOK_LIGHT_PACKAGE = "com.nook.partner"
local NOOK_LIGHT_SERVICE = "com.nook.partner.service.GlowLightService"

local function readNumber(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local value = file:read("*number")
    file:close()
    return value
end

-- Raw JNI with a check after every call that can throw, like
-- launcher/patch/2-koreader-home.lua and the Nook Wi-Fi plugin: KOReader's
-- jni:call*Method helpers do not check for Java exceptions.
local function takeException(env)
    if env[0].ExceptionCheck(env) == 0 then return false end
    env[0].ExceptionClear(env)
    return true
end

local function checked(env, value)
    if takeException(env) then error("Java exception", 0) end
    return value
end

-- Reads front_light_mode and sets it to 1 if it is 0. Returns true if it was
-- switched on, false if it already was; raises on any failure (caught below).
local function switchLightOn(env, context)
    local cls = checked(env, env[0].GetObjectClass(env, context))
    local mid = checked(env, env[0].GetMethodID(env, cls, "getContentResolver",
        "()Landroid/content/ContentResolver;"))
    env[0].DeleteLocalRef(env, cls)
    local resolver = checked(env, env[0].CallObjectMethod(env, context, mid))
    local system = checked(env, env[0].FindClass(env, "android/provider/Settings$System"))
    local key = checked(env, env[0].NewStringUTF(env, "front_light_mode"))
    local get = checked(env, env[0].GetStaticMethodID(env, system, "getInt",
        "(Landroid/content/ContentResolver;Ljava/lang/String;I)I"))
    local mode = checked(env, env[0].CallStaticIntMethod(env, system, get, resolver, key, ffi.cast("int32_t", 1)))
    local switched = false
    if mode == 0 then
        local put = checked(env, env[0].GetStaticMethodID(env, system, "putInt",
            "(Landroid/content/ContentResolver;Ljava/lang/String;I)Z"))
        checked(env, env[0].CallStaticBooleanMethod(env, system, put, resolver, key, ffi.cast("int32_t", 1)))
        switched = true
    end
    env[0].DeleteLocalRef(env, key)
    env[0].DeleteLocalRef(env, system)
    env[0].DeleteLocalRef(env, resolver)
    return switched
end

-- Runs fn(env, context) in a JNI context. Returns its result, or nil and an
-- error text; never raises, and never leaves an exception pending.
local function withJni(android, fn)
    local ok, result, err = pcall(function()
        return android.jni:context(android.app.activity.vm, function(jni)
            local call_ok, value = pcall(fn, jni.env, android.app.activity.clazz)
            if call_ok then return value end
            takeException(jni.env)
            return nil, value
        end)
    end)
    if not ok then return nil, result end
    return result, err
end

-- The android module and the lower-case model, if this is one of the Nooks.
local function nookAndroid()
    local ok, android = pcall(require, "android")
    if not ok or type(android) ~= "table" or type(android.prop) ~= "table" then return nil end
    if string.lower(tostring(android.prop.manufacturer)) ~= "barnesandnoble" then return nil end
    local model = string.lower(tostring(android.prop.model))
    if not NOOK_MODELS[model] then return nil end
    return android, model
end

-- GlowLight 4 and 4e: range and the Tolino switch routine.
local function fixNookGL4Range(android)
    local powerd = Device.powerd
    local led_max = readNumber(LED_MAX_FILE)
    if not led_max or led_max <= 0 then
        logger.warn("nook-frontlight-widget: no LED brightness range, leaving KOReader's as it is")
        return
    end
    local min_bright = android.getScreenMinBrightness()
    local android_max = android.getScreenMaxBrightness()
    if android_max <= led_max then
        -- Nothing to correct (for example, once KOReader has its own driver for these Nooks).
        return
    end

    powerd.bright_diff = led_max - min_bright
    if min_bright ~= 0 then
        -- The same scaling AndroidPowerD:init uses, with the corrected range.
        powerd.fl_min = math.ceil(min_bright * powerd.fl_max / powerd.bright_diff)
    end

    local current = android.getScreenBrightness()
    if current > led_max then
        android.setScreenBrightness(led_max)
        logger.info("nook-frontlight-widget: lowered screen_brightness from", current, "to", led_max)
    end

    -- Only AndroidPowerD calls this; it returns whether the switch is on.
    android.enableFrontlightSwitch = function() return true end

    -- PowerD read the light with the old range when it was created.
    powerd.fl_intensity = powerd:frontlightIntensityHW()
    powerd:_decideFrontlightState()
    if powerd.updateResumeFrontlightState then
        powerd:updateResumeFrontlightState()
    end
    logger.info("nook-frontlight-widget: GlowLight 4 brightness range set to", min_bright, "-", led_max,
        "(Android reported", android_max .. ")")
end

-- All three models: turn the Nook's light switch back on when KOReader raises the light.
local function followLightSwitch(android)
    local set_brightness = android.setScreenBrightness
    local warned = false
    android.setScreenBrightness = function(brightness)
        set_brightness(brightness)
        if brightness <= 0 then return end
        local switched, switch_err = withJni(android, switchLightOn)
        if switched then
            logger.info("nook-frontlight-widget: turned the Nook's light switch back on")
        elseif switch_err and not warned then
            warned = true
            logger.warn("nook-frontlight-widget: could not check the Nook's light switch:", switch_err)
        end
    end
end

-- Starts the Nook's warm-light service with an action and one int extra.
-- Returns true if Android found the service; raises on any failure.
local function sendToNookLight(env, context, action, extra, value)
    local e = env[0]
    local intent_class = checked(env, e.FindClass(env, "android/content/Intent"))
    local intent_init = checked(env, e.GetMethodID(env, intent_class, "<init>", "(Ljava/lang/String;)V"))
    local action_str = checked(env, e.NewStringUTF(env, action))
    local intent = checked(env, e.NewObject(env, intent_class, intent_init, action_str))
    e.DeleteLocalRef(env, action_str)

    local name_class = checked(env, e.FindClass(env, "android/content/ComponentName"))
    local name_init = checked(env, e.GetMethodID(env, name_class, "<init>",
        "(Ljava/lang/String;Ljava/lang/String;)V"))
    local package_str = checked(env, e.NewStringUTF(env, NOOK_LIGHT_PACKAGE))
    local service = checked(env, e.NewStringUTF(env, NOOK_LIGHT_SERVICE))
    local name = checked(env, e.NewObject(env, name_class, name_init, package_str, service))
    e.DeleteLocalRef(env, package_str)
    e.DeleteLocalRef(env, service)
    e.DeleteLocalRef(env, name_class)

    local set_component = checked(env, e.GetMethodID(env, intent_class, "setComponent",
        "(Landroid/content/ComponentName;)Landroid/content/Intent;"))
    e.DeleteLocalRef(env, checked(env, e.CallObjectMethod(env, intent, set_component, name)))
    e.DeleteLocalRef(env, name)
    local put_extra = checked(env, e.GetMethodID(env, intent_class, "putExtra",
        "(Ljava/lang/String;I)Landroid/content/Intent;"))
    local extra_str = checked(env, e.NewStringUTF(env, extra))
    e.DeleteLocalRef(env, checked(env, e.CallObjectMethod(env, intent, put_extra, extra_str,
        ffi.cast("int32_t", value))))
    e.DeleteLocalRef(env, extra_str)
    e.DeleteLocalRef(env, intent_class)

    local context_class = checked(env, e.GetObjectClass(env, context))
    local start = checked(env, e.GetMethodID(env, context_class, "startService",
        "(Landroid/content/Intent;)Landroid/content/ComponentName;"))
    e.DeleteLocalRef(env, context_class)
    local started = checked(env, e.CallObjectMethod(env, context, start, intent))
    e.DeleteLocalRef(env, intent)
    if started == nil then return false end     -- a NULL jobject compares equal to nil
    e.DeleteLocalRef(env, started)
    return true
end

-- The Nook's value (0..100) for the LED's current colour (0..10), or nil.
local function nookWarmthValue()
    local raw = readNumber(LED_COLOR_FILE)
    if not raw then return nil end
    return math.max(0, math.min(10, math.floor(raw))) * 10
end

-- GlowLight 4 and 4e: the Nook's warm light set to Manual and kept at KOReader's warmth.
local function followWarmth(android)
    if type(android.isWarmthDevice) ~= "function" or not android.isWarmthDevice() then return end
    if type(android.setScreenWarmth) ~= "function" then return end
    -- Read KOReader's warmth before switching: the switch applies the Nook's
    -- own Manual value to the LED.
    local initial = nookWarmthValue()
    if not initial then
        logger.warn("nook-frontlight-widget: no LED colour, leaving the Nook's warm light as it is")
        return
    end
    local warned = false
    local function report(sent, err, what)
        if sent then return true end
        if not warned then
            warned = true
            logger.warn("nook-frontlight-widget: could not", what .. ":",
                err or "the Nook's warm-light service was not found")
        end
        return false
    end
    local function sync(value)
        value = value or nookWarmthValue()
        if not value then return end
        local sent, err = withJni(android, function(env, context)
            return sendToNookLight(env, context, "action_set_color_temperature", "extra_color_temperature", value)
        end)
        report(sent, err, "set the Nook's warm light")
    end

    -- Manual first: in Auto the service would also store the value in its day schedule.
    local sent, err = withJni(android, function(env, context)
        return sendToNookLight(env, context, "action_set_ctm_mode", "extra_ctm_mode", 0)
    end)
    if not report(sent, err, "switch the Nook's warm light to Manual") then return end
    sync(initial)
    logger.info("nook-frontlight-widget: the Nook's warm light is set to Manual and follows KOReader's warmth")

    local set_warmth = android.setScreenWarmth
    android.setScreenWarmth = function(...)
        set_warmth(...)
        -- A slider drag sends many changes: tell the Nook once it has settled.
        UIManager:unschedule(sync)
        UIManager:scheduleIn(WARMTH_SYNC_DELAY_S, sync)
    end
end

-- All three models: while dragging the slider, set the light at most every
-- PAN_WRITE_INTERVAL_S; the last position is applied when the interval ends.
local function throttleSliderPans()
    local FrontLightWidget = require("ui/widget/frontlightwidget")
    local time = require("ui/time")
    local set_intensity = FrontLightWidget.setFrontLightIntensity
    local on_pan = FrontLightWidget.onPanProgress
    local interval = time.s(PAN_WRITE_INTERVAL_S)

    local function flush(widget)
        widget._nook_flush_scheduled = false
        local pending = widget._nook_pending
        if pending == nil then return end
        widget._nook_pending = nil
        widget._nook_last_write = time.now()
        set_intensity(widget, pending)
        -- Redraw only a dialog that is still open: refreshing a closed widget
        -- makes KOReader repaint the whole screen.
        if UIManager:isWidgetShown(widget) then
            widget:refreshBrightnessWidgets()
        end
    end

    function FrontLightWidget:setFrontLightIntensity(intensity)
        if not self._nook_panning then
            -- A tap or a button: drop any pending pan value and apply at once.
            self._nook_pending = nil
            return set_intensity(self, intensity)
        end
        local now = time.now()
        local last = self._nook_last_write
        if last and now - last < interval then
            self._nook_pending = intensity
            self.fl.cur = intensity           -- the bar follows the finger
            if not self._nook_flush_scheduled then
                self._nook_flush_scheduled = true
                UIManager:scheduleIn(time.to_s(interval - (now - last)), flush, self)
            end
            return
        end
        self._nook_pending = nil
        self._nook_last_write = now
        return set_intensity(self, intensity)
    end

    function FrontLightWidget:onPanProgress(...)
        self._nook_panning = true
        local ok, result = pcall(on_pan, self, ...)
        self._nook_panning = false
        if not ok then error(result, 0) end
        return result
    end
end

local function fixNookLight()
    local android, model = nookAndroid()
    if not android or not Device.powerd or not Device:hasFrontlight() then return end
    if GL4_MODELS[model] then
        local fixed, err = pcall(fixNookGL4Range, android)
        if not fixed then
            logger.warn("nook-frontlight-widget: could not correct the GlowLight 4 brightness range:", err)
        end
        local followed, warmth_err = pcall(followWarmth, android)
        if not followed then
            logger.warn("nook-frontlight-widget: could not take over the Nook's warm light:", warmth_err)
        end
    end
    followLightSwitch(android)
    throttleSliderPans()
end

local fixed, err = pcall(fixNookLight)
if not fixed then
    logger.warn("nook-frontlight-widget: could not adjust the Nook's light handling:", err)
end
