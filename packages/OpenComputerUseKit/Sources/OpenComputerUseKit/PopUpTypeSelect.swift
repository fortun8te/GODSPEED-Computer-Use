/// The keys that select an item of a closed popup button by name.
enum PopUpTypeSelect {
    /// The first word only: on a closed popup button a space opens the menu. Two items that start alike are
    /// told apart by the read-back afterwards, never guessed.
    static func letters(for item: String) -> String? {
        let word = item.prefix { $0.isLetter || $0.isNumber }
        return word.isEmpty ? nil : String(word)
    }
}
