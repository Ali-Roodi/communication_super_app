package com.example.communication_super_app

import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.telephony.SmsManager
import android.telephony.TelephonyManager
import android.util.Log

/**
 * Handles `ACTION_RESPOND_VIA_MESSAGE` — fired when the user rejects an
 * incoming call with a quick text reply. Declaring this service is required
 * for the default-SMS-app role; implementing it keeps "reject with message"
 * working while this app holds the role.
 */
class HeadlessSmsSendService : Service() {
    companion object {
        private const val TAG = "HeadlessSmsSend"
        private val supportedSchemes = setOf("sms", "smsto", "mms", "mmsto")
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            if (intent?.action != TelephonyManager.ACTION_RESPOND_VIA_MESSAGE) return START_NOT_STICKY
            val destination = intent.data ?: return START_NOT_STICKY
            if (destination.scheme !in supportedSchemes) return START_NOT_STICKY
            val text = intent.getStringExtra(Intent.EXTRA_TEXT)
            val recipient = destination.schemeSpecificPart
            if (!text.isNullOrBlank() && !recipient.isNullOrBlank() &&
                NumberLists.allows(this, recipient, NumberListRules.Channel.SMS_OUT)
            ) {
                @Suppress("DEPRECATION")
                val smsManager = SmsManager.getDefault()
                smsManager.sendTextMessage(recipient, null, text, null, null)
                Log.d(TAG, "Respond-via-message sent")
            }
        } catch (e: Exception) {
            Log.e(TAG, "Respond-via-message failed: ${e.message}", e)
        } finally {
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }

}
