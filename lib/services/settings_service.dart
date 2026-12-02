/// Settings service for storing API keys locally
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/models/quiet_window.dart';
import '../transcription/model_catalog.dart';
import 'llm_endpoint.dart' as llm_endpoint;
import 'secret_store.dart';

class SettingsService {
  static SharedPreferences? _prefs;

  static const String _deepgramApiKeyKey = 'deepgram_api_key';
  static const String _openaiApiKeyKey = 'openai_api_key';
  static const String _geminiApiKeyKey = 'gemini_api_key';
  static const String _secureKeysMigratedKey = 'secure_keys_migrated';

  /// In-memory cache of the secrets, loaded from [_secretStore] at
  /// [init] time so the synchronous getters below can keep working without
  /// changing their signatures (12+ call sites across lib/ read them
  /// synchronously).
  static final Map<String, String> _secrets = {};
  static SecretStore? _secretStore;

  /// Loads settings and secrets. [secretStore] is injectable for tests; in
  /// production a real [SecureStorageSecretStore] is used.
  ///
  /// All secret-store IO is wrapped in try/catch: a unit-test host without
  /// the plugin, or a device with a broken keystore, must not prevent the
  /// app from booting. On failure we log and continue with an empty secret
  /// cache, and we skip the one-time migration below so legacy plaintext
  /// values are not deleted before we have proven we can write their secure
  /// replacement.
  static Future<void> init({SecretStore? secretStore}) async {
    _prefs = await SharedPreferences.getInstance();
    _secrets.clear();
    _secretStore = secretStore ?? SecureStorageSecretStore();

    bool loadedOk = true;
    try {
      final openai = await _secretStore!.read(_openaiApiKeyKey);
      if (openai != null && openai.isNotEmpty) {
        _secrets[_openaiApiKeyKey] = openai;
      }
      final gemini = await _secretStore!.read(_geminiApiKeyKey);
      if (gemini != null && gemini.isNotEmpty) {
        _secrets[_geminiApiKeyKey] = gemini;
      }
    } catch (e) {
      loadedOk = false;
      debugPrint('SettingsService: failed to load secrets from secure storage: $e');
    }

    if (loadedOk) {
      await _migrateLegacyKeysIfNeeded();
    }
  }

  /// One-time migration of the plaintext API keys that used to live in
  /// SharedPreferences into [_secretStore]. Guarded by [_secureKeysMigratedKey]
  /// so it only ever runs once it has succeeded.
  static Future<void> _migrateLegacyKeysIfNeeded() async {
    if (prefs.getBool(_secureKeysMigratedKey) ?? false) {
      return;
    }

    try {
      for (final key in [_openaiApiKeyKey, _geminiApiKeyKey]) {
        final hasSecure = (_secrets[key] ?? '').isNotEmpty;
        final legacy = prefs.getString(key) ?? '';
        if (!hasSecure && legacy.isNotEmpty) {
          await _secretStore!.write(key, legacy);
          _secrets[key] = legacy;
        }
      }
    } catch (e) {
      debugPrint('SettingsService: migration to secure storage failed, will retry on next launch: $e');
      return;
    }

    await prefs.remove(_deepgramApiKeyKey);
    await prefs.remove(_openaiApiKeyKey);
    await prefs.remove(_geminiApiKeyKey);
    await prefs.setBool(_secureKeysMigratedKey, true);
  }

  /// Whether the legacy-plaintext-to-secure-storage migration has completed.
  static bool get secureKeysMigrated => prefs.getBool(_secureKeysMigratedKey) ?? false;

  static SharedPreferences get prefs {
    if (_prefs == null) {
      throw Exception('SettingsService not initialized. Call init() first.');
    }
    return _prefs!;
  }

  static SecretStore get _store {
    if (_secretStore == null) {
      throw Exception('SettingsService not initialized. Call init() first.');
    }
    return _secretStore!;
  }

  /// Updates the cache immediately (so the setter stays synchronous) and
  /// fires the secure-store write without awaiting it.
  ///
  /// A failed write is logged and otherwise swallowed. Nothing retries it:
  /// [init] only reads, so the value stays usable for the rest of this
  /// session and is then silently gone on the next launch. That is the
  /// accepted trade-off for keeping the setter synchronous — surfacing the
  /// failure in the settings UI is left as follow-up work.
  static void _setSecret(String key, String value) {
    if (value.isEmpty) {
      _secrets.remove(key);
      _store.delete(key).catchError((Object e) {
        debugPrint('SettingsService: failed to delete secret "$key": $e');
      });
    } else {
      _secrets[key] = value;
      _store.write(key, value).catchError((Object e) {
        debugPrint('SettingsService: failed to write secret "$key": $e');
      });
    }
  }

  // API Keys
  static String get openaiApiKey => _secrets[_openaiApiKeyKey] ?? '';
  static set openaiApiKey(String value) => _setSecret(_openaiApiKeyKey, value);

  /// The user's own Gemini API key, for the transcription router's
  /// cloud routes (Phase 2). Held in the same secure store as the
  /// other secrets. Empty is a normal state, not an error: with no
  /// key the router sends everything to the on-device backend.
  static String get geminiApiKey => _secrets[_geminiApiKeyKey] ?? '';
  static set geminiApiKey(String value) => _setSecret(_geminiApiKeyKey, value);

  // Home system (Phase 3): the Drive drop and the rig's age key.
  //
  // None of these three values is a secret — an age *recipient* is a
  // public key, and Drive folder ids are locators inside the user's
  // own account — so they live in plain preferences, not the secret
  // store. The rig's age *identity* (the private half) never touches
  // the phone at all.

  /// The home rig's age recipient (`age1…`), pasted in from the rig's
  /// key generation. The phone encrypts home-bound audio to it; only
  /// the rig can decrypt.
  static String get homeRecipientPublicKey =>
      prefs.getString('home_recipient_public_key') ?? '';
  static set homeRecipientPublicKey(String value) =>
      prefs.setString('home_recipient_public_key', value.trim());

  /// The Drive folder the app uploads encrypted audio to, created by
  /// the home-system setup in Settings and stored here so the router
  /// never has to discover it. Empty until setup runs.
  static String get driveDropFolderId =>
      prefs.getString('drive_drop_folder_id') ?? '';
  static set driveDropFolderId(String value) =>
      prefs.setString('drive_drop_folder_id', value);

  /// The Drive folder the home rig writes results back to, and the
  /// app polls. Created alongside [driveDropFolderId].
  static String get driveResultsFolderId =>
      prefs.getString('drive_results_folder_id') ?? '';
  static set driveResultsFolderId(String value) =>
      prefs.setString('drive_results_folder_id', value);

  /// Whether the home route can actually run: a recipient key to
  /// encrypt to and both Drive folders to move files through. The
  /// router consults this when a private recording's destination is
  /// home; unconfigured means the recording transcribes on-device
  /// instead — never cloud, which is the mark's actual promise.
  static bool get homeConfigured =>
      homeRecipientPublicKey.isNotEmpty &&
      driveDropFolderId.isNotEmpty &&
      driveResultsFolderId.isNotEmpty;

  // Settings
  static String get language => prefs.getString('language') ?? 'en';
  static set language(String value) => prefs.setString('language', value);

  /// Language tag of the UI language the user picked manually, or `null` to
  /// follow the system language (the default, LO-62).
  ///
  /// Deliberately separate from [language], the transcription-language
  /// preference, which answers a different question: a user can read a
  /// Korean UI while dictating English.
  static String? get appLocaleTag => prefs.getString('app_locale');
  static set appLocaleTag(String? value) {
    if (value == null) {
      prefs.remove('app_locale');
    } else {
      prefs.setString('app_locale', value);
    }
  }

  static String get openaiModel => prefs.getString('openai_model') ?? 'gpt-4.1-mini';
  static set openaiModel(String value) => prefs.setString('openai_model', value);

  /// Base URL of the OpenAI-compatible LLM endpoint (LO-60). Defaults to
  /// OpenAI's own API; normalized (trailing slashes stripped) on both read
  /// and write so callers never need to re-normalize it.
  static const String defaultLlmBaseUrl = llm_endpoint.defaultLlmBaseUrl;

  static String get llmBaseUrl =>
      llm_endpoint.normalizeLlmBaseUrl(prefs.getString('llm_base_url') ?? defaultLlmBaseUrl);
  static set llmBaseUrl(String value) =>
      prefs.setString('llm_base_url', llm_endpoint.normalizeLlmBaseUrl(value));

  static const String _llmCustomModelsKey = 'llm_custom_models';

  /// User-added model ids for the configured endpoint. Defensive on read:
  /// malformed JSON or a value containing non-string entries yields an
  /// empty list rather than throwing.
  static List<String> get llmCustomModels {
    final raw = prefs.getString(_llmCustomModelsKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final result = <String>[];
      for (final item in decoded) {
        if (item is! String) return [];
        result.add(item);
      }
      return result;
    } catch (_) {
      return [];
    }
  }

  static set llmCustomModels(List<String> value) =>
      prefs.setString(_llmCustomModelsKey, jsonEncode(value));

  // Transcription mode: 'whisper' or 'sherpa' — both on-device.
  //
  // Before Phase 2 the default was 'cloud' (Deepgram live streaming).
  // That path is removed (the spec settled it: cloud live streaming
  // sent audio continuously and unlogged), so a stored 'cloud' — the
  // old default, which most installs still hold — reduces to 'sherpa'
  // on read, the same defensive reduction [offlineSttModelId] applies.
  // No migration step: the stored value is simply never honoured
  // again, and the next write from the settings page stores a real
  // mode.
  static String get transcriptionMode {
    final stored = prefs.getString('transcription_mode');
    return stored == 'whisper' ? 'whisper' : 'sherpa';
  }
  static set transcriptionMode(String value) => prefs.setString('transcription_mode', value);
  
  /// Catalog id of the offline model the batch ("Local") mode decodes with:
  /// Whisper tiny, Whisper base or SenseVoice (LO-71).
  ///
  /// Reduced through [ModelCatalog.offlineModel] on read, so a value written
  /// by a future build — or a corrupted preference — can never point the
  /// batch mode at a model this build cannot install.
  ///
  /// Before LO-71 this was `whisper_model_size`, holding `'tiny'` or
  /// `'base'`. That key is still read when the new one is absent, which
  /// carries an existing user's choice over without a migration step; the
  /// next write lands under the new key and the old one is never written
  /// again.
  static String get offlineSttModelId {
    final stored = prefs.getString('offline_stt_model');
    if (stored != null) return ModelCatalog.offlineModel(stored).id;
    final legacySize = prefs.getString('whisper_model_size');
    if (legacySize != null) return ModelCatalog.whisper(legacySize).id;
    return ModelCatalog.defaultOfflineModel.id;
  }

  static set offlineSttModelId(String value) =>
      prefs.setString('offline_stt_model', value);

  /// Language the on-device modes transcribe in: `'en'` (default) or `'ko'`
  /// (LO-44). Separate from [language], the older transcription-language
  /// preference — the two take different values and a user can have one
  /// set without the other.
  ///
  /// Reduced through [ModelCatalog.localSttLanguage] on read, so a value
  /// written by a future build (or a corrupted preference) can never point
  /// the Sherpa mode at a model the catalog has no entry for.
  static String get localSttLanguage =>
      ModelCatalog.localSttLanguage(prefs.getString('local_stt_language') ?? 'en');
  static set localSttLanguage(String value) =>
      prefs.setString('local_stt_language', value);

  /// Catalog id of the streaming model the Sherpa mode loads, derived from
  /// [localSttLanguage].
  ///
  /// Deliberately not a stored preference of its own: the language is the
  /// only thing the user picks, and storing the id beside it would let the
  /// two disagree after a catalog change.
  static String get sherpaModelId => ModelCatalog.streaming(localSttLanguage).id;
  
  /// Always true since Phase 2 removed the cloud live mode: live
  /// transcription is on-device in every mode. Kept as a getter
  /// because call sites phrase their branches as local-vs-cloud, and
  /// the honest answer is now always the local side.
  static bool get useLocalTranscription => true;
  static bool get useSherpa => transcriptionMode == 'sherpa';
  static bool get useWhisper => transcriptionMode == 'whisper';
  
  // Audio source: 'omi' (default) or 'phone_mic'
  static String get audioSource => prefs.getString('audio_source') ?? 'omi';
  static set audioSource(String value) => prefs.setString('audio_source', value);
  
  static bool get useOmiDevice => audioSource == 'omi';
  static bool get usePhoneMic => audioSource == 'phone_mic';

  
  // Saved device for auto-connect
  static String get savedDeviceId => prefs.getString('saved_device_id') ?? '';
  static set savedDeviceId(String value) => prefs.setString('saved_device_id', value);
  
  static String get savedDeviceName => prefs.getString('saved_device_name') ?? '';
  static set savedDeviceName(String value) => prefs.setString('saved_device_name', value);
  
  static void clearSavedDevice() {
    prefs.remove('saved_device_id');
    prefs.remove('saved_device_name');
  }

  // Helper
  //
  // Transcription itself needs no key at all now (it is on-device);
  // what a key gates is summarization, so readiness is the LLM key.
  static bool get hasApiKeys => openaiApiKey.isNotEmpty;
  static bool get hasOpenAIKey => openaiApiKey.isNotEmpty;
  static bool get hasGeminiKey => geminiApiKey.isNotEmpty;
  
  // Notification settings
  static bool get notifyBatteryLow => prefs.getBool('notify_battery_low') ?? true;
  static set notifyBatteryLow(bool value) => prefs.setBool('notify_battery_low', value);
  
  static bool get notifyBatteryCritical => prefs.getBool('notify_battery_critical') ?? true;
  static set notifyBatteryCritical(bool value) => prefs.setBool('notify_battery_critical', value);
  
  static bool get notifyTaskReminders => prefs.getBool('notify_task_reminders') ?? true;
  static set notifyTaskReminders(bool value) => prefs.setBool('notify_task_reminders', value);
  
  static bool get notifyProcessing => prefs.getBool('notify_processing') ?? true;
  static set notifyProcessing(bool value) => prefs.setBool('notify_processing', value);

  /// Whether the developer "Capture BLE session" toggle is on (LO-31).
  /// When true, `JsonlBleSessionCapture` records connected devices' BLE
  /// notifications to a replay fixture `FakeOmiDevice` can read back (see
  /// `test/fixtures/README.md`).
  static bool get captureBleSession => prefs.getBool('capture_ble_session') ?? false;
  static set captureBleSession(bool value) => prefs.setBool('capture_ble_session', value);

  /// Whether the one-time battery-optimisation explanation dialog has already
  /// been shown before a session start (LO-21). Set once, so a user who
  /// refused is never asked automatically again; the settings page is the way
  /// back in.
  static bool get batteryOptimizationPromptShown =>
      prefs.getBool('battery_optimization_prompt_shown') ?? false;
  static set batteryOptimizationPromptShown(bool value) =>
      prefs.setBool('battery_optimization_prompt_shown', value);

  // iCloud backup
  static bool get icloudBackupEnabled => prefs.getBool('icloud_backup_enabled') ?? false;
  static set icloudBackupEnabled(bool value) => prefs.setBool('icloud_backup_enabled', value);

  /// Default for [audioRetentionDays]: the design's proposal, confirmed
  /// as the default (not a hardline value) in SPEC §6, decision 8.
  static const int defaultAudioRetentionDays = 30;

  /// How long raw audio is kept after its transcription completes, in
  /// days (SPEC §6, decision 8 — a setting, not a constant). The
  /// recording store's retention sweep counts from the transcription,
  /// never from the recording, and held recordings are exempt. `0` means
  /// keep forever. Transcripts and the egress log are kept regardless.
  static int get audioRetentionDays =>
      prefs.getInt('audio_retention_days') ?? defaultAudioRetentionDays;
  static set audioRetentionDays(int value) =>
      prefs.setInt('audio_retention_days', value);

  static const String _quietWindowsKey = 'quiet_windows';

  /// The user's quiet windows (SPEC §6, decision 5): recurring weekly
  /// spans during which recorded audio is held on the phone, unsent,
  /// for review. Edited in Settings > Privacy; the recording store
  /// consults the list when a recording arrives and marks it held when
  /// its own timestamp falls inside an enabled window.
  ///
  /// Stored as one JSON list. Defensive on read, like [llmCustomModels]:
  /// malformed JSON yields an empty list and a malformed entry is
  /// dropped, so a corrupted preference can never hold — or fail to
  /// hold — audio by accident.
  static List<QuietWindow> get quietWindows {
    final raw = prefs.getString(_quietWindowsKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final result = <QuietWindow>[];
      for (final item in decoded) {
        final window = QuietWindow.fromJson(item);
        if (window != null) result.add(window);
      }
      return result;
    } catch (_) {
      return [];
    }
  }

  static set quietWindows(List<QuietWindow> value) => prefs.setString(
        _quietWindowsKey,
        jsonEncode([for (final window in value) window.toJson()]),
      );
  
  // API Usage Tracking
  static int get openaiInputTokens => prefs.getInt('openai_input_tokens') ?? 0;
  static set openaiInputTokens(int value) => prefs.setInt('openai_input_tokens', value);
  
  static int get openaiOutputTokens => prefs.getInt('openai_output_tokens') ?? 0;
  static set openaiOutputTokens(int value) => prefs.setInt('openai_output_tokens', value);
  
  // Track usage
  static void addOpenAIUsage(int inputTokens, int outputTokens) {
    openaiInputTokens = openaiInputTokens + inputTokens;
    openaiOutputTokens = openaiOutputTokens + outputTokens;
  }

  static void resetUsageStats() {
    openaiInputTokens = 0;
    openaiOutputTokens = 0;
  }

  // Pricing (per 1M tokens for the LLM)
  static const Map<String, Map<String, double>> defaultLlmPricing = {
    'gpt-5-nano': {'input': 0.10, 'output': 0.40},
    'gpt-5-mini': {'input': 0.40, 'output': 1.60},
    'gpt-5': {'input': 2.00, 'output': 8.00},
    'gpt-4o-mini': {'input': 0.15, 'output': 0.60},
    'gpt-4o': {'input': 2.50, 'output': 10.00},
    'gpt-4.1': {'input': 2.00, 'output': 8.00},
    'gpt-4.1-mini': {'input': 0.40, 'output': 1.60},
    'gpt-4.1-nano': {'input': 0.10, 'output': 0.40},
    'gpt-4-turbo': {'input': 10.00, 'output': 30.00},
    'gpt-3.5-turbo': {'input': 0.50, 'output': 1.50},
  };

  static const String _llmPricingKey = 'llm_pricing';

  /// The editable LLM pricing table (LO-60). Decoded from JSON stored under
  /// [_llmPricingKey]; when absent or malformed, [defaultLlmPricing] is
  /// returned instead of throwing.
  static Map<String, Map<String, double>> get llmPricing {
    final raw = prefs.getString(_llmPricingKey);
    if (raw == null || raw.isEmpty) return defaultLlmPricing;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return defaultLlmPricing;
      final result = <String, Map<String, double>>{};
      for (final entry in decoded.entries) {
        final modelId = entry.key;
        final value = entry.value;
        if (modelId is! String || value is! Map) return defaultLlmPricing;
        final input = value['input'];
        final output = value['output'];
        if (input is! num || output is! num) return defaultLlmPricing;
        result[modelId] = {
          'input': input.toDouble(),
          'output': output.toDouble(),
        };
      }
      return result;
    } catch (_) {
      return defaultLlmPricing;
    }
  }

  static set llmPricing(Map<String, Map<String, double>> value) =>
      prefs.setString(_llmPricingKey, jsonEncode(value));

  /// Removes the stored pricing override, reverting [llmPricing] to
  /// [defaultLlmPricing].
  static void resetLlmPricing() => prefs.remove(_llmPricingKey);

  // Cost calculations

  /// Estimated LLM cost so far, or null when no pricing is known for
  /// [openaiModel] (no default-pricing assumption is made).
  static double? get llmCost {
    final pricing = llmPricing[openaiModel];
    if (pricing == null) return null;
    final inputCost = (openaiInputTokens / 1000000) * pricing['input']!;
    final outputCost = (openaiOutputTokens / 1000000) * pricing['output']!;
    return inputCost + outputCost;
  }

  /// The total is the LLM cost alone since Phase 2: the per-minute
  /// transcription billing it used to add belonged to Deepgram.
  static double? get totalApiCost => llmCost;

  /// Whether the user opted task reminders into exact alarms (LO-50).
  ///
  /// Off by default: reminders stay inexact, so the app works without
  /// `SCHEDULE_EXACT_ALARM`, which Android 14+ denies by default to apps
  /// targeting API 33+. Turning it on is not sufficient on its own — the
  /// permission is re-read at schedule time (see `platform/exact_alarm.dart`),
  /// so a revoked permission degrades back to an inexact alarm.
  static bool get exactTaskReminders =>
      prefs.getBool('exact_task_reminders') ?? false;
  static set exactTaskReminders(bool value) =>
      prefs.setBool('exact_task_reminders', value);

  /// Whether the permissions & privacy screen has already been shown once
  /// (LO-64). `main.dart` routes first launch to that screen while this is
  /// false; the screen sets it on Continue, and stays reachable from the
  /// Live tab's app bar afterwards.
  static bool get rationaleShown =>
      prefs.getBool('permissions_rationale_shown') ?? false;
  static set rationaleShown(bool value) =>
      prefs.setBool('permissions_rationale_shown', value);
}
