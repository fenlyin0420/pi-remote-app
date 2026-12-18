package work.jacobmoura.remotepi

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.RingtoneManager

/**
 * Notification channels + posting for background delivery.
 *
 * One channel: [CHANNEL_MESSAGES] — "the agent finished a turn".
 * IMPORTANCE_HIGH so it heads-up, with the default notification sound so it
 * behaves like a chat app (the entire point of the feature).
 *
 * Notifications are built with the platform `Notification.Builder` (API 26+
 * channel constructor). We deliberately avoid NotificationCompat /
 * flutter_local_notifications: minSdk is 34, so the platform API is enough and
 * the app stays free of a new dependency + desugaring requirements.
 */
object AppNotifications {
    /**
     * Message channel — `_v2` on purpose.
     *
     * A channel's configuration is **immutable** once created: the OS keeps the
     * first definition forever and silently ignores later code changes. v1 was
     * created with `enableVibration(true)` and no vibration pattern, which on
     * Android O+ means "vibrate enabled, nothing to play" — the notifications
     * arrived silently and without a buzz. Fixing that in place would have been
     * invisible to every device that had already created the channel, so the fix
     * has to arrive under a new id (and the old one is deleted below, to keep
     * one entry in the system's channel list instead of two).
     */
    const val CHANNEL_MESSAGES = "messages_v2"

    /** The v1 channel, retired above. Deleted once, then never referenced. */
    private const val CHANNEL_MESSAGES_LEGACY = "messages"

    /**
     * The channel of the retired foreground-service notice ("Remote Pi —
     * Running in the background"). Deleted once, then never referenced.
     */
    private const val CHANNEL_CONNECTION_LEGACY = "connection"

    /** Id for the Settings "send a test notification" post. */
    private const val TEST_ID = 2

    /**
     * Buzz pattern for message notifications: wait, buzz, pause, buzz. Written
     * explicitly because a channel's `enableVibration(true)` alone leaves the
     * pattern null — see [CHANNEL_MESSAGES].
     */
    private val VIBRATION_PATTERN = longArrayOf(0, 250, 200, 250)

    /** Notification ids for messages start here (see [messageId]). */
    private const val MESSAGE_ID_BASE = 100

    /** Extras read back by MainActivity to route a tapped notification. */
    const val EXTRA_EPK = "work.jacobmoura.remotepi.epk"
    const val EXTRA_ROOM = "work.jacobmoura.remotepi.room"

    fun ensureChannels(ctx: Context) {
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return

        if (nm.getNotificationChannel(CHANNEL_MESSAGES) == null) {
            nm.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_MESSAGES,
                    "Messages",
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply {
                    description = "Notifies you when the agent finishes a turn."
                    enableVibration(true)
                    vibrationPattern = VIBRATION_PATTERN
                    setSound(
                        RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION),
                        AudioAttributes
                            .Builder()
                            .setUsage(AudioAttributes.USAGE_NOTIFICATION)
                            .build(),
                    )
                },
            )
        }

        // Retire v1 so the settings list shows one "Messages" entry. Safe: the
        // only notifications it ever carried are transient turn banners.
        if (nm.getNotificationChannel(CHANNEL_MESSAGES_LEGACY) != null) {
            nm.deleteNotificationChannel(CHANNEL_MESSAGES_LEGACY)
        }

        // Same for the foreground-service notice's channel: nothing posts to
        // it any more, and leaving it behind keeps a dead entry in the system's
        // channel list forever.
        if (nm.getNotificationChannel(CHANNEL_CONNECTION_LEGACY) != null) {
            nm.deleteNotificationChannel(CHANNEL_CONNECTION_LEGACY)
        }
    }

    /**
     * Posts (or replaces) the message notification for one room.
     *
     * The id is derived from `(epk, room)` so a busy room collapses onto one
     * notification instead of stacking a wall of them; two different rooms
     * stay separate, which is exactly how the user distinguishes work streams.
     */
    fun showMessage(
        ctx: Context,
        title: String,
        body: String,
        device: String,
        epk: String,
        room: String,
    ) {
        ensureChannels(ctx)
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return

        val tap =
            PendingIntent.getActivity(
                ctx,
                messageId(epk, room),
                Intent(ctx, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                    putExtra(EXTRA_EPK, epk)
                    putExtra(EXTRA_ROOM, room)
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

        val builder =
            Notification
                .Builder(ctx, CHANNEL_MESSAGES)
                .setSmallIcon(R.drawable.ic_stat_remote_pi)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(Notification.BigTextStyle().bigText(body))
                .setContentIntent(tap)
                .setAutoCancel(true)
                .setCategory(Notification.CATEGORY_MESSAGE)
                .setWhen(System.currentTimeMillis())
                .setShowWhen(true)
        if (device.isNotEmpty()) builder.setSubText(device)

        nm.notify(messageId(epk, room), builder.build())
    }

    /**
     * Posts a sample turn notification, so the user can check sound + vibration
     * in two seconds instead of waiting for the agent to finish something.
     *
     * One shot, deliberately. It briefly fired twice — immediately and again
     * after eight seconds, to leave a window for backgrounding the app — and the
     * second one reliably arrived silent on Android 15+, which "notification
     * cooldown" answers by damping successive alerts from the same app. A test
     * whose failure mode is the system doing its job is worse than no test: it
     * reads as a bug in the app and sends everyone looking for one.
     *
     * Carries no session extras: tapping it just opens the app, because there is
     * no session behind it to open.
     */
    fun showTest(ctx: Context) {
        ensureChannels(ctx)
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
        val tap =
            PendingIntent.getActivity(
                ctx,
                TEST_ID,
                Intent(ctx, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        val detail =
            """
            Test notification. If you saw this but felt nothing, check this app's
            notification settings: the "Messages" channel must allow sound,
            vibration and popups, and the phone must not be in silent mode or Do
            Not Disturb. Settings -> Background shows what this phone reports.
            """.trimIndent().replace('\n', ' ')
        nm.notify(
            TEST_ID,
            Notification
                .Builder(ctx, CHANNEL_MESSAGES)
                .setSmallIcon(R.drawable.ic_stat_remote_pi)
                .setContentTitle("Remote Pi")
                .setContentText("Test notification — a finished turn looks like this.")
                .setStyle(Notification.BigTextStyle().bigText(detail))
                .setContentIntent(tap)
                .setAutoCancel(true)
                .setCategory(Notification.CATEGORY_MESSAGE)
                .setShowWhen(true)
                .build(),
        )
    }

    fun cancelAll(ctx: Context) {
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
        nm.cancelAll()
    }

    /**
     * What the OS actually thinks about this app's notifications.
     *
     * Exists because every way a notification can be silent lives outside the
     * app: the channel's importance can be lowered (by the user or a ROM), its
     * sound or vibration pattern can be missing, the phone can be in silent mode,
     * or Do Not Disturb can be swallowing the alert. All of those produce the
     * same symptom — "it never bangs" — and none of them can be read from the
     * app's own state. Reading them back turns a guessing loop into one look.
     *
     * `channelId` doubles as a version check: it names the channel actually in
     * use, so a device still on the retired one is obvious at a glance.
     */
    fun diagnostics(ctx: Context): Map<String, Any?> {
        val nm = ctx.getSystemService(NotificationManager::class.java)
        val audio = ctx.getSystemService(AudioManager::class.java)
        val messages = nm?.getNotificationChannel(CHANNEL_MESSAGES)
        return mapOf(
            "appNotificationsEnabled" to (nm?.areNotificationsEnabled() ?: false),
            "channelId" to (messages?.id ?: ""),
            "channelImportance" to (messages?.importance ?: -1),
            "channelHasSound" to (messages?.sound != null),
            "channelVibration" to (messages?.vibrationPattern?.joinToString(",") ?: ""),
            "ringerMode" to
                when (audio?.ringerMode) {
                    AudioManager.RINGER_MODE_SILENT -> "silent"
                    AudioManager.RINGER_MODE_VIBRATE -> "vibrate"
                    AudioManager.RINGER_MODE_NORMAL -> "normal"
                    else -> "unknown"
                },
            "interruptionFilter" to
                when (nm?.currentInterruptionFilter) {
                    // Spelled out, not copied from the constants: Android's names
                    // read backwards. INTERRUPTION_FILTER_ALL means "no
                    // filtering" (DND off) and INTERRUPTION_FILTER_NONE means
                    // "suppress everything" (DND fully on), so a readout of
                    // "all"/"none" tells the user — and whoever they ask — the
                    // opposite of the truth. The user's device printed
                    // `dnd=all` while DND was off.
                    NotificationManager.INTERRUPTION_FILTER_ALL -> "off"

                    NotificationManager.INTERRUPTION_FILTER_PRIORITY -> "priority-only"

                    NotificationManager.INTERRUPTION_FILTER_NONE -> "all-blocked"

                    NotificationManager.INTERRUPTION_FILTER_ALARMS -> "alarms-only"

                    else -> "unknown"
                },
        )
    }

    /** Dismisses one session's notification (see [showMessage] for the id). */
    fun cancel(
        ctx: Context,
        epk: String,
        room: String,
    ) {
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
        nm.cancel(messageId(epk, room))
    }

    private fun messageId(
        epk: String,
        room: String,
    ): Int = MESSAGE_ID_BASE + (("$epk|$room").hashCode() and 0xFFFF)
}
