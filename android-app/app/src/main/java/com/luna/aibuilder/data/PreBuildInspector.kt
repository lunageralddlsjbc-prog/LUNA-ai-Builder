package com.luna.aibuilder.data

import org.xmlpull.v1.XmlPullParser
import org.xmlpull.v1.XmlPullParserFactory
import java.io.File
import java.io.StringReader

class PreBuildInspector(private val workspaceRoot: File) {

    private fun vectorXmlForName(name: String): String {
        val n = name.lowercase()
        val pathData = when {
            n.contains("flash") || n.contains("bolt") ->
                "M7,2v11h3v9l7,-12h-4l4,-8z"
            n.contains("night") || n.contains("moon") ->
                "M12,3a9,9 0 1,0 9,9c0,-0.46 -0.04,-0.92 -0.1,-1.36a5.389,5.389 0 0,1 -4.4,2.26 5.403,5.403 0 0,1 -3.14,-9.8c-0.44,-0.06 -0.9,-0.1 -1.36,-0.1z"
            n.contains("shutter") || n.contains("capture") || n.contains("record") ->
                "M12,2C6.48,2 2,6.48 2,12s4.48,10 10,10 10,-4.48 10,-10S17.52,2 12,2z"
            n.contains("flip") || n.contains("switch") || n.contains("rotate") ->
                "M12,6v3l4,-4 -4,-4v3c-4.42,0 -8,3.58 -8,8 0,1.57 0.46,3.03 1.24,4.26L6.7,14.8c-0.45,-0.83 -0.7,-1.79 -0.7,-2.8 0,-3.31 2.69,-6 6,-6zm6.76,1.74L17.3,9.2c0.44,0.84 0.7,1.79 0.7,2.8 0,3.31 -2.69,6 -6,6v-3l-4,4 4,4v-3c4.42,0 8,-3.58 8,-8 0,-1.57 -0.46,-3.03 -1.24,-4.26z"
            n.contains("cam") || n.contains("photo") ->
                "M9,2L7.17,4H4c-1.1,0 -2,0.9 -2,2v12c0,1.1 0.9,2 2,2h16c1.1,0 2,-0.9 2,-2V6c0,-1.1 -0.9,-2 -2,-2h-3.17L15,2H9zm3,15c-2.76,0 -5,-2.24 -5,-5s2.24,-5 5,-5 5,2.24 5,5 -2.24,5 -5,5z"
            n.contains("setting") || n.contains("gear") ->
                "M19.14,12.94c0.04,-0.3 0.06,-0.61 0.06,-0.94 0,-0.32 -0.02,-0.64 -0.07,-0.94l2.03,-1.58a0.49,0.49 0 0,0 0.12,-0.61l-1.92,-3.32a0.488,0.488 0 0,0 -0.59,-0.22l-2.39,0.96c-0.5,-0.38 -1.03,-0.7 -1.62,-0.94L14.4,2.81a0.488,0.488 0 0,0 -0.48,-0.41h-3.84c-0.24,0 -0.43,0.17 -0.47,0.41L9.25,5.35C8.66,5.59 8.12,5.92 7.63,6.29L5.24,5.33c-0.22,-0.08 -0.47,0 -0.59,0.22L2.74,8.87c-0.12,0.21 -0.08,0.47 0.12,0.61l2.03,1.58c-0.05,0.3 -0.09,0.63 -0.09,0.94s0.02,0.64 0.07,0.94l-2.03,1.58a0.49,0.49 0 0,0 -0.12,0.61l1.92,3.32c0.12,0.22 0.37,0.29 0.59,0.22l2.39,-0.96c0.5,0.38 1.03,0.7 1.62,0.94l0.36,2.54c0.05,0.24 0.24,0.41 0.48,0.41h3.84c0.24,0 0.44,-0.17 0.47,-0.41l0.36,-2.54c0.59,-0.24 1.13,-0.56 1.62,-0.94l2.39,0.96c0.22,0.08 0.47,0 0.59,-0.22l1.92,-3.32c0.12,-0.22 0.07,-0.47 -0.12,-0.61l-2.01,-1.58zM12,15.6c-1.98,0 -3.6,-1.62 -3.6,-3.6s1.62,-3.6 3.6,-3.6 3.6,1.62 3.6,3.6 -1.62,3.6 -3.6,3.6z"
            else ->
                "M12,2L14.5,9.5L22,12L14.5,14.5L12,22L9.5,14.5L2,12L9.5,9.5Z"
        }
        return """<?xml version="1.0" encoding="utf-8"?>
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="24dp"
    android:height="24dp"
    android:viewportWidth="24"
    android:viewportHeight="24">
    <path
        android:fillColor="#FFFFFF"
        android:pathData="$pathData" />
</vector>
"""
    }

    private fun isValidXml(xml: String): String? {
        return try {
            val parser = XmlPullParserFactory.newInstance().newPullParser()
            parser.setInput(StringReader(xml.trim()))
            while (parser.next() != XmlPullParser.END_DOCUMENT) { /* parse */ }
            null
        } catch (e: Exception) {
            e.message ?: "Malformed XML"
        }
    }

    fun inspectAndAutoPrepare(): PreBuildReport {
        val autoFixed = mutableListOf<String>()
        val blocking = mutableListOf<String>()

        val manifestFile = File(workspaceRoot, "app/src/main/AndroidManifest.xml")
        if (!manifestFile.exists()) {
            blocking.add("Missing app/src/main/AndroidManifest.xml")
        } else {
            val trimmed = manifestFile.readText().trim()
            if (trimmed != manifestFile.readText()) {
                manifestFile.writeText(trimmed)
                autoFixed.add("Trimmed leading whitespace in AndroidManifest.xml")
            }
            val xmlErr = isValidXml(trimmed)
            if (xmlErr != null) {
                blocking.add("Broken AndroidManifest.xml: $xmlErr")
            }
        }

        // Check all XML files in res/
        val resDir = File(workspaceRoot, "app/src/main/res")
        if (resDir.exists()) {
            resDir.walkTopDown().filter { it.isFile && it.extension == "xml" }.forEach { xmlFile ->
                val raw = xmlFile.readText()
                val trimmed = raw.trim()
                if (trimmed != raw) {
                    xmlFile.writeText(trimmed)
                    autoFixed.add("Trimmed ${xmlFile.name}")
                }
                val err = isValidXml(trimmed)
                if (err != null) blocking.add("Invalid XML in ${xmlFile.name}: $err")
            }
        }

        // Scan Java files for missing R.drawable.*, R.layout.*, R.id.*, brace mismatches, stray >>>
        val javaDir = File(workspaceRoot, "app/src/main/java")
        val javaFiles = if (javaDir.exists()) {
            javaDir.walkTopDown().filter { it.isFile && it.extension == "java" }.toList()
        } else emptyList()

        if (javaFiles.isEmpty()) {
            blocking.add("No .java source files found in app/src/main/java")
        }

        val drawableRegex = Regex("""R\.drawable\.([a-zA-Z0-9_]+)""")
        val layoutRegex = Regex("""R\.layout\.([a-zA-Z0-9_]+)""")

        javaFiles.forEach { jf ->
            val src = jf.readText()

            // Auto-create any missing R.drawable.<name> as valid Vector Drawable XML
            drawableRegex.findAll(src).map { it.groupValues[1] }.distinct().forEach { resName ->
                val validName = resName.lowercase().replace(Regex("[^a-z0-9_]"), "_")
                val targetXml = File(workspaceRoot, "app/src/main/res/drawable/$validName.xml")
                val targetPng = File(workspaceRoot, "app/src/main/res/drawable/$validName.png")
                val targetNodpi = File(workspaceRoot, "app/src/main/res/drawable-nodpi/$validName.png")
                if (!targetXml.exists() && !targetPng.exists() && !targetNodpi.exists()) {
                    targetXml.parentFile?.mkdirs()
                    targetXml.writeText(vectorXmlForName(validName))
                    autoFixed.add("Generated missing vector icon res/drawable/$validName.xml")
                }
            }

            // Detect missing R.layout.*
            layoutRegex.findAll(src).map { it.groupValues[1] }.distinct().forEach { layName ->
                val layFile = File(workspaceRoot, "app/src/main/res/layout/$layName.xml")
                if (!layFile.exists()) {
                    blocking.add("${jf.name} references missing R.layout.$layName (use programmatic Views instead)")
                }
            }

            // Check balanced braces (outside strings/comments rough check)
            val opens = src.count { it == '{' }
            val closes = src.count { it == '}' }
            if (opens != closes) {
                blocking.add("${jf.name} has unbalanced braces ($opens '{' vs $closes '}'), likely truncated generation")
            }

            if (src.lines().any { it.trim() == ">>>" || it.trim() == "<<<" }) {
                val cleaned = src.lines()
                    .filterNot { val t = it.trim(); t == ">>>" || t == "<<<" || t.startsWith("```") }
                    .joinToString("\n")
                jf.writeText(cleaned)
                autoFixed.add("Cleaned stray patch markers from ${jf.name}")
            }
        }

        return PreBuildReport(
            passed = blocking.isEmpty(),
            autoFixedItems = autoFixed,
            blockingIssues = blocking
        )
    }
}
