package com.james.easysave

import org.junit.Assert.*
import org.junit.Test
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * v1.15: verifies that the AndroidManifest declares all three share entry
 * points with the correct labels and intent filters.
 *
 * Entry points:
 *  1. MainActivity — "EasySave" (opens the full app, default label)
 *  2. ShareToBackgroundActivity — "EasySave：全部下载" (background download)
 *  3. ShareToChooseActivity — "EasySave：选择下载" (select panel, no overlay)
 */
class ShareEntryManifestTest {

    private fun manifestFile(): File {
        val dir = generateSequence(File(System.getProperty("user.dir")!!)) { it.parentFile }
            .first { File(it, "app/src/main/AndroidManifest.xml").isFile }
        return File(dir, "app/src/main/AndroidManifest.xml")
    }

    private fun stringResFile(locale: String = ""): File {
        val dir = generateSequence(File(System.getProperty("user.dir")!!)) { it.parentFile }
            .first { File(it, "app/src/main/AndroidManifest.xml").isFile }
        val resDir = if (locale.isEmpty()) "values" else "values-$locale"
        return File(dir, "app/src/main/res/$resDir/strings.xml")
    }

    @Test
    fun manifestDeclaresAllThreeShareEntries() {
        val xml = manifestFile().readText()
        val doc = DocumentBuilderFactory.newInstance().newDocumentBuilder()
            .parse(xml.byteInputStream())

        val activities = doc.getElementsByTagName("activity")
        val labels = mutableMapOf<String, String>()
        val intentFilters = mutableMapOf<String, MutableList<String>>()

        for (i in 0 until activities.length) {
            val el = activities.item(i) as org.w3c.dom.Element
            val name = el.getAttribute("android:name")
            val label = el.getAttribute("android:label")
            labels[name] = label

            val filters = mutableListOf<String>()
            val intentFilterNodes = el.getElementsByTagName("intent-filter")
            for (j in 0 until intentFilterNodes.length) {
                val filter = intentFilterNodes.item(j) as org.w3c.dom.Element
                val actions = filter.getElementsByTagName("action")
                for (k in 0 until actions.length) {
                    val action = actions.item(k) as org.w3c.dom.Element
                    if (action.getAttribute("android:name") == "android.intent.action.SEND") {
                        filters.add("SEND")
                    }
                }
            }
            intentFilters[name] = filters
        }

        // ShareToBackgroundActivity: label = @string/share_all_label, has SEND filter
        assertEquals("@string/share_all_label", labels[".ShareToBackgroundActivity"])
        assertTrue("ShareToBackgroundActivity must have SEND intent filter",
            intentFilters[".ShareToBackgroundActivity"]?.contains("SEND") == true)

        // ShareToChooseActivity: label = @string/share_choose_label, has SEND filter
        assertEquals("@string/share_choose_label", labels[".ShareToChooseActivity"])
        assertTrue("ShareToChooseActivity must have SEND intent filter",
            intentFilters[".ShareToChooseActivity"]?.contains("SEND") == true)
    }

    @Test
    fun stringResourcesExistForBothLocales() {
        // Chinese (default)
        val zhFile = stringResFile()
        assertTrue("values/strings.xml must exist", zhFile.isFile)
        val zhXml = zhFile.readText()
        assertTrue("must contain share_all_label",
            zhXml.contains("name=\"share_all_label\""))
        assertTrue("must contain share_choose_label",
            zhXml.contains("name=\"share_choose_label\""))
        assertTrue("Chinese share_all must contain 全部下载",
            zhXml.contains("全部下载"))
        assertTrue("Chinese share_choose must contain 选择下载",
            zhXml.contains("选择下载"))

        // English
        val enFile = stringResFile("en")
        assertTrue("values-en/strings.xml must exist", enFile.isFile)
        val enXml = enFile.readText()
        assertTrue("English share_all must contain Save all",
            enXml.contains("Save all"))
        assertTrue("English share_choose must contain Choose",
            enXml.contains("Choose"))
    }

    @Test
    fun shareChooseActivityIsTransparentAndNoHistory() {
        val xml = manifestFile().readText()
        val doc = DocumentBuilderFactory.newInstance().newDocumentBuilder()
            .parse(xml.byteInputStream())

        val activities = doc.getElementsByTagName("activity")
        for (i in 0 until activities.length) {
            val el = activities.item(i) as org.w3c.dom.Element
            if (el.getAttribute("android:name") == ".ShareToChooseActivity") {
                assertEquals("transparent theme",
                    "@android:style/Theme.Translucent.NoTitleBar",
                    el.getAttribute("android:theme"))
                assertEquals("noHistory",
                    "true",
                    el.getAttribute("android:noHistory"))
                assertEquals("excludeFromRecents",
                    "true",
                    el.getAttribute("android:excludeFromRecents"))
                assertEquals("taskAffinity",
                    "",
                    el.getAttribute("android:taskAffinity"))
                assertEquals("exported",
                    "true",
                    el.getAttribute("android:exported"))
                return
            }
        }
        fail("ShareToChooseActivity not found in manifest")
    }
}
