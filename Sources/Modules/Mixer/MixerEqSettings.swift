import Foundation

/// Настройки эквалайзера и эффектов на диске: `{id приложения: {enabled, preset, bands, effects?, saved?}}`. Ключ свой, рядом с громкостями:
/// старая версия его не читает. Запись с диска проверяется так же, как значение из связи: битая строка теряется одна, остальные живут.
enum MixerEqSettings {
    static let key = "MixerEqualizer"

    private static func readEffects(_ raw: Any?) -> (ok: Bool, value: MixerEffects?) {
        guard let raw else { return (true, nil) }
        guard let d = raw as? [String: Any],
              let limiterEnabled = d["limiterEnabled"] as? Bool,
              let limiterThreshold = d["limiterThreshold"] as? Double,
              let limiterRelease = d["limiterRelease"] as? Double,
              let pitch = d["pitch"] as? Double,
              let reverbMix = d["reverbMix"] as? Double,
              let reverbRoom = d["reverbRoom"] as? Double else { return (false, nil) }
        let fx = MixerEffects(limiterEnabled: limiterEnabled, limiterThreshold: limiterThreshold, limiterRelease: limiterRelease,
                              pitch: pitch, reverbMix: reverbMix, reverbRoom: reverbRoom)
        return fx.isValid ? (true, fx.normalized) : (false, nil)
    }

    private static func writeEffects(_ fx: MixerEffects) -> [String: Any] {
        [
            "limiterEnabled": fx.limiterEnabled,
            "limiterThreshold": fx.limiterThreshold,
            "limiterRelease": fx.limiterRelease,
            "pitch": fx.pitch,
            "reverbMix": fx.reverbMix,
            "reverbRoom": fx.reverbRoom,
        ]
    }

    private static func readSaved(_ raw: Any?) -> (ok: Bool, value: MixerSavedPreset?) {
        guard let raw else { return (true, nil) }
        guard let d = raw as? [String: Any], let bands = d["bands"] as? [Double] else { return (false, nil) }
        let fx = readEffects(d["effects"])
        guard fx.ok else { return (false, nil) }
        let saved = MixerSavedPreset(bands: bands, effects: fx.value)
        return saved.isValid ? (true, saved) : (false, nil)
    }

    static func read(from defaults: UserDefaults) -> [String: MixerEqSetting] {
        guard let stored = defaults.dictionary(forKey: key) else { return [:] }
        var result: [String: MixerEqSetting] = [:]
        for (id, value) in stored {
            guard let fields = value as? [String: Any], let enabled = fields["enabled"] as? Bool,
                  let preset = fields["preset"] as? String, let bands = fields["bands"] as? [Double] else { continue }
            let fx = readEffects(fields["effects"])
            let saved = readSaved(fields["saved"])
            guard fx.ok, saved.ok else { continue }
            let setting = MixerEqSetting(enabled: enabled, preset: preset, bands: bands, effects: fx.value, saved: saved.value)
            if setting.isValid, setting != .off { result[id] = setting }
        }
        return result
    }

    static func write(_ settings: [String: MixerEqSetting], to defaults: UserDefaults) {
        defaults.set(settings.mapValues { setting -> [String: Any] in
            var dict: [String: Any] = ["enabled": setting.enabled, "preset": setting.preset, "bands": setting.bands]
            if let fx = setting.effects?.normalized { dict["effects"] = writeEffects(fx) }
            if let saved = setting.saved {
                var savedDict: [String: Any] = ["bands": saved.bands]
                if let fx = saved.effects?.normalized { savedDict["effects"] = writeEffects(fx) }
                dict["saved"] = savedDict
            }
            return dict
        }, forKey: key)
    }
}
