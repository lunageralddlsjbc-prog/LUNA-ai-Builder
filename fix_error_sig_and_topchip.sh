#!/usr/bin/env bash
set -e

if ! grep -q "warmupOfflineModelIfPresent" android-app/app/src/main/java/com/luna/aibuilder/data/LunaSessionManager.kt; then
  sed -i 's/init {/init {\n        Thread { router.warmupOfflineModelIfPresent() }.start()/' android-app/app/src/main/java/com/luna/aibuilder/data/LunaSessionManager.kt
fi

if ! grep -q "Modifier.size(36.dp)" android-app/app/src/main/java/com/luna/aibuilder/ui/LunaScreen.kt; then
  sed -i 's/IconButton(onClick = { showBackupDialog = true })/IconButton(onClick = { showBackupDialog = true }, modifier = Modifier.size(36.dp))/' android-app/app/src/main/java/com/luna/aibuilder/ui/LunaScreen.kt
  sed -i 's/IconButton(onClick = onClearChat)/IconButton(onClick = onClearChat, modifier = Modifier.size(36.dp))/' android-app/app/src/main/java/com/luna/aibuilder/ui/LunaScreen.kt
  sed -i 's/IconButton(onClick = { selectedTab = if (selectedTab == 0) 1 else 0 })/IconButton(onClick = { selectedTab = if (selectedTab == 0) 1 else 0 }, modifier = Modifier.size(36.dp))/' android-app/app/src/main/java/com/luna/aibuilder/ui/LunaScreen.kt
  sed -i 's/IconButton(onClick = { showAboutDialog = true })/IconButton(onClick = { showAboutDialog = true }, modifier = Modifier.size(36.dp))/' android-app/app/src/main/java/com/luna/aibuilder/ui/LunaScreen.kt
fi

awk '
/fun formatReadableError/ { skip=1 }
skip && /^    \}$/ {
  print "    fun formatReadableError(raw: String): String {"
  print "        val lines = raw.lines().map { it.trim() }.filter { it.isNotEmpty() }"
  print "        val lineLoc = lines.firstOrNull { it.contains(\"at line \") }"
  print "        val reason = lines.firstOrNull {"
  print "            !it.startsWith(\"Java compile error\") &&"
  print "            !it.startsWith(\"ERROR in\") &&"
  print "            !it.startsWith(\"---\") &&"
  print "            !it.startsWith(\"^^^\") &&"
  print "            (it.contains(\"cannot be resolved\") ||"
  print "             it.contains(\"not applicable\") ||"
  print "             it.contains(\"Syntax error\") ||"
  print "             it.contains(\"incompatible types\") ||"
  print "             it.contains(\"Unhandled exception\") ||"
  print "             it.contains(\"error:\"))"
  print "        }"
  print "        val hint = when {"
  print "            raw.contains(\"not applicable for the arguments (GradientDrawable)\") ->"
  print "                \"A GradientDrawable was passed to addView() instead of wrapping it in a View.\""
  print "            raw.contains(\"cannot be resolved or is not a field\") ->"
  print "                \"A missing resource or field name was referenced.\""
  print "            raw.contains(\"Syntax error\") ->"
  print "                \"There is an incomplete statement or syntax typo in Java.\""
  print "            raw.contains(\"cannot be resolved to a type\") ->"
  print "                \"An unknown class or missing Android SDK import was used.\""
  print "            raw.contains(\"aapt2\") ->"
  print "                \"Android resource or AndroidManifest.xml packaging failed.\""
  print "            else -> \"Java compilation encountered an issue.\""
  print "        }"
  print "        val detail = listOfNotNull("
  print "            lineLoc?.substringAfter(\"MainActivity.java \")?.trim(),"
  print "            reason"
  print "        ).joinToString(\" — \")"
  print "        return if (detail.isNotEmpty()) \"$hint\\n$detail\" else hint"
  print "    }"
  skip=0; next
}
!skip { print }
' android-app/app/src/main/java/com/luna/aibuilder/data/LocalApkCompiler.kt > ./lac.tmp
mv ./lac.tmp android-app/app/src/main/java/com/luna/aibuilder/data/LocalApkCompiler.kt

awk '
/val errorSig = rawBuildError\.lines\(\)\.firstOrNull/ { skip_sig=1 }
skip_sig && /rawBuildError\.take\(120\)/ {
  print "            val errLines = rawBuildError.lines().map { it.trim() }"
  print "            val errorReason = errLines.firstOrNull {"
  print "                !it.startsWith(\"Java compile error\") &&"
  print "                !it.startsWith(\"ERROR in\") &&"
  print "                !it.startsWith(\"---\") &&"
  print "                !it.startsWith(\"^^^\") &&"
  print "                (it.contains(\"cannot be resolved\") ||"
  print "                 it.contains(\"not applicable\") ||"
  print "                 it.contains(\"Syntax error\") ||"
  print "                 it.contains(\"incompatible types\") ||"
  print "                 it.contains(\"Unhandled exception\") ||"
  print "                 it.contains(\"Pre-build\"))"
  print "            }"
  print "            val errorLoc = errLines.firstOrNull { it.contains(\"at line \") }"
  print "            val errorSig = \"${errorLoc ?: \"\"}|${errorReason ?: rawBuildError.take(150)}\""
  skip_sig=0; next
}
/currentPrompt =/ { skip_pr=1 }
skip_pr && /rawBuildError\.take\(750\)/ {
  print "            val drawableHint = if (rawBuildError.contains(\"GradientDrawable\")) {"
  print "                \"HINT: Never pass GradientDrawable to addView(). Use: View box = new View(this); box.setBackground(drawable); parent.addView(box);\\n\""
  print "            } else \"\""
  print "            currentPrompt ="
  print "                drawableHint +"
  print "                \"Fix this exact issue in MainActivity.java while preserving all existing features. \" +"
  print "                \"Use ONLY programmatic Android Views (FrameLayout, LinearLayout, TextView, Button, ImageView). \" +"
  print "                \"NEVER use R.layout, R.id, or androidx:\\n${rawBuildError.take(800)}\""
  skip_pr=0; next
}
!skip_sig && !skip_pr { print }
' android-app/app/src/main/java/com/luna/aibuilder/service/LunaBuildService.kt > ./lbs.tmp
mv ./lbs.tmp android-app/app/src/main/java/com/luna/aibuilder/service/LunaBuildService.kt

echo "All fixes applied cleanly!"
