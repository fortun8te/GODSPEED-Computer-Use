import ApplicationServices
import Foundation

/// A named control's AX facts, independent of how the accessibility tree is printed.
/// An absent attribute never means false. In particular a mixed checkbox is neither
/// checked nor unchecked, and "selected" is distinct from keyboard focus.
struct NativeControlState: Sendable {
    enum Predicate: String, Sendable, CaseIterable {
        case enabled, disabled, checked, unchecked, selected, unselected
    }

    var label: String
    var role: String
    var identifier: String?
    var enabled: Bool?
    var selected: Bool?
    var checked: Bool?
    /// Retained only inside native observations, never serialized or put in a receipt.
    struct Identity: @unchecked Sendable, Equatable {
        let element: AXUIElement
        static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
    }
    var identity: Identity? = nil

    func representsSameControl(as other: Self) -> Bool {
        guard role == other.role, identifier == other.identifier else { return false }
        if let identity, let next = other.identity { return identity == next }
        return identifier?.isEmpty == false
    }

    static let numericRoles: Set<String> = ["AXSlider", "AXIncrementor", "AXStepper", "AXLevelIndicator", "AXValueIndicator"]
    private static let toggleRoles: Set<String> = ["AXRadioButton", "AXCheckBox", "AXSwitch", "AXToggle"]
    private static let roles: Set<String> = numericRoles.union(toggleRoles).union([
        "AXButton", "AXMenuButton", "AXPopUpButton", "AXTab", "AXCell", "AXRow", "AXMenuItem",
        "AXTextField", "AXTextArea", "AXComboBox", "AXLink", "AXSegmentedControl", "AXDisclosureTriangle"
    ])

    static func canRepresent(_ role: String) -> Bool { roles.contains(role) }

    static func read(label: String, role: String, identifier: String?, attribute: (String) -> CFTypeRef?) -> Self {
        func bit(_ key: String) -> Bool? {
            guard let raw = attribute(key) as? NSNumber else { return nil }
            switch raw.doubleValue {
            case 0: return false
            case 1: return true
            default: return nil
            }
        }
        let toggle = toggleRoles.contains(role) ? bit(kAXValueAttribute) : nil
        let selected = bit(kAXSelectedAttribute) ?? (role == "AXRadioButton" ? toggle : nil)
        return Self(label: label, role: role, identifier: identifier, enabled: bit(kAXEnabledAttribute),
                    selected: selected, checked: toggle)
    }

    func matches(_ state: Predicate) -> Bool? {
        switch state {
        case .enabled: return enabled
        case .disabled: return enabled.map(!)
        case .selected: return selected
        case .unselected: return selected.map(!)
        case .checked: return checked
        case .unchecked: return checked.map(!)
        }
    }
}
