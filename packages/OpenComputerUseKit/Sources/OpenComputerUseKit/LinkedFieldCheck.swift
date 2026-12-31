import Foundation

enum LinkedFieldCheck {
    static func matches(requested: String, linked: String, title: String?, description: String?) -> Bool {
        guard !linked.isEmpty, linked.utf8.count <= 256,
              !linked.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !RecipeLocator.looksSecret(linked), !HandoffTool.isRisky(label: linked),
              HandoffTool.sameLabel(requested, linked) else { return false }
        return [title, description].compactMap { $0 }.allSatisfy {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static func confirms<Binding: Equatable>(_ expected: Binding, observed: Binding?, value: String,
                                             readValue: () -> String?) -> Bool {
        guard observed == expected, let actual = readValue() else { return false }
        return ExactWriteCheck.matches(value, actual, tolerance: .exact).matched
    }
}
