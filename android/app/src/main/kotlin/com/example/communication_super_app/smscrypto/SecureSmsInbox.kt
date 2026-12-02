package com.example.communication_super_app.smscrypto

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import com.example.communication_super_app.R

/**
 * Where an encrypted SMS (`#E:` — [Wire.looksEncrypted]) goes when it arrives:
 * **not** into `content://sms`, **not** into the app's `messages` table, and
 * with **no** sender or text in the notification (design decisions,
 * 1405/07/05; matrix rows 11 and 22).
 *
 * The receivers run while the app is dead and the secure section is locked,
 * so nothing here can decrypt. The packet is parked, as the ciphertext it is,
 * in `secure_queue` of the main database; the Dart side drains that queue into
 * the secure section the next time it is open (`SecureMessenger`). What sits in
 * the queue in the clear is only what the SMS itself already exposed to the
 * carrier: the sender's number, the time, and ciphertext.
 *
 * The generic message card and the channel card use bare ids so
 * `SmsNotifier.reconcile`, which owns tagged cards, leaves them alone.
 */
object SecureSmsInbox {
    private const val TAG = "SecureSmsInbox"
    private const val DB_NAME = "communication_app.db"
    private const val CHANNEL_ID = "secure_sms"
    const val NOTIFICATION_ID = 0x5EC0
    private const val CHANNEL_NOTIFICATION_ID = 0x5EC1

    /** Set on the launch intent of the card; `MainActivity` turns it into a `secure` launch action. */
    const val EXTRA_OPEN_SECURE = "open_secure_inbox"

    /**
     * MIRRORED in `DatabaseHelper` and `AppConstants.secureQueueTable`.
     * Created here too, `IF NOT EXISTS`, because an SMS can arrive before the
     * app was ever opened to create its database — and a missing table would
     * lose the message.
     */
    private const val DDL = """
        CREATE TABLE IF NOT EXISTS secure_queue (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          address TEXT NOT NULL,
          body TEXT NOT NULL,
          timestamp INTEGER NOT NULL,
          subscription_id INTEGER,
          received_at INTEGER NOT NULL,
          UNIQUE (address, body)
        )
    """

    fun isEncrypted(body: String): Boolean = Wire.looksEncrypted(body)

    /**
     * Parks one received packet. A carrier that delivers the same SMS twice
     * adds nothing (UNIQUE address+body). False only when the database could
     * not be written at all.
     */
    fun enqueue(context: Context, address: String, body: String, timestamp: Long, subscriptionId: Int): Boolean {
        val dbFile = context.getDatabasePath(DB_NAME)
        dbFile.parentFile?.mkdirs()
        repeat(3) { attempt ->
            try {
                SQLiteDatabase.openOrCreateDatabase(dbFile, null).use { db ->
                    db.execSQL(DDL)
                    val values = ContentValues().apply {
                        put("address", address)
                        put("body", body)
                        put("timestamp", timestamp)
                        if (subscriptionId >= 0) put("subscription_id", subscriptionId)
                        put("received_at", System.currentTimeMillis())
                    }
                    db.insertWithOnConflict("secure_queue", null, values, SQLiteDatabase.CONFLICT_IGNORE)
                }
                return true
            } catch (e: Exception) {
                Log.w(TAG, "Queueing an encrypted SMS failed (attempt ${attempt + 1}): ${e.javaClass.simpleName}")
                if (attempt < 2) Thread.sleep(150)
            }
        }
        return false
    }

    /** What each waiting packet means to the user, for the card's text and count. */
    private fun pending(context: Context): List<Arrival> = try {
        val dbFile = context.getDatabasePath(DB_NAME)
        if (!dbFile.exists()) {
            emptyList()
        } else {
            SQLiteDatabase.openDatabase(dbFile.path, null, SQLiteDatabase.OPEN_READONLY).use { db ->
                db.rawQuery("SELECT body FROM secure_queue", null).use { c ->
                    val out = ArrayList<Arrival>()
                    while (c.moveToNext()) arrival(c.getString(0))?.let(out::add)
                    out
                }
            }
        }
    } catch (e: Exception) {
        emptyList()
    }

    /**
     * How many messages are waiting for the section to open: encrypted ones
     * in the queue (not receipts, not the answer to our own request) and
     * sealed SMS from hidden contacts — the count «N پیام رمز جدید» names, and
     * the lock icon's badge outside the section (`SecureUnreadBadge`). A
     * count only: nothing about who or what.
     */
    fun waitingMessages(context: Context): Int =
        pending(context).count { it == Arrival.MESSAGE } +
            com.example.communication_super_app.hidden.SealedInbox.pendingSms(context)

    /**
     * Called after [arrival] has been queued. The foreground secure section
     * can answer channel packets itself; a message still gets its card.
     */
    @Synchronized
    fun notifyArrived(context: Context, arrival: Arrival, appHandlesIt: Boolean = false) {
        if (arrival != Arrival.MESSAGE && appHandlesIt) return
        try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                nm.createNotificationChannel(
                    NotificationChannel(CHANNEL_ID, "پیام‌های رمز", NotificationManager.IMPORTANCE_HIGH).apply {
                        description = "اعلان رسیدن پیام رمز، بدون نام فرستنده و متن"
                        // Nothing about an encrypted message on the lock screen.
                        lockscreenVisibility = android.app.Notification.VISIBILITY_PRIVATE
                    },
                )
            }
            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }
            val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
                this.flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
                putExtra(EXTRA_OPEN_SECURE, true)
            }
            val id = if (arrival == Arrival.MESSAGE) NOTIFICATION_ID else CHANNEL_NOTIFICATION_ID
            val count = if (arrival == Arrival.MESSAGE) waitingMessages(context).coerceAtLeast(1) else 0
            val title = when (arrival) {
                Arrival.CONNECT -> "درخواست برقراری کانال امن"
                Arrival.READY_TO_SEND -> "پیام رمز شما آمادهٔ ارسال است"
                Arrival.MESSAGE -> if (count > 1) "${persianDigits(count)} پیام رمز جدید" else "پیام رمز جدید"
            }
            val detail = when (arrival) {
                Arrival.CONNECT -> "برای برقراری کانال، بخش امن را باز کنید"
                Arrival.READY_TO_SEND -> "برای ارسال، بخش امن را باز کنید"
                Arrival.MESSAGE -> "برای خواندن، بخش امن را باز کنید"
            }
            val notification = NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_message)
                .setContentTitle(title)
                .setContentText(detail)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setCategory(NotificationCompat.CATEGORY_MESSAGE)
                .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                .setPublicVersion(
                    NotificationCompat.Builder(context, CHANNEL_ID)
                        .setSmallIcon(R.drawable.ic_stat_message)
                        .setContentTitle(if (arrival == Arrival.MESSAGE) "پیام جدید" else "اعلان هم‌رسان")
                        .build(),
                )
                .setNumber(count)
                .setOnlyAlertOnce(false)
                .setAutoCancel(true)
                .setContentIntent(PendingIntent.getActivity(context, id, launch ?: Intent(), flags))
                .build()
            nm.notify(id, notification)
        } catch (e: Exception) {
            Log.e(TAG, "Posting the encrypted-SMS card failed: ${e.javaClass.simpleName}")
        }
    }

    @Synchronized
    fun cancelDrainedNotifications(context: Context) {
        try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val waiting = pending(context)
            if (Arrival.MESSAGE !in waiting &&
                com.example.communication_super_app.hidden.SealedInbox.pendingSms(context) == 0
            ) {
                nm.cancel(NOTIFICATION_ID)
            }
            if (Arrival.CONNECT !in waiting && Arrival.READY_TO_SEND !in waiting &&
                !com.example.communication_super_app.hidden.SealedInbox.hasProtocolSms(context)
            ) {
                nm.cancel(CHANNEL_NOTIFICATION_ID)
            }
        } catch (e: Exception) {
            // Nothing to cancel.
        }
    }

    private fun persianDigits(n: Int): String =
        n.toString().map { c -> if (c in '0'..'9') '۰' + (c - '0') else c }.joinToString("")

    /** What a waiting packet means to the person holding the phone. */
    enum class Arrival {
        /** A complete message packet. */
        MESSAGE,
        /** The sender is waiting for us to open the section and answer. */
        CONNECT,

        /** The answer to our own request: our waiting message can now go. */
        READY_TO_SEND,
    }

    /**
     * What [body] means to the user, or null for a receipt ([Wire.TYPE_CONTROL])
     * and anything that is not ours.
     *
     * A handshake request needs an unlock before the sender can send the
     * queued message, so it gets its own announcement.
     */
    fun arrival(body: String): Arrival? = try {
        when (val packet = Wire.parse(body)) {
            is Packet.Message -> if (packet.control) null else Arrival.MESSAGE
            is Packet.Init -> Arrival.CONNECT
            is Packet.Response -> Arrival.READY_TO_SEND
        }
    } catch (e: SmsCryptoException) {
        null
    }

}
