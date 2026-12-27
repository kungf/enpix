package com.seephoto.see_photo

import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Keepalive channel — see lib/services/background/backup_keepalive.dart.
        // "start" launches the backup foreground service that keeps the
        // process (and the running backup) alive in the background.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "enpix/keepalive",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    BackupForegroundService.start(this)
                    result.success(null)
                }
                "stop" -> {
                    BackupForegroundService.stop(this)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        // Battery channel — see lib/services/power/battery_probe.dart.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "enpix/battery",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "isCharging" -> {
                    val intent = registerReceiver(
                        null,
                        IntentFilter(Intent.ACTION_BATTERY_CHANGED),
                    )
                    val status = intent?.getIntExtra(
                        BatteryManager.EXTRA_STATUS,
                        -1,
                    ) ?: -1
                    val unknown = intent == null ||
                        status == -1 ||
                        status == BatteryManager.BATTERY_STATUS_UNKNOWN
                    // Unknown fails open so charge-only never blocks forever.
                    result.success(
                        unknown ||
                            status == BatteryManager.BATTERY_STATUS_CHARGING ||
                            status == BatteryManager.BATTERY_STATUS_FULL,
                    )
                }
                else -> result.notImplemented()
            }
        }
    }
}
