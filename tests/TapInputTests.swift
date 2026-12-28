import ApplicationServices
import Foundation

@main
enum TapInputTests {
    static func main() {
        typealias Field = TapInputSignals
        for role in ["AXTextField", "AXSearchField", "AXSecureTextField", "AXComboBox"] {
            precondition(Field(role: role).acceptsInput)
            precondition(!Field(role: role, enabled: false).acceptsInput)
        }
        precondition(Field(role: "AXTextField", subrole: "AXSecureTextField").secure)
        precondition(Field(role: "AXWebArea", editable: true).acceptsInput)
        precondition(!Field(role: "AXWebArea").acceptsInput)
        precondition(Field(role: "AXGroup", editable: true).acceptsInput)
        precondition(Field(role: "AXTextArea", writableValue: true).acceptsInput)
        precondition(!Field(role: "AXTextArea", editable: false, writableValue: true).acceptsInput)
        precondition(Field(role: "AXGroup", writableValue: true, validRange: true).acceptsInput)
        precondition(Field(role: "AXGroup", writableSelectionText: true, validRange: true, hasCaret: true).acceptsInput)
        precondition(!Field(role: "AXGroup", validRange: true, hasCaret: true).acceptsInput)
        precondition(!Field(role: "AXTextArea", validRange: true).acceptsInput)
        precondition(!Field(role: "AXStaticText", writableValue: true, validRange: true).acceptsInput)
        for role in Field.controls.union(Field.navigation).union(["AXWindow", "AXScrollArea"]) {
            precondition(!Field(role: role, editable: true, writableValue: true, validRange: true).acceptsInput)
        }
        let frame = CGRect(x: -300, y: 50, width: 240, height: 310)
        let tap = CGPoint(x: -120, y: 110)
        precondition(Field.contains(tap, in: frame))
        precondition(!Field.contains(tap, in: nil))
        precondition(!Field.contains(tap, in: frame.offsetBy(dx: 20, dy: 100)))
        let witness = OpaqueInputWitness(point: tap, clicks: 1, windowFrame: frame)
        precondition(witness.matches(point: tap, clicks: 1, windowFrame: frame))
        precondition(!witness.matches(point: tap, clicks: 2, windowFrame: frame))
        precondition(!witness.matches(point: tap, clicks: 1, windowFrame: frame.offsetBy(dx: 1, dy: 0)))
        precondition(!witness.matches(point: CGPoint(x: -130, y: 110), clicks: 1, windowFrame: frame))
        precondition(OpaqueInputWitness.unavailable(.notImplemented))
        precondition(!OpaqueInputWitness.unavailable(.apiDisabled))
        precondition(!OpaqueInputWitness.unavailable(.cannotComplete))
        precondition(!OpaqueInputWitness.unavailable(.invalidUIElement))
        var edit = EditMenuSignals()
        edit.observe(key: "x", modifiers: 0, enabled: false)
        edit.observe(key: "c", modifiers: 0, enabled: false)
        edit.observe(key: "v", modifiers: 1, enabled: true)
        precondition(!edit.supportsEditing)
        edit.observe(key: "v", modifiers: 0, enabled: false)
        precondition(!edit.supportsEditing)
        edit.observe(key: "V", modifiers: 0, enabled: true)
        precondition(edit.supportsEditing)
        precondition(TapInputTiming.delaysMs.first == 80 && TapInputTiming.delaysMs.count == 3)
        precondition(TapInputTiming.delaysMs.reduce(0,+) < TapInputTiming.deadlineMs)
        print("Tap editing, read-only denial, opaque input evidence and timing tests passed")
    }
}
