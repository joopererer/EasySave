package com.james.easysave

import android.content.Context
import com.tekartik.sqflite.SqflitePlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

/**
 * The app and the background check write through two connections of one
 * plugin. A writer that waits inside SQLite blocks the commit it waits for and
 * fails with SQLITE_BUSY. Waiting briefly and asking again lets it through.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class SqfliteThreadsTest {
    private val plugin = SqflitePlugin().also {
        val field = SqflitePlugin::class.java.getDeclaredField("context")
        field.isAccessible = true
        field.set(it, RuntimeEnvironment.getApplication() as Context)
    }

    private fun send(method: String, vararg args: Pair<String, Any?>): CompletableFuture<Any?> {
        val answer = CompletableFuture<Any?>()
        plugin.onMethodCall(MethodCall(method, mapOf(*args)), object : MethodChannel.Result {
            override fun success(result: Any?) { answer.complete(result) }
            override fun error(code: String, message: String?, details: Any?) {
                answer.complete("error $message")
            }
            override fun notImplemented() { answer.complete("missing") }
        })
        return answer
    }

    private fun CompletableFuture<Any?>.now() = get(20, TimeUnit.SECONDS)

    private fun open(path: String, waitMs: Int): Int {
        val id = (send("openDatabase", "path" to path, "singleInstance" to false).now() as Map<*, *>)["id"] as Int
        send("query", "id" to id, "sql" to "PRAGMA journal_mode=WAL").now()
        send("query", "id" to id, "sql" to "PRAGMA busy_timeout=$waitMs").now()
        return id
    }

    private fun begin(id: Int) =
        send("execute", "id" to id, "sql" to "BEGIN IMMEDIATE", "inTransaction" to true, "transactionId" to null)

    private fun commit(id: Int, transaction: Any?) = send(
        "execute", "id" to id, "sql" to "COMMIT", "inTransaction" to false, "transactionId" to transaction,
    )

    /** Answers of the second writer's attempts, the first of them made before the commit. */
    private fun attempts(waitMs: Int): List<Any?> {
        val file = File.createTempFile("threads", ".db")
        val app = open(file.path, waitMs)
        val check = open(file.path, waitMs)
        val transaction = (begin(app).now() as Map<*, *>)["transactionId"]
        val first = begin(check)
        val commit = commit(app, transaction)
        val answers = mutableListOf(first.now())
        commit.now()
        if (answers.last() !is Map<*, *>) answers += begin(check).now()
        (answers.last() as? Map<*, *>)?.let { commit(check, it["transactionId"]).now() }
        send("closeDatabase", "id" to check).now()
        send("closeDatabase", "id" to app).now()
        file.delete()
        return answers
    }

    @Test
    fun waitingInsideSqliteOutlastsTheCommit_butASecondAttemptSucceeds() {
        for (waitMs in listOf(1500, 100)) {
            val start = System.nanoTime()
            val (first, second) = attempts(waitMs)
            // However long the wait, the commit was queued behind it.
            assertTrue("$first", "locked" in "$first")
            assertTrue("$second", second is Map<*, *>)
            assertTrue((System.nanoTime() - start) / 1_000_000 >= waitMs)
        }
    }

    @Test
    fun aSingleInsertReportsBusyAndWritesOnTheNextAttempt() {
        val file = File.createTempFile("threads", ".db")
        val one = open(file.path, 100)
        val two = open(file.path, 100)
        send("execute", "id" to one, "sql" to "CREATE TABLE t(a)").now()
        val transaction = (begin(one).now() as Map<*, *>)["transactionId"]
        fun insert() = send("insert", "id" to two, "sql" to "INSERT INTO t VALUES(1)").now()
        assertTrue("SQLITE_BUSY" in "${insert()}")
        commit(one, transaction).now()
        assertTrue(insert() is Number)
        val rows = send("query", "id" to one, "sql" to "SELECT COUNT(*) FROM t").now()
        assertTrue("$rows", "rows=[[1]]" in "$rows")
        send("closeDatabase", "id" to two).now()
        send("closeDatabase", "id" to one).now()
        file.delete()
    }
}
