import ApplicationServices
import Foundation

/// AXValue is type-sensitive. Keep the public literal string API and choose the AX payload
/// from the live control. Never probe a text field's contents to decide its type.
struct NativeControlValue {
    let payload: CFTypeRef
    let expected: String

    private static let switches: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch"]
    private static let controls: Set<String> = switches.union([
        "AXSlider", "AXIncrementor", "AXStepper", "AXScrollBar", "AXValueIndicator", "AXLevelIndicator"
    ])

    static func prepare(_ input: String, role: String?, element: AXUIElement) throws -> Self {
        guard let role, controls.contains(role) else { return Self(payload: input as CFString, expected: input) }
        let attributes = [kAXRoleAttribute, kAXValueAttribute, kAXMinValueAttribute, kAXMaxValueAttribute, kAXEnabledAttribute] as [String]
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &raw) == .success,
              let values = raw as? [AnyObject], values.count == attributes.count, values[0] as? String == role else {
            throw ComputerUseError.notSent("Cannot confirm this control’s current role and value. Read it again.")
        }
        guard (values[4] as? Bool) != false else { throw ComputerUseError.notSent("This control is disabled.") }
        return try prepare(input, role: role, current: values[1], minimum: values[2] as? NSNumber, maximum: values[3] as? NSNumber)
    }

    static func prepare(_ input: String, role: String?, current: CFTypeRef?,
                        minimum: NSNumber? = nil, maximum: NSNumber? = nil) throws -> Self {
        guard let role, controls.contains(role) else { return Self(payload: input as CFString, expected: input) }
        guard let current, input.utf8.count <= 256 else {
            throw ComputerUseError.notSent("Cannot determine a valid control value.")
        }
        let type = CFGetTypeID(current)
        // Some custom controls expose a string even when their role suggests a number.
        if type == CFStringGetTypeID() { return Self(payload: input as CFString, expected: input) }
        if switches.contains(role), type == CFBooleanGetTypeID() || type == CFNumberGetTypeID() {
            let on: Bool
            switch input.lowercased() {
            case "true", "1", "on": on = true
            case "false", "0", "off": on = false
            default: throw ComputerUseError.notSent("A toggle needs true, false, 1 or 0.")
            }
            let number = type == CFBooleanGetTypeID() ? NSNumber(value: on) : NSNumber(value: on ? 1 : 0)
            return Self(payload: number, expected: on ? "1" : "0")
        }
        guard type == CFNumberGetTypeID(), let value = Double(input), value.isFinite else {
            throw ComputerUseError.notSent("This control needs a finite decimal number.")
        }
        let number = Int64(input).map { NSNumber(value: $0) } ?? NSNumber(value: value)
        guard setValueMatches(requested: input, actual: number) else {
            throw ComputerUseError.notSent("The control cannot represent this value exactly. Use a shorter decimal.")
        }
        if let minimum, !minimum.doubleValue.isFinite || number.compare(minimum) == .orderedAscending {
            throw ComputerUseError.notSent("This value is below the control’s minimum.")
        }
        if let maximum, !maximum.doubleValue.isFinite || number.compare(maximum) == .orderedDescending {
            throw ComputerUseError.notSent("This value is above the control’s maximum.")
        }
        return Self(payload: number, expected: input)
    }
}
