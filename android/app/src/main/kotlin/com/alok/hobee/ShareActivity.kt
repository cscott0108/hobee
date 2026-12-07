package com.alok.hobee

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/**
 * Share → Hobees. Android would start the share target inside the sharing app's task, which would be a second
 * Hobees next to the one already open. This invisible step hands the shared text to the one Hobees window (its
 * own task) and closes. The link opens there only after the app lock is passed.
 */
class ShareActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val text = intent?.getStringExtra(Intent.EXTRA_TEXT)
        if (intent?.action == Intent.ACTION_SEND && !text.isNullOrBlank()) {
            startActivity(
                Intent(this, MainActivity::class.java)
                    .setAction(Intent.ACTION_SEND)
                    .setType("text/plain")
                    .putExtra(Intent.EXTRA_TEXT, text.take(2000))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            )
        }
        finish()
    }
}
