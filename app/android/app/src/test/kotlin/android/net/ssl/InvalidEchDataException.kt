package android.net.ssl

/**
 * Test-only stub for an API 36 framework class.
 *
 * OkHttp 5.5.1 references `android.net.ssl.InvalidEchDataException` while
 * constructing its Android platform (`Android10Platform.<init>`). Robolectric
 * 4.14.1 ships android-all up to API 35, so building an `OkHttpClient` inside a
 * unit test throws `NoClassDefFoundError` before any production code runs.
 * Declaring the class in the test source set keeps the real Android platform
 * detection path intact without touching production code.
 */
class InvalidEchDataException(message: String?) : javax.net.ssl.SSLException(message)
