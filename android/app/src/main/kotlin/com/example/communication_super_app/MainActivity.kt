package com.example.communication_super_app

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import com.example.communication_super_app.call.CallEventStreamHandler
import com.example.communication_super_app.call.CallHandler
import com.example.communication_super_app.call.CallInCallService
import com.example.communication_super_app.calllog.CallLogSyncHandler
import com.example.communication_super_app.contacts.ContactExtrasHandler
import com.example.communication_super_app.contacts.ContactGroupsHandler
import com.example.communication_super_app.contacts.ContactLinkHandler
import com.example.communication_super_app.contacts.SimContactsHandler
import com.example.communication_super_app.edition.DeviceIdentityHandler
import com.example.communication_super_app.hidden.HiddenCallLog
import com.example.communication_super_app.hidden.HiddenHandler
import com.example.communication_super_app.reminders.CallReminderHandler
import com.example.communication_super_app.reminders.CallReminders
import com.example.communication_super_app.secure.SecureVaultHandler
import com.example.communication_super_app.smscrypto.KeyFilePicker
import com.example.communication_super_app.smscrypto.SecureSmsInbox
import com.example.communication_super_app.smscrypto.SmsCryptoHandler
import com.example.communication_super_app.media.PhotoHandler
import com.example.communication_super_app.scheduled.ScheduledSmsChannel
import com.example.communication_super_app.scheduled.ScheduledSmsScheduler
import com.example.communication_super_app.sim.SimHandler
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var smsHandler: SmsHandler? = null
    private var callHandler: CallHandler? = null
    private var callLogSyncHandler: CallLogSyncHandler? = null
    private var contactExtrasHandler: ContactExtrasHandler? = null
    private var contactLinkHandler: ContactLinkHandler? = null
    private var contactGroupsHandler: ContactGroupsHandler? = null
    private var simHandler: SimHandler? = null
    private var simContactsHandler: SimContactsHandler? = null
    private var locationHandler: LocationHandler? = null

    /// Deep-link channel: SMS-notification taps carry a `threadId` extra.
    private var intentsChannel: MethodChannel? = null

    /// Contact photos: gallery / camera pick plus the crop, rotate and resize
    /// the editor asks for. Owns its own activity-result plumbing.
    private var photoHandler: PhotoHandler? = null

    /// The secure section's key vault and its FLAG_SECURE switch.
    private var secureVaultHandler: SecureVaultHandler? = null

    /// The SMS crypto (ML-KEM-768 + X25519 sessions, per-message keys). Stateless.
    private var smsCryptoHandler: SmsCryptoHandler? = null

    /// Picks a key-bank file through the system document picker.
    private var keyFilePicker: KeyFilePicker? = null
    private var contactFileHandler: com.example.communication_super_app.contacts.ContactFileHandler? = null
    private var callReminderHandler: CallReminderHandler? = null

    /// The app lock's platform half: the biometric prompt and the
    /// notification-privacy mirror (every edition).
    private var appLockHandler: com.example.communication_super_app.security.AppLockHandler? = null

    /**
     * Whether this activity is currently asking to be shown over the keyguard.
     *
     * Only a live call ever sets it, and only clearing it may hand the screen
     * back to the lock screen — see [showOverLockScreen].
     */
    private var overLockScreen = false

    /** Mirrors the last value handed to `setRecentsScreenshotEnabled`, so the
     *  call is only made when it changes — see [setRecentsSnapshotEnabled]. */
    private var recentsSnapshotEnabled = true

    companion object {
        /** The live activity, so the in-call service can flip its lock-screen
         *  window flags. Cleared in onDestroy. */
        @JvmStatic
        @Volatile
        var instance: MainActivity? = null

        /** Thread currently on screen in Flutter (null = none). Set over the
         *  intents channel; [SmsNotifier] suppresses notifications for it
         *  while the activity is resumed (Google Messages behavior). */
        @JvmStatic
        @Volatile
        var visibleThreadId: String? = null

        /** True between onResume and onPause — a "visible" thread only
         *  suppresses notifications while the app is actually foreground. */
        @JvmStatic
        @Volatile
        var isResumed = false

        /** True between onStart and onStop — the app is on screen (see
         *  [com.example.communication_super_app.security.AppLockSession]). */
        @JvmStatic
        @Volatile
        var isStarted = false

        /**
         * Tells the running app that [threadId]'s rows changed underneath it —
         * a notification action (read, reply, block) wrote the database
         * directly, and the inbox on screen was painted from what was there
         * before. Safe from any thread and with no app running: it is posted
         * to the main looper and dropped when there is no Flutter side to
         * hear it (a cold start reads the database fresh anyway).
         */
        @JvmStatic
        fun notifyThreadChanged(threadId: String) {
            android.os.Handler(android.os.Looper.getMainLooper()).post {
                try {
                    instance?.intentsChannel?.invokeMethod("threadChanged", threadId)
                } catch (e: Exception) {
                    android.util.Log.w("MainActivity", "threadChanged not delivered: ${e.message}")
                }
            }
        }

        private const val CHANNEL_SMS_METHOD = "com.example.communication_super_app/sms"
        private const val CHANNEL_SMS_EVENTS = "com.example.communication_super_app/sms_events"
        private const val CHANNEL_MEDIA = "com.example.communication_super_app/media"
        private const val CHANNEL_SCHEDULED = "com.example.communication_super_app/scheduled_sms"
        private const val CHANNEL_CALL_LOG = "com.example.communication_super_app/call_log"
        private const val CHANNEL_CALL_LOG_EVENTS = "com.example.communication_super_app/call_log_events"
        private const val CHANNEL_INTENTS = "com.example.communication_super_app/intents"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // ── SMS Handler (موجود) ────────────────────────────────────────
        smsHandler = SmsHandler(applicationContext, this)
        val methodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL_SMS_METHOD
        )
        smsHandler?.setupMethodChannel(methodChannel)
        val eventChannel = EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL_SMS_EVENTS
        )
        smsHandler?.setupEventChannel(eventChannel)

        // ── Call Handler (جدید) ────────────────────────────────────────
        // Activity ref: needed for the default-dialer role request dialog.
        callHandler = CallHandler(applicationContext, flutterEngine, this)

        // ── Call-log sync (تماس‌های اخیر — دوطرفه با گوشی) ───────────────
        callLogSyncHandler = CallLogSyncHandler(applicationContext)
        callLogSyncHandler?.setupMethodChannel(
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_CALL_LOG)
        )
        callLogSyncHandler?.setupEventChannel(
            EventChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_CALL_LOG_EVENTS)
        )

        // ── Per-contact settings (آهنگ زنگ، پست صوتی، هم‌رسانی، برنامه‌های متصل)
        contactExtrasHandler = ContactExtrasHandler(applicationContext, this)
        contactExtrasHandler?.setup(
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                ContactExtrasHandler.CHANNEL,
            )
        )

        // ── Linking duplicate contacts (ادغام) ──────────────────────────
        // AggregationExceptions, which flutter_contacts does not expose — see
        // ContactLinkHandler for why this is not "write one and delete the
        // rest".
        contactLinkHandler = ContactLinkHandler(applicationContext)
        contactLinkHandler?.setup(
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                ContactLinkHandler.CHANNEL,
            )
        )

        // ── Contact labels (برچسب‌ها) ───────────────────────────────────
        // Groups belong to ACCOUNTS, and flutter_contacts writes them without
        // one — see ContactGroupsHandler for why a label made through the
        // plugin could never hold anybody.
        contactGroupsHandler = ContactGroupsHandler(applicationContext)
        contactGroupsHandler?.setup(
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                ContactGroupsHandler.CHANNEL,
            )
        )

        // ── SIM roster (دو سیم‌کارته) ───────────────────────────────────
        // Method channel for the one-shot reads, event channel for the live
        // roster — a SIM inserted while the app runs must change the composer
        // chip, the dial button and the SIM address book without a restart.
        simHandler = SimHandler(applicationContext)
        simHandler?.setupMethodChannel(
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SimHandler.METHOD_CHANNEL)
        )
        simHandler?.setupEventChannel(
            EventChannel(flutterEngine.dartExecutor.binaryMessenger, SimHandler.EVENT_CHANNEL)
        )

        // ── Android's own blocked list (BlockedNumberContract) ─────────
        SystemBlockList.setup(
            applicationContext,
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SystemBlockList.CHANNEL),
        )

        // ── SIM address book (content://icc/adn) ────────────────────────
        // NOT in ContactsContract — see SimContactsHandler.
        simContactsHandler = SimContactsHandler(applicationContext)
        simContactsHandler?.setup(
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SimContactsHandler.CHANNEL)
        )

        // ── Location («موقعیت» در پیوست پیام) ───────────────────────────
        // One coordinate pair, on one tap, inserted as text. Platform
        // LocationManager rather than a plugin — see LocationHandler.
        locationHandler = LocationHandler(applicationContext)
        locationHandler?.setup(
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                LocationHandler.CHANNEL,
            )
        )

        // ── Device identity (کد دستگاه برای فعال‌سازی بین‌سازمانی) ──────────
        // Stateless: the channel's handler is the only reference it needs.
        DeviceIdentityHandler(applicationContext).setup(
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                DeviceIdentityHandler.CHANNEL,
            )
        )

        // ── Secure section (بخش امن — کلید پایگاه‌داده رمزشده) ─────────────
        secureVaultHandler = SecureVaultHandler(applicationContext) { this }.also {
            it.setup(
                MethodChannel(
                    flutterEngine.dartExecutor.binaryMessenger,
                    SecureVaultHandler.CHANNEL,
                )
            )
        }

        // ── SMS crypto (رمزنگاری پیامک — پساکوانتومی) ───────────────────────
        smsCryptoHandler = SmsCryptoHandler().also {
            it.setup(
                MethodChannel(
                    flutterEngine.dartExecutor.binaryMessenger,
                    SmsCryptoHandler.CHANNEL,
                )
            )
        }
        // ── «یادآور تماس / پیامک» از «اخیر» ───────────────────────────────
        callReminderHandler = CallReminderHandler(applicationContext).also {
            it.setup(MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CallReminderHandler.CHANNEL))
        }
        // ── Hidden phonebook (دفترچه مخفی) ─────────────────────────────────
        HiddenHandler(applicationContext).setup(
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, HiddenHandler.CHANNEL)
        )
        keyFilePicker = KeyFilePicker(this).also {
            it.setup(MethodChannel(flutterEngine.dartExecutor.binaryMessenger, KeyFilePicker.CHANNEL))
        }
        contactFileHandler = com.example.communication_super_app.contacts.ContactFileHandler(this).also {
            it.setup(
                MethodChannel(
                    flutterEngine.dartExecutor.binaryMessenger,
                    com.example.communication_super_app.contacts.ContactFileHandler.CHANNEL,
                ),
            )
        }

        // ── App lock (اثر انگشت / چهره، محتوای اعلان‌ها) ───────────────────
        appLockHandler = com.example.communication_super_app.security.AppLockHandler(
            applicationContext,
        ) { this }.also {
            it.setup(
                MethodChannel(
                    flutterEngine.dartExecutor.binaryMessenger,
                    com.example.communication_super_app.security.AppLockHandler.CHANNEL,
                )
            )
        }

        // ── Contact photo (دوربین / گالری + برش و چرخش) ──────────────────
        photoHandler = PhotoHandler(this)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_MEDIA)
            .setMethodCallHandler { call, result ->
                if (photoHandler?.handle(call, result) != true) result.notImplemented()
            }

        // ── Scheduled SMS (زمان‌بندی ارسال — تحویل پس‌زمینه) ─────────────
        // Published to ScheduledSmsChannel so the alarm receiver can hand the
        // delivery to Dart while the engine is alive (keeps the BLoCs in sync).
        val scheduledChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL_SCHEDULED,
        )
        scheduledChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "reschedule" -> {
                    ScheduledSmsScheduler.reschedule(applicationContext)
                    result.success(true)
                }
                "cancel" -> {
                    ScheduledSmsScheduler.cancel(applicationContext)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
        ScheduledSmsChannel.channel = scheduledChannel

        // ── Deep links (باز کردن گفتگو از اعلان) ─────────────────────────
        // Cold start: Dart asks for the launch intent's threadId once the UI
        // is up. Warm start (app alive, notification tapped): onNewIntent
        // pushes the threadId to Dart directly.
        intentsChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL_INTENTS,
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "getInitialAction" -> result.success(consumeLaunchAction(intent))
                    // Which conversation is on screen (null when none) — used
                    // to suppress notifications for the open chat.
                    "setVisibleThread" -> {
                        visibleThreadId = call.arguments as? String
                        result.success(true)
                    }
                    // «اخیر» came on screen — the missed-call notifications
                    // point at the list the user is now looking at.
                    "clearMissedCallNotifications" -> {
                        CallInCallService.clearMissedCallNotifications(
                            applicationContext,
                        )
                        result.success(true)
                    }
                    // The lock icon's badge: messages still waiting for the
                    // secure section (a count; read off the main thread).
                    "pendingSecureMessages" -> {
                        val context = applicationContext
                        Thread {
                            val n = SecureSmsInbox.waitingMessages(context)
                            runOnUiThread { result.success(n) }
                        }.start()
                    }
                    // The secure inbox drained the queue: «پیام رمز جدید» is told.
                    "clearSecureNotification" -> {
                        Thread {
                            SecureSmsInbox.cancelDrainedNotifications(applicationContext)
                            runOnUiThread { result.success(true) }
                        }.start()
                    }
                    // Dismiss this thread's SMS notifications (user opened it).
                    "clearThreadNotifications" -> {
                        val threadId = call.arguments as? String
                        if (threadId != null) {
                            SmsNotifier.cancelThread(applicationContext, threadId)
                        }
                        result.success(true)
                    }
                    // Drop every SMS card that no longer stands for anything
                    // unread — the launcher badge's only way back to zero after
                    // a thread was read, deleted or blocked somewhere other
                    // than its own conversation screen. See [SmsNotifier.reconcile].
                    "reconcileNotifications" -> {
                        SmsNotifier.reconcile(applicationContext)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        consumeIncomingCallTap(intent)
        consumeLaunchAction(intent)?.let {
            intentsChannel?.invokeMethod("openAction", it)
        }
    }

    /**
     * The incoming-call card was tapped (or its full-screen intent fired): ask
     * for the full incoming screen. A card that rang as a heads-up leaves the
     * app wherever the user was, so coming forward alone would show them the
     * inbox with the phone still ringing.
     *
     * Handled here, not in [consumeLaunchAction]: that map is read by
     * MainNavigation, which sits behind the app lock, and a call cannot wait
     * for an unlock. Stripped from the intent so a later resume cannot re-open
     * the screen for a call that is long gone.
     */
    private fun consumeIncomingCallTap(intent: Intent?) {
        if (intent?.hasExtra(CallInCallService.EXTRA_INCOMING_CALL) != true) return
        intent.removeExtra(CallInCallService.EXTRA_INCOMING_CALL)
        CallInCallService.instance?.showIncomingScreen()
    }

    /**
     * What the launching intent is asking the app to open, or null.
     *
     * Three kinds, and only the first one existed before:
     *
     * - `thread` — an SMS notification tap (`threadId` extra).
     * - `dial` — `ACTION_DIAL` / `ACTION_VIEW` on a `tel:` URI. This is what
     *   «Call» on a selected number in a browser or another app produces, and
     *   holding ROLE_DIALER means it is delivered *here*: the manifest declared
     *   the filter (the role requires it) while nothing read the intent, so the
     *   app opened on whatever tab it felt like and the number was lost.
     * - `sms` — `ACTION_SENDTO`/`ACTION_VIEW` on `sms:`/`smsto:`/`mms:`/
     *   `mmsto:`, or a plain-text `ACTION_SEND` share. Same story on the SMS
     *   side of the two roles.
     *
     * **Consuming**: whatever was read is stripped from the intent, because the
     * activity keeps it. Without that, every later resume would re-open the
     * same conversation or keypad on top of whatever the user had navigated to.
     */
    private fun consumeLaunchAction(intent: Intent?): Map<String, Any?>? {
        if (intent == null) return null
        CallReminders.consumeCardId(applicationContext, intent)

        // «تماس در جریان» tapped: the activity is coming forward, but the call
        // route may have been minimized — bringing the window up alone would
        // land the user on whatever they left the call to look at. This is
        // pushed straight onto the call event stream rather than through the
        // launch-action map, because CallUiCoordinator sits above the auth flow
        // and must not wait for MainNavigation (which is behind the app lock).
        if (intent.getBooleanExtra(CallInCallService.EXTRA_RETURN_TO_CALL, false)) {
            intent.removeExtra(CallInCallService.EXTRA_RETURN_TO_CALL)
            CallEventStreamHandler.sendRaw(mapOf("event" to "SHOW_CALL_UI"))
        }

        // A hidden contact's «تماس بی‌پاسخ» tapped: the hidden call history.
        if (intent.getBooleanExtra(HiddenHandler.EXTRA_OPEN_HIDDEN_CALLS, false)) {
            intent.removeExtra(HiddenHandler.EXTRA_OPEN_HIDDEN_CALLS)
            return mapOf("type" to "hiddenCalls")
        }

        // «پیام رمز جدید» tapped: the secure inbox (behind the app lock and
        // the secure section's own unlock, both on the Dart side).
        if (intent.getBooleanExtra(SecureSmsInbox.EXTRA_OPEN_SECURE, false)) {
            intent.removeExtra(SecureSmsInbox.EXTRA_OPEN_SECURE)
            return mapOf("type" to "secure")
        }

        intent.getStringExtra("threadId")?.let { threadId ->
            intent.removeExtra("threadId")
            if (threadId.isNotEmpty()) {
                return mapOf("type" to "thread", "threadId" to threadId)
            }
        }

        val data = intent.data
        val action = intent.action
        // getSchemeSpecificPart, never the path: `tel:*100%23` decodes back to
        // the literal «*100#» here, which is the whole point of building the
        // URI with Uri.fromParts (see CallHandler.makeCall).
        val target = data?.schemeSpecificPart?.trim().orEmpty()

        when (data?.scheme?.lowercase()) {
            "tel" -> if (action == Intent.ACTION_DIAL || action == Intent.ACTION_VIEW) {
                intent.data = null
                return mapOf("type" to "dial", "number" to target)
            }
            "sms", "smsto", "mms", "mmsto" -> {
                intent.data = null
                // «//» and a trailing «?body=…» are both legal in these URIs.
                // The query is pulled out by hand: `sms:0912…?body=…` is an
                // *opaque* URI and `Uri.getQueryParameter` throws on those.
                val number = target.substringBefore('?').trimStart('/')
                val query = target.substringAfter('?', "")
                val bodyFromUri = query
                    .split('&')
                    .firstOrNull { it.startsWith("body=") }
                    ?.removePrefix("body=")
                    ?.let { runCatching { Uri.decode(it) }.getOrNull() }
                val body = intent.getStringExtra("sms_body")
                    ?: bodyFromUri
                    ?: intent.getStringExtra(Intent.EXTRA_TEXT)
                return mapOf(
                    "type" to "sms",
                    "number" to number,
                    "body" to body,
                )
            }
        }

        // Share-to-SMS with no recipient: the app picks who to send it to.
        if (action == Intent.ACTION_SEND && intent.type == "text/plain") {
            val body = intent.getStringExtra(Intent.EXTRA_TEXT)
            intent.removeExtra(Intent.EXTRA_TEXT)
            if (!body.isNullOrEmpty()) {
                return mapOf("type" to "sms", "number" to "", "body" to body)
            }
        }
        return null
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        // Default-SMS / default-dialer role dialog outcomes → resolve the
        // pending Flutter calls.
        if (smsHandler?.handleRoleActivityResult(requestCode) == true) return
        if (callHandler?.handleRoleActivityResult(requestCode) == true) return
        if (contactExtrasHandler?.handleActivityResult(requestCode, data) == true) return
        if (keyFilePicker?.handleActivityResult(requestCode, resultCode, data) == true) return
        if (contactFileHandler?.handleActivityResult(requestCode, resultCode, data) == true) return
        photoHandler?.handleActivityResult(requestCode, resultCode, data)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        instance = this
        // Before the first call, so «تماس ورودی» exists in the system settings
        // and the app can tell "switched off by the user" from "never created".
        CallInCallService.ensureChannels(applicationContext)
        smsHandler?.registerReceiver()
        consumeIncomingCallTap(intent)
        // The full-screen intent of an incoming call cold-starts this activity;
        // without the flags below it lands *behind* the keyguard and the user
        // sees a black screen with the phone still ringing.
        syncLockScreenVisibility()
    }

    // The incoming-call notification is tied to start/stop, NOT resume/pause.
    // Over a keyguard this activity is paused and resumed repeatedly while
    // staying perfectly visible, and re-posting on every pause put the card
    // back on the lock screen next to the call screen. onStop is the only
    // signal that the call UI really went away.
    override fun onStart() {
        super.onStart()
        isStarted = true
        android.util.Log.d("CallUi", "MainActivity.onStart")
        CallInCallService.instance?.onCallUiVisible(true)
    }

    override fun onStop() {
        isStarted = false
        // «قفل خودکار» starts counting now, natively: Dart may not get to run
        // again before the window is over.
        com.example.communication_super_app.security.AppLockSession.backgrounded(applicationContext)
        android.util.Log.d("CallUi", "MainActivity.onStop")
        // Left the call screen with the phone still ringing — put the
        // notification back so the call stays reachable.
        CallInCallService.instance?.onCallUiVisible(false)
        super.onStop()
    }

    override fun onResume() {
        super.onResume()
        isResumed = true
        smsHandler?.registerReceiver()
        // Belt and braces for the launcher badge: Dart asks for this too, but a
        // resume that never reaches Dart (the engine still warming, a cold start
        // straight into the call screen) would otherwise leave stale cards —
        // and the badge — up. Cheap: one `activeNotifications` read, and it
        // returns before touching the database when there is nothing posted.
        SmsNotifier.reconcile(applicationContext)
        // A hidden contact's call the post-call sweep missed (the process
        // died first) leaves the system call log here at the latest.
        HiddenCallLog.sweepAsync(applicationContext, full = false)
        syncLockScreenVisibility()
        // Re-assert: a keyguard-driven resume can land after the card was
        // posted by an onStop that the call outlived.
        CallInCallService.instance?.onCallUiVisible(true)
        // The call is over and the user is looking at the app again: whatever
        // the system snapshots from here on is the truth, so let it. See
        // [setRecentsSnapshotEnabled].
        if (!CallInCallService.hasLiveCall()) setRecentsSnapshotEnabled(true)
    }

    /**
     * Whether the system may keep a screenshot of this activity for the recent-
     * apps switcher.
     *
     * It is switched **off for the whole of a call**, and that is a bug fix, not
     * a privacy flourish. Android captures a task's thumbnail when the activity
     * stops, and it never refreshes it while the app stays stopped — so both
     * ways a call ends out of sight froze the in-call screen into the switcher:
     *
     *  * the call ends on a locked phone, [showOverLockScreen] hands the screen
     *    back with `moveTaskToBack`, and the snapshot is taken **during** the
     *    beat Flutter deliberately lingers on the ended call before popping it;
     *  * the user goes to the home screen mid-call and the call ends behind
     *    their back, leaving a thumbnail of a conversation that is long over.
     *
     * Either way the switcher then showed «هم‌رسان» apparently still in a call,
     * and tapping it opened the ordinary app — the card was lying about the
     * state of the phone. With no screenshot the system draws the task's own
     * icon and label instead, which says nothing untrue. [onResume] turns it
     * back on once no call is left, so ordinary recents behaviour returns the
     * moment the user opens the app again.
     */
    private fun setRecentsSnapshotEnabled(enabled: Boolean) {
        if (recentsSnapshotEnabled == enabled) return
        recentsSnapshotEnabled = enabled
        try {
            setRecentsScreenshotEnabled(enabled)
        } catch (e: Throwable) {
            android.util.Log.w("CallUi", "setRecentsScreenshotEnabled failed: ${e.message}")
        }
    }

    override fun onPause() {
        isResumed = false
        super.onPause()
    }

    /**
     * Turns "show over the lock screen" on while a call exists and off again
     * once it is gone.
     *
     * It is deliberately NOT a manifest attribute: the app holds a PIN/pattern
     * lock, so it must sit over the keyguard only for calls, never for the
     * inbox. The screen is also woken and kept on — a ringing call that leaves
     * the display asleep is unanswerable.
     */
    fun syncLockScreenVisibility() {
        showOverLockScreen(CallInCallService.hasLiveCall())
    }

    /**
     * The call screen was put away (back / «کوچک کردن») while this activity
     * sits over a locked keyguard: go back to the lock screen.
     *
     * The window may show over the keyguard because a *call* is up, and only
     * the call screens are meant to be seen there. With the call route gone,
     * what is left on screen is the app itself — the inbox, on a locked phone.
     * Google Phone returns to the lock screen at this point, and the call
     * stays reachable from the lock-screen card.
     */
    fun yieldToKeyguard() {
        runOnUiThread {
            val keyguard =
                getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
            if (overLockScreen && keyguard.isKeyguardLocked) moveTaskToBack(true)
        }
    }

    fun showOverLockScreen(show: Boolean) {
        runOnUiThread {
            val keyguard =
                getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
            // A call is up: stop the recent-apps switcher from keeping a
            // picture of it. Done here — before `moveTaskToBack` below can ever
            // run for this call — because that is one of the two moments the
            // stale thumbnail is captured, and deliberately NOT undone when the
            // call ends, since turning it back on there would let exactly that
            // capture happen. [onResume] restores it. See
            // [setRecentsSnapshotEnabled].
            if (show) setRecentsSnapshotEnabled(false)
            // Call ended while the phone is still locked: hand the screen back
            // to the keyguard *first*. Only clearing the flags leaves this
            // activity on top for a frame or two, which showed a flash of the
            // app's normal UI (inbox/dialer) over the lock screen.
            //
            // GATED ON [overLockScreen], and that gate is the whole point: this
            // runs from `onCreate`/`onResume` too, and waking a locked phone
            // resumes the foreground activity *behind* the keyguard. Without
            // the gate, every screen-on with this app in front hit
            // `moveTaskToBack` — so unlocking the phone landed on the home
            // screen and the app looked as if it had closed itself, losing
            // whatever the user was reading. Only a call that actually put
            // this activity over the keyguard may hand the screen back.
            if (!show && overLockScreen && keyguard.isKeyguardLocked) {
                moveTaskToBack(true)
            }
            overLockScreen = show
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                setShowWhenLocked(show)
                setTurnScreenOn(show)
            }
            // Pre-27 equivalents (deprecated after, so only set there).
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O_MR1) {
                val legacy = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
                if (show) window.addFlags(legacy) else window.clearFlags(legacy)
            }
            // KEEP_SCREEN_ON only while a call is RINGING — a call the user
            // cannot see is a call they cannot answer. It must NOT span the
            // whole call: it holds a screen-bright wake lock, so the display
            // stayed lit against the ear for the entire conversation and «پایان»
            // / «بی‌صدا» sat exactly where a cheek lands. Once answered the
            // proximity sensor owns the display (see ProximityGate), which is
            // also what Google Phone does.
            val keepOn = show && CallInCallService.hasRingingCall()
            val keepFlag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
            if (keepOn) window.addFlags(keepFlag) else window.clearFlags(keepFlag)
            // An *insecure* keyguard (swipe only) still covers the window, so
            // ask for it to be taken down. A secure one is left alone: the call
            // UI is meant to show over it without unlocking the phone.
            if (show) {
                val keyguard =
                    getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
                if (!keyguard.isKeyguardSecure && keyguard.isKeyguardLocked) {
                    keyguard.requestDismissKeyguard(this, null)
                }
            }
        }
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        smsHandler?.dispose()
        smsHandler = null
        callHandler = null
        callLogSyncHandler?.dispose()
        callLogSyncHandler = null
        contactExtrasHandler = null
        simHandler?.dispose()
        simHandler = null
        simContactsHandler = null
        locationHandler = null
        secureVaultHandler?.dispose()
        secureVaultHandler = null
        smsCryptoHandler?.dispose()
        smsCryptoHandler = null
        keyFilePicker = null
        contactFileHandler = null
        callReminderHandler?.dispose()
        callReminderHandler = null
        appLockHandler?.dispose()
        appLockHandler = null
        // The Dart session dies with the engine; the next one starts locked.
        com.example.communication_super_app.security.AppLockSession.locked(applicationContext)
        // The engine is going away: the alarm receiver must go back to delivering
        // scheduled messages natively.
        ScheduledSmsChannel.channel = null
        super.onDestroy()
    }
}
