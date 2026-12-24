package dev.nookwifi.helper;

import android.content.ActivityNotFoundException;
import android.content.ComponentName;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.PowerManager;
import android.provider.Settings;
import android.util.Log;

import org.json.JSONObject;

/**
 * The Nook's power-off timer, behind the helper's powerOff* methods: how long
 * the Nook may sleep before it powers off (see PowerRules).
 *
 * Writing needs "Modify system settings" (WRITE_SETTINGS, a special app op the
 * user allows on Android's own screen; powerOffOpenSettings opens it). With it,
 * this firmware accepts writes to power_off_timeout from a normal app targeting
 * API 27, although it is not a public setting (verified with spikes/settings-test).
 * Without it, putInt throws SecurityException. Settings.System.canWrite was not
 * reliable there (it stayed true after the grant was reset), so writes are tried
 * and the exception reported.
 *
 * When an app is uninstalled, Android 8 deletes the system settings it last
 * wrote; a missing power_off_timeout reads as 0 (never) to the firmware
 * (verified), so uninstalling the helper only drops the timer.
 */
final class PowerOps {
    private final Context context;

    PowerOps(Context context) {
        this.context = context.getApplicationContext();
    }

    /** Reply field timeoutMs: the current timeout, 0 for never (also when unset). */
    JSONObject get() {
        return Replies.put(Replies.ok(), "timeoutMs", currentTimeout());
    }

    /**
     * arg is one of PowerRules.ALLOWED_MS. Replies with the value read back, or
     * "write_settings_needed" if the user has not allowed it.
     */
    JSONObject set(String arg) {
        int timeout = PowerRules.parseAllowed(arg);
        if (timeout < 0) {
            return Replies.error("bad_argument");
        }
        ContentResolver resolver = context.getContentResolver();
        try {
            if (!Settings.System.putInt(resolver, PowerRules.SETTING, timeout)) {
                return Replies.error("request_rejected");
            }
        } catch (SecurityException e) {
            return Replies.error("write_settings_needed");
        } catch (IllegalArgumentException e) {
            // Stock Android refuses non-public settings from apps targeting API 23+;
            // this firmware does not, but another one might.
            Log.w(HelperProvider.TAG, "power_off_timeout refused: " + e.getClass().getSimpleName());
            return Replies.error("not_supported");
        }
        return Replies.put(Replies.ok(), "timeoutMs", currentTimeout());
    }

    /** Opens Android's "Modify system settings" screen for the helper. */
    JSONObject openSettings() {
        Intent intent = new Intent(Settings.ACTION_MANAGE_WRITE_SETTINGS,
                Uri.parse("package:" + context.getPackageName()))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            context.startActivity(intent);
            return Replies.ok();
        } catch (ActivityNotFoundException | SecurityException e) {
            return Replies.error("settings_unavailable");
        }
    }

    // com.nook.partner's PartnerReceiver (exported, no permission) handles
    // com.nook.action.delay_broadcast: it schedules the action named in
    // broadcast_string, broadcast_delay ms later, with AlarmManager.set(RTC_WAKEUP)
    // and a PendingIntent of its own (request code 1, FLAG_ONE_SHOT). Alarms of
    // com.nook.partner are the only ones the firmware lets wake the Nook (see
    // PowerRules), so this is the helper's way to wake it. Read from
    // com.nook.partner's code and verified on a GlowLight 4 (2026-12-23): on
    // battery, asleep and untouched, the firmware's power-off then ran on time.
    // The alarm is inexact (Android may deliver it up to 3/4 of the delay late,
    // usually together with another alarm due then). Nothing receives the
    // broadcast: waking the processor is enough for the firmware's own,
    // already-due power-off alarm to be delivered in the same pass.
    private static final ComponentName PARTNER_RECEIVER =
            new ComponentName("com.nook.partner", "com.nook.partner.PartnerReceiver");
    private static final String DELAY_BROADCAST = "com.nook.action.delay_broadcast";
    // Re-sending the same action replaces the pending wake-up (same PendingIntent).
    private static final String WAKE_ACTION = "dev.nookwifi.helper.POWER_OFF_WAKE";
    // cancelWake's replacement: soon, while the Nook is awake anyway.
    private static final int CANCEL_DELAY_MS = 5_000;

    /**
     * Called by the plugin when KOReader goes to the background. If the Nook is
     * going to sleep (screen off) with the timer on, asks com.nook.partner for a
     * wake-up just after the firmware's power-off alarm is due, so that alarm is
     * delivered while the Nook sleeps instead of when someone next wakes it. The
     * firmware still does the power-off. Takes no argument: the time comes from
     * the setting itself. Reply field armed; wakeInMs when armed.
     */
    JSONObject armWake() {
        PowerManager pm = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
        if (pm == null || !partnerAvailable()) {
            return Replies.error("not_supported");
        }
        if (pm.isInteractive()) {
            // Another app opened; the Nook is not going to sleep.
            return Replies.put(Replies.ok(), "armed", false);
        }
        int delay = PowerRules.wakeDelay(currentTimeout());
        if (delay < 0) {
            return Replies.put(Replies.ok(), "armed", false);
        }
        if (!requestWake(delay)) {
            return Replies.error("request_rejected");
        }
        Log.i(HelperProvider.TAG, "power-off wake requested in " + delay / 1000 + " s");
        return Replies.put(Replies.put(Replies.ok(), "armed", true), "wakeInMs", delay);
    }

    /**
     * Called by the plugin when KOReader comes back. The pending wake-up cannot
     * be cancelled (it belongs to com.nook.partner), so it is replaced by one a
     * few seconds away, while the Nook is awake anyway.
     */
    JSONObject cancelWake() {
        if (!partnerAvailable()) {
            return Replies.error("not_supported");
        }
        return requestWake(CANCEL_DELAY_MS) ? Replies.ok() : Replies.error("request_rejected");
    }

    private boolean partnerAvailable() {
        Intent probe = new Intent(DELAY_BROADCAST).setComponent(PARTNER_RECEIVER);
        return !context.getPackageManager().queryBroadcastReceivers(probe, 0).isEmpty();
    }

    private boolean requestWake(int delayMs) {
        Intent intent = new Intent(DELAY_BROADCAST)
                .setComponent(PARTNER_RECEIVER)
                .putExtra("broadcast_string", WAKE_ACTION)
                .putExtra("broadcast_delay", delayMs);
        try {
            context.sendBroadcast(intent);
            return true;
        } catch (SecurityException e) {
            return false;
        }
    }

    private int currentTimeout() {
        return Settings.System.getInt(context.getContentResolver(), PowerRules.SETTING, 0);
    }
}
