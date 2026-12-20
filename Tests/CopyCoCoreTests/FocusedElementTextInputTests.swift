import XCTest
@testable import CopyCo

final class FocusedElementTextInputTests: XCTestCase {
    func testSecureTextFieldAcceptsPasteEvenWhenSelectionProbeIsUnsupported() {
        XCTAssertEqual(
            FocusedElementTextInput.acceptsTextInput(
                role: "AXSecureTextField",
                selection: .selectionUnsupported
            ),
            true
        )
        XCTAssertEqual(
            FocusedElementTextInput.acceptsTextInput(
                role: "AXSecureTextField",
                selection: .selectionUnavailable
            ),
            true
        )
        XCTAssertEqual(
            FocusedElementTextInput.acceptsTextInput(
                role: "AXGroup",
                subrole: "AXSecureTextField",
                selection: .selectionUnsupported
            ),
            true
        )
    }

    func testOrdinaryTextRolesAcceptPasteWithoutSelectionSupport() {
        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"] {
            XCTAssertEqual(
                FocusedElementTextInput.acceptsTextInput(
                    role: role,
                    selection: .selectionUnsupported
                ),
                true,
                "Expected \(role) to remain a paste target"
            )
        }
    }

    func testNonTextControlsAreNotPasteTargetsEvenWithSettableValue() {
        for role in ["AXButton", "AXCheckBox", "AXRadioButton", "AXSlider", "AXPopUpButton", "AXMenuItem", "AXLink", "AXImage"] {
            XCTAssertEqual(
                FocusedElementTextInput.acceptsTextInput(
                    role: role,
                    isValueSettable: true,
                    selection: .selectionUnsupported
                ),
                false,
                "Expected \(role) to be rejected as a non-text control"
            )
        }
    }

    func testWebElectronAndCustomContainersRemainInconclusiveInsteadOfBlockingPaste() {
        for role in ["AXWebArea", "AXGroup", "AXScrollArea", "AXWindow", "AXUnknown"] {
            XCTAssertNil(
                FocusedElementTextInput.acceptsTextInput(
                    role: role,
                    selection: .selectionUnsupported
                ),
                "Expected \(role) to stay inconclusive when selection is unsupported"
            )
            XCTAssertNil(
                FocusedElementTextInput.acceptsTextInput(
                    role: role,
                    isEditable: false,
                    selection: .selectionUnsupported
                ),
                "Expected container \(role) with isEditable=false not to veto embedded inputs"
            )
        }
        XCTAssertNil(
            FocusedElementTextInput.acceptsTextInput(
                role: nil,
                selection: .selectionUnsupported
            )
        )
    }

    func testExplicitlyNonEditableElementIsRejectedForTextAndLeafRoles() {
        XCTAssertEqual(
            FocusedElementTextInput.acceptsTextInput(
                role: "AXTextField",
                isEditable: false,
                selection: .supportsSelection
            ),
            false
        )
        XCTAssertEqual(
            FocusedElementTextInput.acceptsTextInput(
                role: "AXStaticText",
                isEditable: false,
                selection: .selectionUnsupported
            ),
            false
        )
    }

    func testEditableOrSettableOrSelectionCapableCustomElementAcceptsPaste() {
        XCTAssertEqual(
            FocusedElementTextInput.acceptsTextInput(
                role: "AXCustomText",
                selection: .supportsSelection
            ),
            true
        )
        XCTAssertEqual(
            FocusedElementTextInput.acceptsTextInput(
                role: "AXGroup",
                isEditable: true,
                selection: .selectionUnsupported
            ),
            true
        )
        XCTAssertEqual(
            FocusedElementTextInput.acceptsTextInput(
                role: "AXCustomText",
                isValueSettable: true,
                selection: .selectionUnsupported
            ),
            true
        )
    }

    func testFailedSelectionProbeStaysInconclusiveWithoutTextRole() {
        XCTAssertNil(
            FocusedElementTextInput.acceptsTextInput(
                role: nil,
                selection: .probeFailed
            )
        )
    }
}
