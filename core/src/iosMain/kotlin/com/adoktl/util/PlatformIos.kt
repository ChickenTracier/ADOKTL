package com.adoktl.util

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.updateAndGet
import platform.Foundation.NSDate
import platform.Foundation.timeIntervalSince1970

actual fun currentTimeMillis(): Long = (NSDate().timeIntervalSince1970 * 1000).toLong()

object IosHttp {
    lateinit var get: (String, Map<String, String>) -> String?
}

actual fun httpGetText(url: String, headers: Map<String, String>): String =
    IosHttp.get(url, headers) ?: error("iOS HTTP request failed")

actual fun availableParallelism(): Int = 1

actual fun runParallelWorkers(workerCount: Int, block: (workerIndex: Int) -> Unit) {
    for (i in 0 until workerCount.coerceAtLeast(1)) {
        block(i)
    }
}

actual class AtomicCounter actual constructor(initial: Int) {
    private val value = MutableStateFlow(initial)
    actual fun get(): Int = value.value
    actual fun incrementAndGet(): Int = addAndGet(1)
    actual fun addAndGet(delta: Int): Int = value.updateAndGet { it + delta }
}

actual class MonotonicProgress actual constructor(
    private val total: Int,
    private val callback: (done: Int, total: Int) -> Unit
) {
    private var done: Int = 0

    actual fun add(delta: Int) {
        if (delta <= 0) return
        val next = (done + delta).coerceAtMost(total)
        if (next > done) {
            done = next
            callback(done, total)
        }
    }

    actual fun finish() {
        done = total
        callback(done, total)
    }
}
