package com.tayseer.tandem

import android.Manifest
import android.annotation.SuppressLint
import android.content.ComponentName
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Message
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay

private val light = lightColorScheme(primary = Color(0xFF123C39), onPrimary = Color(0xFFF4EFE4), background = Color(0xFFF1F4F2), surface = Color.White,
    onBackground = Color(0xFF14211F), onSurface = Color(0xFF14211F), onSurfaceVariant = Color(0xFF566562), tertiary = Color(0xFFB4531B), outlineVariant = Color(0xFFDCE3E0))
private val dark = darkColorScheme(primary = Color(0xFFFF9B62), onPrimary = Color(0xFF2B1405), background = Color(0xFF0C1716), surface = Color(0xFF152422),
    onBackground = Color(0xFFE6ECEA), onSurface = Color(0xFFE6ECEA), onSurfaceVariant = Color(0xFF9DAEAA), tertiary = Color(0xFFFF9B62), outlineVariant = Color(0xFF263A37))

class MainActivity : ComponentActivity() {
    private val resumes = mutableIntStateOf(0)
    private val ask = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { resumes.intValue++; LinkService.live?.watchContacts(); Hub.broadcast(Hub.status()) }

    private val basics = buildList {
        add(Manifest.permission.READ_PHONE_STATE); add(Manifest.permission.READ_CALL_LOG); add(Manifest.permission.READ_CONTACTS)
        add(Manifest.permission.ANSWER_PHONE_CALLS); add(Manifest.permission.CALL_PHONE); add(Manifest.permission.RECORD_AUDIO)
        if (Build.VERSION.SDK_INT >= 33) add(Manifest.permission.POST_NOTIFICATIONS)
    }

    private val messages = listOf(Manifest.permission.READ_SMS, Manifest.permission.SEND_SMS)

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        Hub.init(this); LinkService.start(this)
        enableEdgeToEdge()
        setContent { MaterialTheme(if (isSystemInDarkTheme()) dark else light) { Screen() } }
    }

    override fun onResume() { super.onResume(); Hub.isForeground = true; resumes.intValue++; LinkService.start(this) }
    override fun onPause() { super.onPause(); Hub.isForeground = false }

    private fun open(action: String, uri: Uri? = null) = runCatching { startActivity(Intent(action, uri)) }

    @SuppressLint("BatteryLife")
    @Composable private fun Screen() {
        val ui by Hub.ui.collectAsState()
        val tick by resumes
        var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
        LaunchedEffect(ui.pairingUntil) { while (true) { now = System.currentTimeMillis(); delay(1000) } }
        val pairing = ui.pairingUntil > now

        Column(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background).safeDrawingPadding()
            .verticalScroll(rememberScrollState()).padding(20.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
            Text("Tandem", fontSize = 32.sp, fontWeight = FontWeight.Bold, color = MaterialTheme.colorScheme.onBackground)

            Panel {
                val on = ui.macs.filter { it.id in ui.online }
                Text(when {
                    pairing -> "Waiting for your Mac"
                    ui.mirroring -> "Showing this screen on your Mac"
                    on.isNotEmpty() -> "Connected to ${on.joinToString { it.name }}"
                    ui.macs.isEmpty() -> "Pair your Mac"
                    else -> "Looking for your Mac"
                }, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
                Text(when {
                    pairing -> "Open Tandem on the Mac and click this phone. Both need the same Wi-Fi."
                    ui.macs.isEmpty() -> "Open Tandem on both, then tap the button."
                    on.isEmpty() -> "It connects by itself when Tandem is open on the Mac and both are on the same Wi-Fi."
                    else -> "Calls, notifications and files now reach your Mac."
                }, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.height(4.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    if (ui.mirroring) Button({ LinkService.live?.stopMirror("stopped") }) { Text("Stop mirroring") }
                    if (pairing) OutlinedButton({ Hub.openPairing(false) }) { Text("Cancel") }
                    else if (ui.macs.isEmpty()) Button({ Hub.openPairing(true) }) { Text("Pair a Mac") }
                    else OutlinedButton({ Hub.openPairing(true) }) { Text("Pair another Mac") }
                }
            }

            Text("What your Mac can do", fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onBackground, modifier = Modifier.padding(top = 8.dp))
            val rows = remember(tick, ui) { permissions() }
            Panel(0) {
                rows.forEachIndexed { i, r ->
                    if (i > 0) HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant, modifier = Modifier.padding(start = 56.dp))
                    PermissionRow(r)
                }
            }

            if (Hub.isXiaomi) Panel {
                Text("Two more settings on Xiaomi", fontWeight = FontWeight.SemiBold)
                Text("Turn on Autostart so Tandem survives a restart, and allow “Display pop-up windows while running in the background” so your Mac can start mirroring.",
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    OutlinedButton({ runCatching { startActivity(Intent().setComponent(ComponentName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"))) }
                        .onFailure { appInfo() } }) { Text("Autostart") }
                    OutlinedButton({ runCatching { startActivity(Intent("miui.intent.action.APP_PERM_EDITOR").putExtra("extra_pkgname", packageName)) }
                        .onFailure { appInfo() } }) { Text("Pop-ups") }
                }
            }

            if (ui.macs.isNotEmpty()) {
                Text("Paired Macs", fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onBackground, modifier = Modifier.padding(top = 8.dp))
                Panel(0) {
                    ui.macs.forEach { m ->
                        Row(Modifier.fillMaxWidth().padding(start = 18.dp, end = 8.dp, top = 6.dp, bottom = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                            Column(Modifier.weight(1f)) {
                                Text(m.name, fontWeight = FontWeight.Medium)
                                Text(if (m.id in ui.online) "Connected" else "Not connected", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            TextButton({ Hub.forget(m.id) }) { Text("Unpair", color = MaterialTheme.colorScheme.tertiary) }
                        }
                    }
                }
            }
        }

        ui.prompt?.let { p ->
            var waiting by remember(p) { mutableStateOf(false) }
            AlertDialog(onDismissRequest = {}, title = { Text("Pair with ${p.name}?") },
                text = {
                    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        Text(p.code.chunked(3).joinToString(" "), fontSize = 40.sp, fontWeight = FontWeight.SemiBold, fontFamily = FontFamily.Monospace)
                        Text(if (waiting) "Now confirm on the Mac." else "Check that your Mac shows the same number.")
                    }
                },
                confirmButton = { Button({ waiting = true; p.answer(true) }, enabled = !waiting) { Text("It matches") } },
                dismissButton = { TextButton({ p.answer(false); Hub.showPairing(null) }) { Text("Cancel") } })
        }
    }

    private class Perm(val icon: ImageVector, val title: String, val detail: String, val on: Boolean, val fix: () -> Unit)

    private fun appInfo() { open(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")) }

    @SuppressLint("BatteryLife")
    private fun permissions() = listOf(
        Perm(Icons.Rounded.Call, "Calls, contacts and sound", "Answer, decline and dial from the Mac", basics.all { Hub.has(it) }) {
            // After two refusals Android stops asking, so fall back to the settings page.
            if (Hub.store.prefs.getBoolean("asked", false) && basics.none { !Hub.has(it) && shouldShowRequestPermissionRationale(it) }) appInfo()
            else { Hub.store.prefs.edit().putBoolean("asked", true).apply(); ask.launch(basics.toTypedArray()) }
        },
        Perm(Icons.AutoMirrored.Rounded.Message, "Messages", "Read and send texts from the Mac", messages.all { Hub.has(it) }) {
            if (Hub.store.prefs.getBoolean("askedTexts", false) && messages.none { !Hub.has(it) && shouldShowRequestPermissionRationale(it) }) appInfo()
            else { Hub.store.prefs.edit().putBoolean("askedTexts", true).apply(); ask.launch(messages.toTypedArray()) }
        },
        Perm(Icons.Rounded.TouchApp, "Mouse and keyboard", if (ControlService.live != null) "The Mac can tap and type while mirroring" else "Turn on Tandem in Accessibility. If it's greyed out, open App info, then ⋮, then Allow restricted settings",
            ControlService.live != null) { open(Settings.ACTION_ACCESSIBILITY_SETTINGS) },
        Perm(Icons.Rounded.Notifications, "Notifications", "Read and reply from the Mac", NotifyService.live != null) { open(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS) },
        Perm(Icons.Rounded.BatteryFull, "Stay connected", "Keep the link alive with the screen off", getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName)) {
            open(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName"))
        },
    )

    @Composable private fun PermissionRow(p: Perm) = Row(
        Modifier.fillMaxWidth().clickable(enabled = !p.on, onClick = p.fix).padding(horizontal = 18.dp, vertical = 14.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(p.icon, null, tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(22.dp))
        Column(Modifier.weight(1f).padding(horizontal = 16.dp)) {
            Text(p.title, fontWeight = FontWeight.Medium)
            Text(p.detail, fontSize = 13.sp, lineHeight = 18.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (p.on) Icon(Icons.Rounded.Check, "On", tint = MaterialTheme.colorScheme.primary)
        else Text("Turn on", fontWeight = FontWeight.SemiBold, fontSize = 14.sp, color = MaterialTheme.colorScheme.tertiary)
    }

    @Composable private fun Panel(pad: Int = 20, content: @Composable ColumnScope.() -> Unit) = CompositionLocalProvider(LocalContentColor provides MaterialTheme.colorScheme.onSurface) {
        Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(20.dp)).background(MaterialTheme.colorScheme.surface).padding(pad.dp),
            verticalArrangement = Arrangement.spacedBy(if (pad == 0) 0.dp else 8.dp), content = content)
    }
}
