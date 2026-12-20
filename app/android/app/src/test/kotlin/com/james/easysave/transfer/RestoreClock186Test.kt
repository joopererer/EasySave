package com.james.easysave.transfer

import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.json.JSONObject

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RestoreClock186Test {
    @Test fun restoreOrderSurvivesMetadataRoundTripWithoutMillisecondRounding() {
        val micros = 1700000000000007L
        val source = DriveRestoreSource("file", "x:p#1:main", "account", "a".repeat(32),
            42, "a.jpg", 1700000000000L, restoreStartedAtMicros = micros)
        val payload = JSONObject(source.toJson().toString())
        assertEquals(micros, DriveRestoreSource.fromJson(payload).restoreStartedAtMicros)
        payload.remove("restoreStartedAtMicros")
        assertNull(DriveRestoreSource.fromJson(payload).restoreStartedAtMicros)
    }
}
