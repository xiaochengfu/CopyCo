import Foundation

/// Classifies whether a focused Accessibility element should be treated as a
/// paste destination.
///
/// Many real text inputs on macOS—including password fields (`AXSecureTextField`),
/// Chromium/Electron web inputs when lazy web accessibility is inactive
/// (`AXWebArea`, `AXGroup`, `AXScrollArea`, `AXWindow`), cross-origin iframes,
/// `contenteditable` editors, and custom-rendered terminals/IDEs—do not expose
/// `kAXSelectedTextRangeAttribute` or native text roles. To avoid trapping the
/// user in the two-phase paste loop when their cursor is already in a field,
/// this classifier only returns `false` when Accessibility gives a clear signal
/// that the focused element is a non-text UI control or an explicitly
/// non-editable non-container element; opaque/container/unknown surfaces return
/// `nil` (inconclusive) so direct paste can proceed.
enum FocusedElementTextInput {
    enum SelectionProbe: Sendable, Equatable {
        case supportsSelection
        case selectionUnsupported
        case selectionUnavailable
        case probeFailed
    }

    /// AX roles that explicitly accept typed or pasted text, including password fields.
    static let textInputRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXSecureTextField",
        "AXComboBox",
        "AXSearchField"
    ]

    /// AX subroles that identify a text or password input even when the primary role is generic.
    static let textInputSubroles: Set<String> = [
        "AXSecureTextField",
        "AXSearchField"
    ]

    /// Concrete, non-container UI controls that never accept pasted text.
    /// Container, web, canvas, table, and unknown roles (`AXWebArea`, `AXGroup`,
    /// `AXScrollArea`, `AXWindow`, `AXUnknown`, `AXOutline`, `AXTable`, etc.)
    /// are intentionally excluded because browsers, Electron apps, terminals,
    /// spreadsheets, and Finder frequently host editable or pasteable targets
    /// under those roles.
    static let nonTextControlRoles: Set<String> = [
        "AXButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXPopUpButton",
        "AXMenuButton",
        "AXMenuBar",
        "AXMenuBarItem",
        "AXMenu",
        "AXMenuItem",
        "AXSlider",
        "AXIncrementor",
        "AXToolbar",
        "AXTab",
        "AXTabGroup",
        "AXSegmentedControl",
        "AXLink",
        "AXImage",
        "AXSplitter",
        "AXDisclosureTriangle",
        "AXColorWell",
        "AXProgressIndicator",
        "AXBusyIndicator",
        "AXValueIndicator",
        "AXDockItem",
        "AXRuler",
        "AXRulerMarker",
        "AXSortButton",
        "AXMatte",
        "AXGrowArea",
        "AXHandle"
    ]

    /// Container roles whose own `kAXIsEditableAttribute` can report `false`
    /// even when a focused child input inside them is editable (for example,
    /// Chromium/WebKit `AXWebArea` or wrapper `AXGroup` elements).
    static let containerRoles: Set<String> = [
        "AXWebArea",
        "AXGroup",
        "AXScrollArea",
        "AXWindow",
        "AXApplication",
        "AXSplitGroup",
        "AXSheet",
        "AXDrawer",
        "AXLayoutArea",
        "AXUnknown"
    ]

    /// - Parameters:
    ///   - role: Accessibility role string (`kAXRoleAttribute`), if available.
    ///   - subrole: Accessibility subrole string (`kAXSubroleAttribute`), if available.
    ///   - isEditable: `kAXIsEditableAttribute` when the element exposes it.
    ///   - isValueSettable: Whether `kAXValueAttribute` is settable on the element.
    ///   - selection: Result of probing `kAXSelectedTextRangeAttribute`.
    /// - Returns: `true`/`false` when confident; `nil` when AX is inconclusive.
    static func acceptsTextInput(
        role: String?,
        subrole: String? = nil,
        isEditable: Bool? = nil,
        isValueSettable: Bool? = nil,
        selection: SelectionProbe
    ) -> Bool? {
        let isRecognizedTextInput = (role.map { textInputRoles.contains($0) } ?? false)
            || (subrole.map { textInputSubroles.contains($0) } ?? false)

        if isRecognizedTextInput {
            return isEditable == false ? false : true
        }

        if let role, nonTextControlRoles.contains(role) {
            return false
        }

        if isEditable == true {
            return true
        }

        if isEditable == false {
            let isContainer = role.map { containerRoles.contains($0) } ?? false
            if !isContainer, role != nil {
                return false
            }
            return nil
        }

        if selection == .supportsSelection {
            return true
        }

        if isValueSettable == true {
            return true
        }

        return nil
    }
}
