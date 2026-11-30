// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import UIKit

/// Reads a shown view as text with numbered controls, and operates those controls the way a touch would, for the
/// agent's `use_view`. The snapshot walks the view hierarchy in subview order, which for `ui`'s stacks is reading
/// order; alerts the view presents come last. Actions send the control events a touch sends, so the view's own
/// handlers run.
@MainActor
final class ViewInspector {
    /// What a ref points at, held weakly so a closed view isn't kept alive by its last snapshot.
    private enum Target {
        case view(Weak<UIView>)
        case alertAction(alert: Weak<UIAlertController>, action: UIAlertAction)
        case barItem(UIBarButtonItem)
    }

    private struct Weak<T: AnyObject> {
        weak var object: T?
    }

    private var targets: [Int: Target] = [:]

    /// Forgets the refs, when the view closes.
    func reset() {
        targets = [:]
    }

    // MARK: Snapshot

    /// The screen as text: the title, the view's bar buttons, its contents and any alert over it. `skipping` is the
    /// host's own Close button.
    func snapshot(of navigation: UINavigationController, skipping closeItem: UIBarButtonItem?) -> String {
        targets = [:]
        var lines: [String] = []
        if let controller = navigation.topViewController {
            if let title = controller.title ?? controller.navigationItem.title, !title.isEmpty {
                lines.append("Title: \(title)")
            }
            let items = (controller.navigationItem.leftBarButtonItems ?? []) + (controller.navigationItem.rightBarButtonItems ?? [])
            for item in items where item !== closeItem && !item.isHidden {
                let name = item.title ?? item.accessibilityLabel ?? item.image.flatMap(Self.symbolName) ?? "item"
                lines.append("\(add(.barItem(item))) button \(Self.quoted(name))\(item.isEnabled ? "" : " disabled")")
            }
            walk(controller.view, into: &lines)
        }
        var presented = navigation.presentedViewController
        while let controller = presented, !controller.isBeingDismissed {
            if let alert = controller as? UIAlertController {
                lines.append("")
                lines.append("Alert: \(alert.title ?? "")")
                if let message = alert.message, !message.isEmpty { lines.append(message) }
                for field in alert.textFields ?? [] { walk(field, into: &lines) }
                for action in alert.actions {
                    let role = action.style == .destructive ? " destructive" : action.style == .cancel ? " cancel" : ""
                    lines.append("\(add(.alertAction(alert: Weak(object: alert), action: action))) button \(Self.quoted(action.title ?? ""))\(role)")
                }
            } else {
                lines.append("")
                lines.append("Sheet: \(controller.title ?? "")")
                walk(controller.view, into: &lines)
            }
            presented = controller.presentedViewController
        }
        return lines.joined(separator: "\n")
    }

    private func add(_ target: Target) -> String {
        let ref = targets.count + 1
        targets[ref] = target
        return "[\(ref)]"
    }

    private func walk(_ view: UIView, into lines: inout [String]) {
        guard !view.isHidden, view.alpha > 0.01 else { return }
        let disabled = (view as? UIControl).map { $0.isEnabled ? "" : " disabled" } ?? ""
        switch view {
        case let label as UILabel:
            if let text = label.text, !text.isEmpty { lines.append(text) }
        case let field as UITextField:
            var line = "\(add(.view(Weak(object: field)))) textbox \(Self.quoted(field.placeholder ?? field.accessibilityLabel ?? ""))"
            line += " value=\(Self.quoted(field.text ?? ""))"
            if field.isFirstResponder { line += " focused" }
            lines.append(line + disabled)
        case let text as UITextView:
            if text.isEditable {
                lines.append("\(add(.view(Weak(object: text)))) textbox value=\(Self.quoted(text.text ?? ""))")
            } else if !(text.text ?? "").isEmpty {
                lines.append(text.text)
            }
        case let toggle as UISwitch:
            lines.append("\(add(.view(Weak(object: toggle)))) switch \(toggle.isOn ? "on" : "off")\(Self.labelSuffix(toggle))\(disabled)")
        case let slider as UISlider:
            lines.append("\(add(.view(Weak(object: slider)))) slider value=\(Self.number(slider.value)) (\(Self.number(slider.minimumValue))–\(Self.number(slider.maximumValue)))\(Self.labelSuffix(slider))\(disabled)")
        case let stepper as UIStepper:
            lines.append("\(add(.view(Weak(object: stepper)))) stepper value=\(Self.number(stepper.value)) (\(Self.number(stepper.minimumValue))–\(Self.number(stepper.maximumValue)), step \(Self.number(stepper.stepValue)))\(Self.labelSuffix(stepper))\(disabled)")
        case let picker as UISegmentedControl:
            let titles = (0..<picker.numberOfSegments).map { picker.titleForSegment(at: $0) ?? "\($0)" }
            let selected = picker.selectedSegmentIndex >= 0 ? titles[picker.selectedSegmentIndex] : ""
            lines.append("\(add(.view(Weak(object: picker)))) picker \(titles.map(Self.quoted).joined(separator: " | ")) selected=\(Self.quoted(selected))\(disabled)")
        case let button as UIButton:
            let name = button.configuration?.title ?? button.currentTitle ?? button.accessibilityLabel
                ?? (button.configuration?.image ?? button.currentImage).flatMap(Self.symbolName) ?? ""
            lines.append("\(add(.view(Weak(object: button)))) button \(Self.quoted(name))\(disabled)")
        case let control as UIControl where Self.handles(control, nil) && control.isUserInteractionEnabled:
            // A list row or another custom control: named by the text inside it.
            var inner: [String] = []
            for subview in control.subviews { Self.texts(in: subview, into: &inner) }
            lines.append("\(add(.view(Weak(object: control)))) row \(Self.quoted(inner.joined(separator: " · ")))\(disabled)")
        case let spinner as UIActivityIndicatorView:
            if spinner.isAnimating { lines.append("(loading)") }
        case let stack as UIStackView:
            for subview in stack.arrangedSubviews { walk(subview, into: &lines) }
        default:
            for subview in view.subviews { walk(subview, into: &lines) }
        }
    }

    /// Whether the control runs anything for `event` (any event when nil): target-actions and `UIAction`s, which
    /// `ui` uses and `allTargets` doesn't list.
    private static func handles(_ control: UIControl, _ event: UIControl.Event?) -> Bool {
        var found = false
        control.enumerateEventHandlers { _, _, events, stop in
            if event.map({ events.contains($0) }) ?? true {
                found = true
                stop = true
            }
        }
        return found
    }

    /// The text a row shows, and symbols that carry meaning, such as a checkmark.
    private static func texts(in view: UIView, into texts: inout [String]) {
        guard !view.isHidden, view.alpha > 0.01 else { return }
        if let label = view as? UILabel, let text = label.text, !text.isEmpty { texts.append(text) }
        if let image = view as? UIImageView, let name = image.image.flatMap(symbolName), name == "checkmark" { texts.append("✓") }
        let children = (view as? UIStackView)?.arrangedSubviews ?? view.subviews
        for child in children { Self.texts(in: child, into: &texts) }
    }

    /// A control's accessibility label, when the view set one.
    private static func labelSuffix(_ view: UIView) -> String {
        view.accessibilityLabel.map { " \(quoted($0))" } ?? ""
    }

    /// An SF Symbol's name, read from the image's description, for buttons that show only a symbol.
    private static func symbolName(_ image: UIImage) -> String? {
        guard image.isSymbolImage else { return nil }
        let description = image.description
        guard let range = description.range(of: "symbol(system: ") else { return "symbol" }
        let rest = description[range.upperBound...]
        return rest.firstIndex(of: ")").map { String(rest[..<$0]) } ?? "symbol"
    }

    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func number(_ value: some BinaryFloatingPoint) -> String {
        let double = Double(value)
        return double.rounded() == double && abs(double) < 1e15 ? String(Int(double)) : String(format: "%.3g", double)
    }

    // MARK: Actions

    /// Taps a control: a button or row runs its handler, a switch flips, a field takes focus, an alert's button
    /// answers the alert. An alert's tap returns once the alert is gone, so the view can present another.
    func tap(ref: Int) async throws {
        switch try target(ref) {
        case let .barItem(item):
            guard item.isEnabled else { throw AssistantError("[\(ref)] is disabled.") }
            if let action = item.primaryAction {
                action.performWithSender(item, target: nil)
            } else if let selector = item.action {
                UIApplication.shared.sendAction(selector, to: item.target, from: item, for: nil)
            } else {
                throw AssistantError("[\(ref)] has no action to run.")
            }
        case let .alertAction(alert, action):
            guard let alert = alert.object else { throw AssistantError("The alert is gone; take a new snapshot.") }
            guard action.isEnabled else { throw AssistantError("[\(ref)] is disabled.") }
            // UIKit has no public way to trigger an alert's action; the handler is the block it was made with.
            let handler = action.responds(to: NSSelectorFromString("handler")) ? action.value(forKey: "handler") : nil
            await withCheckedContinuation { continuation in
                alert.dismiss(animated: true) { continuation.resume() }
            }
            if let handler {
                typealias Handler = @convention(block) (UIAlertAction) -> Void
                unsafeBitCast(handler as AnyObject, to: Handler.self)(action)
            }
        case let .view(weak):
            guard let view = weak.object else { throw AssistantError("[\(ref)] is gone; take a new snapshot.") }
            if let control = view as? UIControl, !control.isEnabled { throw AssistantError("[\(ref)] is disabled.") }
            switch view {
            case let field as UITextField:
                field.becomeFirstResponder()
            case let text as UITextView:
                text.becomeFirstResponder()
            case let toggle as UISwitch:
                toggle.setOn(!toggle.isOn, animated: true)
                toggle.sendActions(for: .valueChanged)
            case let control as UIControl:
                // A button made with an action runs it as its primary action; UIKit also runs that for touchUpInside,
                // so sending both ran it twice. Other controls, such as `ui.list`'s rows, get the events a finger
                // sends: down (which highlights the row), then up inside.
                if Self.handles(control, .primaryActionTriggered) {
                    control.sendActions(for: .primaryActionTriggered)
                } else {
                    control.sendActions(for: .touchDown)
                    control.sendActions(for: .touchUpInside)
                }
            default:
                throw AssistantError("[\(ref)] can't be tapped.")
            }
        }
    }

    /// Replaces a field's text as typing would, and presses return when `submit`.
    func type(ref: Int, text: String, submit: Bool) throws {
        let view = try view(ref)
        switch view {
        case let field as UITextField:
            guard field.isEnabled else { throw AssistantError("[\(ref)] is disabled.") }
            field.becomeFirstResponder()
            field.text = text
            field.sendActions(for: .editingChanged)
            NotificationCenter.default.post(name: UITextField.textDidChangeNotification, object: field)
            if submit {
                field.sendActions(for: .editingDidEndOnExit)
                if field.isFirstResponder { field.resignFirstResponder() }
            }
        case let textView as UITextView:
            guard textView.isEditable else { throw AssistantError("[\(ref)] isn't editable.") }
            textView.becomeFirstResponder()
            textView.text = text
            textView.delegate?.textViewDidChange?(textView)
            NotificationCenter.default.post(name: UITextView.textDidChangeNotification, object: textView)
            if submit { textView.resignFirstResponder() }
        default:
            throw AssistantError("[\(ref)] isn't a text field.")
        }
    }

    /// Sets a switch, slider, stepper or segmented picker, and sends the change as the control would.
    func set(ref: Int, value: ViewControlValue) throws {
        let view = try view(ref)
        if let control = view as? UIControl, !control.isEnabled { throw AssistantError("[\(ref)] is disabled.") }
        switch (view, value) {
        case let (toggle as UISwitch, .bool(on)):
            toggle.setOn(on, animated: true)
            toggle.sendActions(for: .valueChanged)
        case let (slider as UISlider, .number(number)):
            slider.setValue(Float(number), animated: true)
            slider.sendActions(for: .valueChanged)
        case let (stepper as UIStepper, .number(number)):
            stepper.value = min(stepper.maximumValue, max(stepper.minimumValue, number))
            stepper.sendActions(for: .valueChanged)
        case let (picker as UISegmentedControl, value):
            let titles = (0..<picker.numberOfSegments).map { picker.titleForSegment(at: $0) ?? "" }
            let index: Int? = switch value {
            case let .number(number): Int(exactly: number)
            case let .text(text): titles.firstIndex { $0.localizedCaseInsensitiveCompare(text) == .orderedSame }
            case .bool: nil
            }
            guard let index, titles.indices.contains(index) else {
                throw AssistantError("[\(ref)] has the options \(titles.map(Self.quoted).joined(separator: ", ")): set an index from 0 or one of these.")
            }
            picker.selectedSegmentIndex = index
            picker.sendActions(for: .valueChanged)
        case (is UISwitch, _):
            throw AssistantError("[\(ref)] is a switch: set it to true or false.")
        case (is UISlider, _), (is UIStepper, _):
            throw AssistantError("[\(ref)] takes a number.")
        default:
            throw AssistantError("[\(ref)] isn't a switch, slider, stepper or picker. Tap buttons and type into fields.")
        }
    }

    /// Scrolls the view's main scroll view by most of a screen.
    func scroll(_ direction: ViewAction.ScrollDirection, in root: UIView) throws {
        guard let scroll = Self.firstScrollView(in: root) else { throw AssistantError("The view doesn't scroll.") }
        let page = scroll.bounds.height * 0.8
        let top = -scroll.adjustedContentInset.top
        let bottom = max(top, scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        let y = direction == .down ? min(bottom, scroll.contentOffset.y + page) : max(top, scroll.contentOffset.y - page)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: true)
    }

    /// Brings a control into view.
    func scrollTo(ref: Int) throws {
        let view = try view(ref)
        var ancestor = view.superview
        while let current = ancestor, !(current is UIScrollView) { ancestor = current.superview }
        guard let scroll = ancestor as? UIScrollView else { return }
        scroll.scrollRectToVisible(view.convert(view.bounds, to: scroll).insetBy(dx: 0, dy: -24), animated: true)
    }

    private static func firstScrollView(in root: UIView) -> UIScrollView? {
        var queue = [root]
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let scroll = view as? UIScrollView, !(view is UITextView), scroll.isScrollEnabled { return scroll }
            queue += view.subviews
        }
        return nil
    }

    /// What's on screen in the view's window, alerts included, as a JPEG.
    static func screenshot(of view: UIView) throws -> Data {
        guard let window = view.window else { throw AssistantError("The view isn't on screen.") }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard let data = image.jpegData(compressionQuality: 0.7) else { throw AssistantError("Couldn't capture the screen.") }
        return data
    }

    private func target(_ ref: Int) throws -> Target {
        guard let target = targets[ref] else {
            throw AssistantError("There's no [\(ref)] in the latest snapshot. Take a snapshot and use its refs.")
        }
        return target
    }

    private func view(_ ref: Int) throws -> UIView {
        guard case let .view(weak) = try target(ref) else { throw AssistantError("[\(ref)] can only be tapped.") }
        guard let view = weak.object else { throw AssistantError("[\(ref)] is gone; take a new snapshot.") }
        return view
    }
}
#endif
