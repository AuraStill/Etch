import Foundation

extension Settings {
    static let maxPresetCount = 18

    func validatePreferences() throws {
        guard !hotkey.isEmpty, hotkey.count <= 80 else { throw HotKeyError.invalid("请输入组合键") }
        _ = try HotKeyManager.parse(hotkey)
        guard (1...Self.maxPresetCount).contains(colorPresets.count) else {
            throw PreferenceError.count
        }
        guard Set(colorPresets.map(\.hex)).count == colorPresets.count else {
            throw PreferenceError.duplicate
        }
    }
}

enum PreferenceError: LocalizedError {
    case count, duplicate, malformed
    var errorDescription: String? {
        switch self {
        case .count: "请保留 1 到 \(Settings.maxPresetCount) 种颜色"
        case .duplicate: "色板中有重复的颜色"
        case .malformed: "请输入六位色值，用逗号分隔，例如 #007AFF"
        }
    }
}

/// Keep incomplete text editable. Only a validated copy reaches the hotkey
/// registration and atomic settings write.
struct SettingsDraft: Equatable {
    var value: Settings
    var paletteText: String

    init(_ settings: Settings) {
        value = settings
        paletteText = Self.format(settings.colorPresets)
    }

    var palette: [EtchColor]? {
        let tokens = paletteText.split(omittingEmptySubsequences: false) { $0 == "," || $0 == "，" }
        var colors: [EtchColor] = []
        for token in tokens {
            let hex = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let digits = hex.hasPrefix("#") ? hex.dropFirst() : hex[...]
            guard digits.count == 6, digits.allSatisfy(\.isHexDigit),
                  let color = EtchColor(hex: hex) else { return nil }
            colors.append(value.colorPresets.first { $0.hex == color.hex } ?? color)
        }
        return colors
    }

    func validated() throws -> Settings {
        var result = value
        result.hotkey = result.hotkey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let palette else { throw PreferenceError.malformed }
        result.colorPresets = palette
        try result.validatePreferences()
        return result
    }

    mutating func prefer(_ index: Int) {
        guard var colors = palette, colors.indices.contains(index) else { return }
        colors.insert(colors.remove(at: index), at: 0)
        paletteText = Self.format(colors)
    }

    mutating func remove(_ index: Int) {
        guard var colors = palette, colors.count > 1, colors.indices.contains(index) else { return }
        colors.remove(at: index)
        paletteText = Self.format(colors)
    }

    mutating func resetPalette() {
        paletteText = Self.format(EtchColor.defaults)
    }

    private static func format(_ colors: [EtchColor]) -> String {
        colors.map(\.hex).joined(separator: ", ")
    }
}
