package com.adoktl.settings

import platform.Foundation.NSUserDefaults

actual object SettingsStore {
    private const val KEY = "adoktl.settings"

    actual fun load(): AppSettings {
        val raw = NSUserDefaults.standardUserDefaults.stringForKey(KEY) ?: return AppSettings.DEFAULT
        return AppSettingsCodec.decodeOrDefault(raw)
    }

    actual fun save(settings: AppSettings) {
        NSUserDefaults.standardUserDefaults.setObject(AppSettingsCodec.encode(settings), forKey = KEY)
    }
}
