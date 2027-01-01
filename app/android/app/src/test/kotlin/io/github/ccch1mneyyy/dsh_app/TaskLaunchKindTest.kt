package io.github.ccch1mneyyy.dsh_app

import android.content.Intent
import io.github.ccch1mneyyy.dsh_app.notify.ChatNotifier
import org.junit.Assert.assertEquals
import org.junit.Test

class TaskLaunchKindTest {
    @Test fun historyDoesNotCountAsANewNotification() {
        val flags = Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY or Intent.FLAG_ACTIVITY_NEW_TASK
        assertEquals("history", taskLaunchKind(ChatNotifier.ACTION_OPEN, flags))
        assertEquals("sessionAction", taskLaunchKind(ChatNotifier.ACTION_OPEN, Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    @Test fun emitsOnlyFixedLabelsForExternalActions() {
        assertEquals("main", taskLaunchKind(Intent.ACTION_MAIN, 0))
        assertEquals("plain", taskLaunchKind(null, 0))
        assertEquals("other", taskLaunchKind("untrusted\ntext", 0))
    }
}
