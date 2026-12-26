package com.adoktl.ui.i18n

import platform.Foundation.NSLocale
import platform.Foundation.preferredLanguages

actual fun systemLanguageTag(): String = NSLocale.preferredLanguages.firstOrNull() as? String ?: "en"

actual fun languageNativeDisplayName(languageTag: String): String =
    NSLocale(localeIdentifier = languageTag).localizedStringForLocaleIdentifier(languageTag) ?: languageTag
