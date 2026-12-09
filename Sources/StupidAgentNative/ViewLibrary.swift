// The runtime links NativeScript, which exists on iOS only; on macOS (`swift test`) this target compiles empty.
#if os(iOS)

/// The `ui` helpers saved views build with (see `showViewDescription` in the core for the API the agent is told
/// about). Defined in the runtime's main module as `host.ui(id, name)`, which makes one `ui` per opened view: it keeps
/// that view's native objects, timers and close handlers, and drops them when the app reports the view closed.
///
/// Controls take JavaScript closures through `UIAction`, so no Objective-C classes are declared. Errors in handlers
/// show in an alert on the view, since the run that built it has already returned.
let viewLibrary = #"""
globalThis.__views = globalThis.__views || {};
host.__closeView = (id) => {
  const view = __views[id];
  if (!view) return;
  delete __views[id];
  for (const fn of view.closers) { try { fn(); } catch (e) {} }
  view.keep.clear();
};
globalThis.__closeObserver = NSNotificationCenter.defaultCenter.addObserverForNameObjectQueueUsingBlock(
  "StupidAgentViewClosed", null, null, (note) => host.__closeView(String(note.userInfo.objectForKey("id"))));

// Hands the finished view to the app: a view controller, or a view wrapped in one.
host.__presentView = (id, ui, value) => {
  let vc = value;
  if (value instanceof UIView) vc = ui.screen("", [value]);
  if (!(vc instanceof UIViewController)) {
    throw new Error("A view script must return ui.screen(...), a UIViewController or a UIView, not " + typeof value);
  }
  NSNotificationCenter.defaultCenter.postNotificationNameObjectUserInfo(
    "StupidAgentScriptView", vc, NSDictionary.dictionaryWithObjectForKey(id, "id"));
  host.__finish(id, true, { shown: true });
};

host.ui = (id, name) => {
  const state = { keep: new Set(), closers: [] };
  __views[id] = state;

  const EVENTS = { valueChanged: 4096, editingChanged: 131072, editingDidEndOnExit: 524288, primaryAction: 8192,
    touchDown: 1, touchDragEnter: 16, touchDragExit: 32, touchUpInside: 64, touchCancel: 256 };
  const STYLES = { largeTitle: UIFontTextStyleLargeTitle, title: UIFontTextStyleTitle1, title2: UIFontTextStyleTitle2,
    title3: UIFontTextStyleTitle3, headline: UIFontTextStyleHeadline, body: UIFontTextStyleBody,
    callout: UIFontTextStyleCallout, subheadline: UIFontTextStyleSubheadline, footnote: UIFontTextStyleFootnote,
    caption: UIFontTextStyleCaption1 };
  const COLORS = {
    label: () => UIColor.labelColor, secondary: () => UIColor.secondaryLabelColor,
    tertiary: () => UIColor.tertiaryLabelColor, tint: () => UIColor.tintColor, red: () => UIColor.systemRedColor,
    orange: () => UIColor.systemOrangeColor, yellow: () => UIColor.systemYellowColor,
    green: () => UIColor.systemGreenColor, mint: () => UIColor.systemMintColor, teal: () => UIColor.systemTealColor,
    cyan: () => UIColor.systemCyanColor, blue: () => UIColor.systemBlueColor, indigo: () => UIColor.systemIndigoColor,
    purple: () => UIColor.systemPurpleColor, pink: () => UIColor.systemPinkColor, brown: () => UIColor.systemBrownColor,
    gray: () => UIColor.systemGrayColor,
  };
  const dataPath = host.workspace + "/view-data/" + name + ".json";

  const keep = (obj) => { state.keep.add(obj); return obj; };
  const toView = (x) => (x && x.view instanceof UIView ? x.view : x);
  const fill = (child, parent, inset) => {
    child.translatesAutoresizingMaskIntoConstraints = false;
    parent.addSubview(child);
    NSLayoutConstraint.activateConstraints([
      child.topAnchor.constraintEqualToAnchorConstant(parent.topAnchor, inset),
      child.bottomAnchor.constraintEqualToAnchorConstant(parent.bottomAnchor, -inset),
      child.leadingAnchor.constraintEqualToAnchorConstant(parent.leadingAnchor, inset),
      child.trailingAnchor.constraintEqualToAnchorConstant(parent.trailingAnchor, -inset),
    ]);
  };

  const ui = {
    vc: null,

    keep,

    color(value) {
      if (value instanceof UIColor) return value;
      if (typeof value === "string" && /^#[0-9a-f]{6}$/i.test(value)) {
        const n = parseInt(value.slice(1), 16);
        return UIColor.colorWithRedGreenBlueAlpha(((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255, 1);
      }
      const make = COLORS[value];
      if (!make) throw new Error("Unknown color " + value);
      return make();
    },

    // Runs a handler; an error shows on the view instead of disappearing.
    guard(fn) {
      return (...args) => {
        try {
          const result = fn(...args);
          if (result && typeof result.then === "function") result.catch((e) => ui.fail(e));
          return result;
        } catch (e) { ui.fail(e); }
      };
    },

    fail(error) {
      const message = String((error && error.message) || error);
      host.log("view error: " + message);
      ui.alert("Something went wrong", message);
    },

    action(fn) {
      const handler = keep(ui.guard(fn));
      return keep(UIAction.actionWithHandler(() => handler()));
    },

    on(control, event, fn) {
      control.addActionForControlEvents(ui.action(() => fn(control)), EVENTS[event]);
      return control;
    },

    screen(title, children, options = {}) {
      const vc = UIViewController.new();
      vc.title = title || "";
      const root = vc.view;
      root.backgroundColor = UIColor.systemGroupedBackgroundColor;
      const scroll = UIScrollView.new();
      scroll.alwaysBounceVertical = true;
      scroll.keyboardDismissMode = 2;
      fill(scroll, root, 0);
      const body = ui.vstack(Array.isArray(children) ? children : [children], { spacing: options.spacing ?? 16 });
      body.translatesAutoresizingMaskIntoConstraints = false;
      scroll.addSubview(body);
      const content = scroll.contentLayoutGuide;
      const frame = scroll.frameLayoutGuide;
      NSLayoutConstraint.activateConstraints([
        body.topAnchor.constraintEqualToAnchorConstant(content.topAnchor, 16),
        body.bottomAnchor.constraintEqualToAnchorConstant(content.bottomAnchor, -24),
        body.leadingAnchor.constraintEqualToAnchorConstant(content.leadingAnchor, 20),
        body.trailingAnchor.constraintEqualToAnchorConstant(content.trailingAnchor, -20),
        body.widthAnchor.constraintEqualToAnchorConstant(frame.widthAnchor, -40),
      ]);
      ui.vc = vc;
      return vc;
    },

    stack(axis, children, options) {
      const stack = UIStackView.new();
      stack.axis = axis;
      stack.spacing = options.spacing ?? (axis === 1 ? 12 : 8);
      const vertical = { fill: 0, leading: 1, center: 3, trailing: 4 };
      const horizontal = { fill: 0, top: 1, firstBaseline: 2, center: 3, bottom: 4 };
      const align = options.align ?? (axis === 1 ? "fill" : "center");
      stack.alignment = (axis === 1 ? vertical : horizontal)[align] ?? 0;
      if (axis === 0 && align === "fill") stack.distribution = 1;
      for (const child of children) if (child) stack.addArrangedSubview(toView(child));
      return stack;
    },

    vstack(children, options = {}) { return ui.stack(1, children, options); },
    hstack(children, options = {}) { return ui.stack(0, children, options); },

    card(children, options = {}) {
      const card = UIView.new();
      card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
      card.layer.cornerRadius = 16;
      card.layer.cornerCurve = "continuous";
      fill(ui.vstack(children, { spacing: options.spacing ?? 12, align: options.align }), card, options.padding ?? 16);
      return card;
    },

    label(text, options = {}) {
      const label = UILabel.new();
      label.text = String(text ?? "");
      label.font = UIFont.preferredFontForTextStyle(STYLES[options.style ?? "body"] ?? UIFontTextStyleBody);
      if (options.monospacedDigits) {
        // Digits of equal width, so a changing number doesn't shift; scaled with the text size setting.
        const style = STYLES[options.style ?? "body"] ?? UIFontTextStyleBody;
        const base = UIFont.monospacedDigitSystemFontOfSizeWeight(label.font.pointSize,
          options.style === "largeTitle" || options.style === "headline" ? 0.3 : 0);
        label.font = UIFontMetrics.metricsForTextStyle(style).scaledFontForFont(base);
      }
      label.adjustsFontForContentSizeCategory = true;
      label.textColor = options.color ? ui.color(options.color) : UIColor.labelColor;
      label.numberOfLines = options.lines ?? 0;
      label.textAlignment = { center: 1, right: 2 }[options.align] ?? 4;
      return label;
    },

    image(symbol, options = {}) {
      const config = options.size
        ? UIImageSymbolConfiguration.configurationWithPointSize(options.size)
        : UIImageSymbolConfiguration.configurationWithTextStyle(UIFontTextStyleBody);
      const view = UIImageView.alloc().initWithImage(UIImage.systemImageNamedWithConfiguration(symbol, config));
      view.tintColor = options.color ? ui.color(options.color) : UIColor.tintColor;
      view.contentMode = 4;
      view.setContentHuggingPriorityForAxis(750, 0);
      return view;
    },

    button(title, onTap, options = {}) {
      const factories = {
        filled: () => UIButtonConfiguration.filledButtonConfiguration(),
        tinted: () => UIButtonConfiguration.tintedButtonConfiguration(),
        gray: () => UIButtonConfiguration.grayButtonConfiguration(),
        plain: () => UIButtonConfiguration.plainButtonConfiguration(),
      };
      const config = (factories[options.style ?? "filled"] ?? factories.filled)();
      config.title = String(title ?? "");
      config.buttonSize = { medium: 0, small: 1, mini: 2, large: 3 }[options.size ?? "medium"] ?? 0;
      config.cornerStyle = 4;
      if (options.image) {
        config.image = UIImage.systemImageNamed(options.image);
        config.imagePadding = 6;
      }
      if (options.color) config.baseForegroundColor = ui.color(options.color);
      if (options.color && (options.style ?? "filled") === "filled") {
        config.baseBackgroundColor = ui.color(options.color);
        config.baseForegroundColor = UIColor.whiteColor;
      }
      return UIButton.buttonWithConfigurationPrimaryAction(config, ui.action(() => onTap && onTap()));
    },

    setTitle(button, title) {
      const config = button.configuration;
      config.title = String(title ?? "");
      button.configuration = config;
    },

    toggle(isOn, onChange) {
      const toggle = UISwitch.new();
      toggle.on = !!isOn;
      toggle.setContentHuggingPriorityForAxis(750, 0);
      if (onChange) ui.on(toggle, "valueChanged", (t) => onChange(t.on));
      return toggle;
    },

    slider(value, options = {}) {
      const slider = UISlider.new();
      slider.minimumValue = options.min ?? 0;
      slider.maximumValue = options.max ?? 1;
      slider.value = value ?? 0;
      if (options.onChange) ui.on(slider, "valueChanged", (s) => options.onChange(s.value));
      return slider;
    },

    stepper(value, options = {}) {
      const stepper = UIStepper.new();
      stepper.minimumValue = options.min ?? 0;
      stepper.maximumValue = options.max ?? 100;
      stepper.stepValue = options.step ?? 1;
      stepper.value = value ?? 0;
      stepper.setContentHuggingPriorityForAxis(750, 0);
      if (options.onChange) ui.on(stepper, "valueChanged", (s) => options.onChange(s.value));
      return stepper;
    },

    picker(options, selectedIndex, onChange) {
      const picker = UISegmentedControl.alloc().initWithItems(options.map(String));
      picker.selectedSegmentIndex = selectedIndex ?? 0;
      if (onChange) ui.on(picker, "valueChanged", (p) => onChange(p.selectedSegmentIndex));
      return picker;
    },

    field(placeholder, options = {}) {
      const field = UITextField.new();
      field.placeholder = placeholder ?? "";
      field.text = options.text ?? "";
      field.borderStyle = 3;
      field.font = UIFont.preferredFontForTextStyle(UIFontTextStyleBody);
      field.adjustsFontForContentSizeCategory = true;
      field.keyboardType = { number: 4, decimal: 8, email: 7, url: 3 }[options.keyboard] ?? 0;
      field.returnKeyType = 9;
      if (options.onChange) ui.on(field, "editingChanged", (f) => options.onChange(String(f.text ?? "")));
      ui.on(field, "editingDidEndOnExit", (f) => {
        f.resignFirstResponder();
        if (options.onSubmit) options.onSubmit(String(f.text ?? ""));
      });
      return field;
    },

    spacer(height) {
      const spacer = UIView.new();
      if (height !== undefined) {
        spacer.heightAnchor.constraintEqualToConstant(height).active = true;
      } else {
        spacer.setContentHuggingPriorityForAxis(1, 0);
        spacer.setContentHuggingPriorityForAxis(1, 1);
      }
      return spacer;
    },

    divider() {
      const line = UIView.new();
      line.backgroundColor = UIColor.separatorColor;
      line.heightAnchor.constraintEqualToConstant(1 / UIScreen.mainScreen.scale).active = true;
      return line;
    },

    // Grouped rows built from stacks, so they size themselves inside the screen's scroll view.
    list(sections) {
      const column = ui.vstack([], { spacing: 20 });
      const row = (item, last) => {
        const control = UIControl.new();
        const parts = [];
        if (item.image) parts.push(ui.image(item.image, { color: item.color }));
        const text = ui.vstack([ui.label(item.title ?? "")], { spacing: 2 });
        if (item.subtitle) text.addArrangedSubview(ui.label(item.subtitle, { style: "subheadline", color: "secondary" }));
        parts.push(text, ui.spacer());
        if (item.detail !== undefined) parts.push(ui.label(String(item.detail), { color: "secondary" }));
        if (item.accessory === "chevron") parts.push(ui.image("chevron.right", { color: "tertiary", size: 13 }));
        if (item.accessory === "check") parts.push(ui.image("checkmark", { color: "tint", size: 15 }));
        const line = ui.hstack(parts, { spacing: 12 });
        line.userInteractionEnabled = false;
        line.translatesAutoresizingMaskIntoConstraints = false;
        control.addSubview(line);
        NSLayoutConstraint.activateConstraints([
          line.topAnchor.constraintEqualToAnchorConstant(control.topAnchor, 11),
          line.bottomAnchor.constraintEqualToAnchorConstant(control.bottomAnchor, -11),
          line.leadingAnchor.constraintEqualToAnchorConstant(control.leadingAnchor, 16),
          line.trailingAnchor.constraintEqualToAnchorConstant(control.trailingAnchor, -16),
          control.heightAnchor.constraintGreaterThanOrEqualToConstant(44),
        ]);
        if (item.onTap) {
          const highlight = (on) => { control.backgroundColor = on ? UIColor.systemGray4Color : null; };
          ui.on(control, "touchDown", () => highlight(true));
          ui.on(control, "touchDragEnter", () => highlight(true));
          ui.on(control, "touchDragExit", () => highlight(false));
          ui.on(control, "touchCancel", () => highlight(false));
          ui.on(control, "touchUpInside", () => { highlight(false); item.onTap(); });
        }
        if (last) return control;
        // The separator starts where the text does, as in a grouped table.
        const separator = ui.divider();
        const wrapper = ui.vstack([control], { spacing: 0 });
        const inset = UIView.new();
        separator.translatesAutoresizingMaskIntoConstraints = false;
        inset.addSubview(separator);
        NSLayoutConstraint.activateConstraints([
          separator.topAnchor.constraintEqualToAnchor(inset.topAnchor),
          separator.bottomAnchor.constraintEqualToAnchor(inset.bottomAnchor),
          separator.leadingAnchor.constraintEqualToAnchorConstant(inset.leadingAnchor, item.image ? 52 : 16),
          separator.trailingAnchor.constraintEqualToAnchor(inset.trailingAnchor),
        ]);
        wrapper.addArrangedSubview(inset);
        return wrapper;
      };
      const update = (next) => {
        const old = column.arrangedSubviews;
        for (let i = old.count - 1; i >= 0; i--) {
          const view = old.objectAtIndex(i);
          column.removeArrangedSubview(view);
          view.removeFromSuperview();
        }
        for (const section of next ?? []) {
          const group = ui.vstack([], { spacing: 6 });
          // Header and footer start where the rows' text does.
          const indented = (label) => {
            const box = UIView.new();
            label.translatesAutoresizingMaskIntoConstraints = false;
            box.addSubview(label);
            NSLayoutConstraint.activateConstraints([
              label.topAnchor.constraintEqualToAnchor(box.topAnchor),
              label.bottomAnchor.constraintEqualToAnchor(box.bottomAnchor),
              label.leadingAnchor.constraintEqualToAnchorConstant(box.leadingAnchor, 16),
              label.trailingAnchor.constraintEqualToAnchorConstant(box.trailingAnchor, -16),
            ]);
            return box;
          };
          if (section.title) group.addArrangedSubview(indented(ui.label(section.title, { style: "subheadline", color: "secondary" })));
          const rows = section.rows ?? [];
          const card = UIView.new();
          card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
          card.layer.cornerRadius = 16;
          card.layer.cornerCurve = "continuous";
          card.clipsToBounds = true;
          fill(ui.vstack(rows.map((r, i) => row(r, i === rows.length - 1)), { spacing: 0 }), card, 0);
          if (rows.length) group.addArrangedSubview(card);
          if (section.footer) group.addArrangedSubview(indented(ui.label(section.footer, { style: "footnote", color: "secondary" })));
          column.addArrangedSubview(group);
        }
      };
      update(sections);
      return { view: column, update };
    },

    timer(seconds, fn, options = {}) {
      const handler = keep(ui.guard(fn));
      const timer = keep(NSTimer.scheduledTimerWithTimeIntervalRepeatsBlock(seconds, options.repeats ?? true, () => handler()));
      const stop = () => timer.invalidate();
      state.closers.push(stop);
      return { stop };
    },

    onClose(fn) { state.closers.push(fn); },

    alert(title, message) {
      const alert = UIAlertController.alertControllerWithTitleMessagePreferredStyle(title, message ?? null, 1);
      alert.addAction(UIAlertAction.actionWithTitleStyleHandler("OK", 0, null));
      const from = ui.vc && ui.vc.viewIfLoaded && ui.vc.viewIfLoaded.window ? ui.vc : null;
      if (from) from.presentViewControllerAnimatedCompletion(alert, true, null);
    },

    confirm(title, message, actionTitle) {
      return new Promise((resolve) => {
        const alert = UIAlertController.alertControllerWithTitleMessagePreferredStyle(title, message ?? null, 1);
        alert.addAction(UIAlertAction.actionWithTitleStyleHandler("Cancel", 1, keep(() => resolve(false))));
        alert.addAction(UIAlertAction.actionWithTitleStyleHandler(actionTitle ?? "OK", 2, keep(() => resolve(true))));
        if (ui.vc) ui.vc.presentViewControllerAnimatedCompletion(alert, true, null); else resolve(false);
      });
    },

    async load(fallback) {
      const text = NSString.stringWithContentsOfFileEncodingError(dataPath, 4, null);
      if (!text) return fallback;
      try { return JSON.parse(String(text)); } catch (e) { return fallback; }
    },

    async save(value) {
      const directory = host.workspace + "/view-data";
      NSFileManager.defaultManager.createDirectoryAtPathWithIntermediateDirectoriesAttributesError(directory, true, null, null);
      const ok = NSString.stringWithString(JSON.stringify(value)).writeToFileAtomicallyEncodingError(dataPath, true, 4, null);
      if (!ok) throw new Error("Couldn't save the view's data");
    },

    async command(commandName, argv) {
      if (!/^[a-z][a-z0-9_-]{0,63}$/.test(commandName)) throw new Error(commandName + " isn't a saved command's name");
      const source = NSString.stringWithContentsOfFileEncodingError(host.workspace + "/commands/" + commandName + ".js", 4, null);
      if (!source) throw new Error("There's no saved command commands/" + commandName + ".js");
      const text = String(source);
      const body = text.slice(text.indexOf("\n") + 1);
      const AsyncFunction = (async function () {}).constructor;
      return await new AsyncFunction("argv", body)((argv ?? []).map(String));
    },
  };
  return ui;
};
"""#
#endif
