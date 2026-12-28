import Foundation

/// The JavaScript the in-app browser runs in its own content world (so pages can't see or break it): a snapshot of
/// the page with numbered refs, and the actions on those refs. Each call evaluates `library` and then one call of
/// `__sa`, as the body of an async function (`WKWebView.callAsyncJavaScript`); the snapshot's elements stay in that
/// world's `window.__saElements` until the next snapshot.
public enum BrowserScripts {
    /// About how many characters a snapshot keeps.
    public static let snapshotLimit = 12_000

    public static let library = #"""
    const __sa = (() => {
      const MAX = \#(snapshotLimit);
      const ROLES = new Set(["button", "link", "checkbox", "radio", "tab", "menuitem", "menuitemcheckbox",
        "menuitemradio", "switch", "option", "combobox", "textbox", "searchbox", "slider", "spinbutton", "treeitem"]);
      const SKIP = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "HEAD", "svg", "SVG", "CANVAS"]);
      const clean = (s, n = 80) => (s || "").replace(/\s+/g, " ").trim().slice(0, n);

      const roleOf = (el, style, parentStyle) => {
        const explicit = el.getAttribute("role");
        if (explicit && ROLES.has(explicit)) return explicit;
        const tag = el.tagName;
        if (tag === "A" && el.hasAttribute("href")) return "link";
        if (tag === "BUTTON" || tag === "SUMMARY") return "button";
        if (tag === "SELECT") return "combobox";
        if (tag === "TEXTAREA") return "textbox";
        if (tag === "INPUT") {
          const type = (el.type || "text").toLowerCase();
          if (type === "hidden") return null;
          if (["button", "submit", "reset", "image"].includes(type)) return "button";
          if (type === "checkbox" || type === "radio") return type;
          if (type === "range") return "slider";
          if (type === "search") return "searchbox";
          if (type === "file") return "file";
          return "textbox";
        }
        if (el.isContentEditable && el.hasAttribute("contenteditable")) return "textbox";
        // Divs that act as buttons: their own click handler or pointer cursor, without real controls inside.
        const clickable = el.hasAttribute("onclick")
          || (style.cursor === "pointer" && (!parentStyle || parentStyle.cursor !== "pointer"));
        if (clickable && !el.querySelector("a[href], button, input, select, textarea")) return "button";
        return null;
      };

      const nameOf = (el) => {
        const aria = el.getAttribute("aria-label");
        if (aria && clean(aria)) return clean(aria);
        const by = el.getAttribute("aria-labelledby");
        if (by) {
          const text = clean(by.split(/\s+/).map((id) => el.ownerDocument.getElementById(id)?.textContent || "").join(" "));
          if (text) return text;
        }
        if (el.labels && el.labels.length) {
          const text = clean(Array.from(el.labels).map((l) => l.textContent).join(" "));
          if (text) return text;
        }
        if (el.tagName === "INPUT" || el.tagName === "TEXTAREA") {
          const isButton = ["button", "submit", "reset"].includes((el.type || "").toLowerCase());
          return clean(el.placeholder || el.title || (isButton ? el.value : "") || el.name || "");
        }
        if (el.tagName === "SELECT") return clean(el.title || el.name || "");
        const text = clean(el.innerText || el.textContent);
        if (text) return text;
        const image = el.querySelector("img[alt]");
        if (image) return clean(image.alt);
        return clean(el.title || "");
      };

      const stateOf = (el, role) => {
        const parts = [];
        if (role === "textbox" || role === "searchbox") {
          const value = el.isContentEditable ? el.innerText : el.value;
          if (value) parts.push("value=" + JSON.stringify(el.type === "password" ? "••••" : clean(value, 200)));
        }
        if (role === "combobox" && el.tagName === "SELECT") {
          parts.push("value=" + JSON.stringify(clean(el.selectedOptions[0]?.textContent || "")));
          parts.push("options=" + JSON.stringify(Array.from(el.options).slice(0, 25).map((o) => clean(o.textContent, 40))));
        }
        if (role === "checkbox" || role === "radio" || role === "switch") {
          parts.push(el.checked || el.getAttribute("aria-checked") === "true" ? "checked" : "unchecked");
        }
        if (role === "slider") parts.push("value=" + JSON.stringify(el.value ?? el.getAttribute("aria-valuenow")));
        if (el.disabled || el.getAttribute("aria-disabled") === "true") parts.push("disabled");
        const expanded = el.getAttribute("aria-expanded");
        if (expanded) parts.push(expanded === "true" ? "expanded" : "collapsed");
        if (el.getAttribute("aria-selected") === "true" || el.getAttribute("aria-current")) parts.push("selected");
        if (role === "link") {
          const href = el.getAttribute("href");
          if (href && !href.startsWith("javascript:") && href !== "#") {
            try {
              const url = new URL(href, location.href);
              parts.push("→ " + (url.host === location.host ? "" : url.host) + clean(url.pathname, 60));
            } catch (e) {}
          }
        }
        return parts.join(" ");
      };

      // A frame's document, or null when it's from another site, which the page can't reach into.
      const frameDocument = (frame) => {
        try { return frame.contentDocument; } catch (e) { return null; }
      };

      // The page's document and those of the frames in it, however deep.
      const documents = (doc = document) => [doc, ...Array.from(doc.querySelectorAll("iframe, frame"))
        .flatMap((frame) => { const inner = frameDocument(frame); return inner ? documents(inner) : []; })];

      const snapshot = () => {
        const elements = [];
        const lines = [];
        let size = 0;
        let dropped = 0;
        let pending = [];
        const push = (line) => {
          if (size > MAX) { dropped += line.length; return; }
          lines.push(line);
          size += line.length + 1;
        };
        const flush = () => {
          const text = clean(pending.join(" "), 400);
          pending = [];
          if (text) push(text);
        };
        const walk = (node, parentStyle) => {
          if (node.nodeType === 3) {
            // Visibility is inherited, so the parent's style says whether this text shows.
            if (parentStyle && parentStyle.visibility === "hidden") return;
            const text = clean(node.nodeValue, 400);
            if (text) pending.push(text);
            return;
          }
          if (node.nodeType !== 1) return;
          const el = node;
          if (SKIP.has(el.tagName) || el.getAttribute("aria-hidden") === "true") return;
          const style = getComputedStyle(el);
          if (style.display === "none") return;
          const shown = style.visibility !== "hidden" && el.getClientRects().length > 0;
          if (el.tagName === "IFRAME" || el.tagName === "FRAME") {
            const rect = el.getBoundingClientRect();
            // Smaller ones are trackers and the like.
            if (!shown || rect.width < 20 || rect.height < 20) return;
            flush();
            const inner = frameDocument(el);
            const name = JSON.stringify(clean(el.title || el.getAttribute("aria-label") || el.name));
            if (inner) {
              if (!inner.body) return;
              push(`Frame ${name}:`);
              walk(inner.body, null);
              flush();
              push(`(end of frame ${name})`);
            } else {
              push(`Frame ${name} from another site, which can't be read or used from here: ${clean(el.src, 300)}`);
            }
            return;
          }
          const role = shown ? roleOf(el, style, parentStyle) : null;
          if (role) {
            flush();
            elements.push(el);
            const state = stateOf(el, role);
            push(`[${elements.length}] ${role} ${JSON.stringify(nameOf(el))}${state ? " " + state : ""}`);
            return;
          }
          if (shown && /^H[1-6]$/.test(el.tagName)) {
            flush();
            const text = clean(el.innerText, 200);
            if (text) push("#".repeat(Number(el.tagName[1])) + " " + text);
            return;
          }
          if (shown && el.tagName === "IMG" && clean(el.alt)) pending.push("[image: " + clean(el.alt) + "]");
          const block = !style.display.startsWith("inline") && style.display !== "contents";
          if (block) flush();
          for (const child of el.childNodes) walk(child, style);
          if (el.shadowRoot) for (const child of el.shadowRoot.childNodes) walk(child, style);
          if (block) flush();
        };
        if (document.body) walk(document.body, null);
        flush();
        window.__saElements = elements;
        if (dropped) lines.push(`[… about ${dropped} more characters: scroll, or search the page with evaluate]`);
        return lines.join("\n");
      };

      const element = (ref) => {
        const el = (window.__saElements || [])[ref - 1];
        // A frame that loaded another page leaves its old elements connected, in a document without a window.
        if (!el || !el.isConnected || !el.ownerDocument.defaultView) {
          throw new Error(`Ref ${ref} isn't on the page anymore; use the refs from the latest snapshot.`);
        }
        return el;
      };

      const click = (ref) => {
        const el = element(ref);
        const view = el.ownerDocument.defaultView;
        el.scrollIntoView({ block: "center", inline: "center" });
        const rect = el.getBoundingClientRect();
        const x = rect.left + rect.width / 2;
        const y = rect.top + rect.height / 2;
        const hit = el.ownerDocument.elementFromPoint(x, y);
        const options = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view,
          pointerId: 1, pointerType: "touch", isPrimary: true };
        el.dispatchEvent(new view.PointerEvent("pointerdown", options));
        el.dispatchEvent(new view.MouseEvent("mousedown", options));
        if (el.focus) el.focus({ preventScroll: true });
        el.dispatchEvent(new view.PointerEvent("pointerup", options));
        el.dispatchEvent(new view.MouseEvent("mouseup", options));
        el.click();
        if (hit && hit !== el && !el.contains(hit) && !hit.contains(el)) {
          return `Clicked, but [${ref}] was covered by ${hit.tagName.toLowerCase()} "${clean(hit.innerText, 40)}", which may have kept the click.`;
        }
        return "";
      };

      // What has the keyboard: the focused element, inside frames and shadow roots too.
      const focused = () => {
        let el = document.activeElement;
        for (;;) {
          const inner = el && (el.shadowRoot || ((el.tagName === "IFRAME" || el.tagName === "FRAME") && frameDocument(el)));
          if (!inner || !inner.activeElement) return el || document.body;
          el = inner.activeElement;
        }
      };
      const describe = (el) => {
        const name = nameOf(el);
        return el.tagName.toLowerCase() + (el === el.ownerDocument.body ? "" : name ? " " + JSON.stringify(name) : "");
      };
      const TEXT_TYPES = new Set(["text", "search", "url", "tel", "email", "password", "number", "date", "time",
        "datetime-local", "month", "week"]);
      const isEditable = (el) => el.isContentEditable || el.tagName === "TEXTAREA"
        || (el.tagName === "INPUT" && TEXT_TYPES.has(el.type));

      const KEYS = { Enter: 13, Tab: 9, Escape: 27, Backspace: 8, Delete: 46, " ": 32, ArrowLeft: 37, ArrowUp: 38,
        ArrowRight: 39, ArrowDown: 40, Home: 36, End: 35, PageUp: 33, PageDown: 34, Insert: 45,
        F1: 112, F2: 113, F3: 114, F4: 115, F5: 116, F6: 117, F7: 118, F8: 119, F9: 120, F10: 121, F11: 122, F12: 123 };
      const PUNCTUATION = { ";": [186, "Semicolon"], ":": [186, "Semicolon"], "=": [187, "Equal"], "+": [187, "Equal"],
        ",": [188, "Comma"], "<": [188, "Comma"], "-": [189, "Minus"], "_": [189, "Minus"], ".": [190, "Period"],
        ">": [190, "Period"], "/": [191, "Slash"], "?": [191, "Slash"], "`": [192, "Backquote"], "~": [192, "Backquote"],
        "[": [219, "BracketLeft"], "{": [219, "BracketLeft"], "\\": [220, "Backslash"], "|": [220, "Backslash"],
        "]": [221, "BracketRight"], "}": [221, "BracketRight"], "'": [222, "Quote"], "\"": [222, "Quote"] };
      const SHIFTED = ")!@#$%^&*(";
      const codesOf = (key) => {
        if (KEYS[key]) return [KEYS[key], key === " " ? "Space" : key];
        if (/^[a-z]$/i.test(key)) return [key.toUpperCase().charCodeAt(0), "Key" + key.toUpperCase()];
        if (/^[0-9]$/.test(key)) return [key.charCodeAt(0), "Digit" + key];
        if (key.length === 1 && SHIFTED.includes(key)) return [48 + SHIFTED.indexOf(key), "Digit" + SHIFTED.indexOf(key)];
        return PUNCTUATION[key] || [0, ""];
      };

      // Sends one key to an element as a keyboard would: keydown, keypress for keys that type something, `act` (what
      // the key does, which browsers do only for real keys) unless the page kept the key, then keyup.
      const sendKey = (el, key, modifiers, act) => {
        const Key = el.ownerDocument.defaultView.KeyboardEvent;
        const [keyCode, code] = codesOf(key);
        const shiftKey = !!modifiers.shiftKey || (key.length === 1 && (/^[A-Z]$/.test(key) || '~_+{}|:"<>?'.includes(key) || SHIFTED.includes(key)));
        const base = { key, code, bubbles: true, cancelable: true, composed: true, ...modifiers, shiftKey };
        let proceed = el.dispatchEvent(new Key("keydown", { ...base, keyCode, which: keyCode }));
        const types = (key.length === 1 || key === "Enter") && !modifiers.ctrlKey && !modifiers.metaKey && !modifiers.altKey;
        if (proceed && types) {
          const charCode = key === "Enter" ? 13 : key.codePointAt(0);
          proceed = el.dispatchEvent(new Key("keypress", { ...base, keyCode: charCode, charCode, which: charCode }));
        }
        if (proceed) act();
        // The key may have moved the focus or taken the element away.
        const target = el.isConnected ? el : focused();
        target.dispatchEvent(new (target.ownerDocument.defaultView.KeyboardEvent)("keyup", { ...base, keyCode, which: keyCode }));
        return proceed;
      };

      const submitForm = (el) => {
        if (!el.form) return;
        if (el.form.requestSubmit) el.form.requestSubmit(); else el.form.submit();
      };

      const insert = (el, text) => el.ownerDocument.execCommand("insertText", false, text);

      const moveFocus = (el, backwards) => {
        const doc = el.ownerDocument;
        const stops = Array.from(doc.querySelectorAll("a[href], button, input, select, textarea, [tabindex], [contenteditable]"))
          .filter((e) => e.tabIndex >= 0 && !e.disabled && e.type !== "hidden" && e.getClientRects().length > 0);
        const index = stops.indexOf(el);
        const next = index < 0 ? stops[backwards ? stops.length - 1 : 0] : stops[index + (backwards ? -1 : 1)];
        if (next) next.focus();
      };

      // What a key does when the page leaves it alone.
      const defaultAction = (el, key, modifiers) => {
        const command = modifiers.ctrlKey || modifiers.metaKey;
        if (command || modifiers.altKey) {
          if (command && key.toLowerCase() === "a" && isEditable(el)) el.ownerDocument.execCommand("selectAll");
          return;
        }
        if (key === "Tab") return moveFocus(el, modifiers.shiftKey);
        if (isEditable(el)) {
          if (key === "Backspace") el.ownerDocument.execCommand("delete");
          else if (key === "Delete") el.ownerDocument.execCommand("forwardDelete");
          else if (key === "Enter") {
            if (el.isContentEditable) el.ownerDocument.execCommand("insertParagraph");
            else if (el.tagName === "TEXTAREA") insert(el, "\n");
            else submitForm(el);
          } else if (key.length === 1) insert(el, key);
          return;
        }
        const role = roleOf(el, el.ownerDocument.defaultView.getComputedStyle(el), null);
        if (key === "Enter" && (role === "button" || role === "link") && /^(A|BUTTON|SUMMARY|INPUT)$/.test(el.tagName)) el.click();
        if (key === " " && /^(BUTTON|SUMMARY|INPUT)$/.test(el.tagName)) el.click();
      };

      const NAMES = { return: "Enter", esc: "Escape", space: " ", spacebar: " ", del: "Delete", up: "ArrowUp",
        down: "ArrowDown", left: "ArrowLeft", right: "ArrowRight" };
      const MODIFIERS = { control: "ctrlKey", ctrl: "ctrlKey", shift: "shiftKey", alt: "altKey", option: "altKey",
        meta: "metaKey", cmd: "metaKey", command: "metaKey" };

      // `keys` is a key's name with any modifiers before it: "Enter", "a", "Control+c", "Shift+Tab".
      const press = (ref, keys) => {
        const el = ref ? element(ref) : focused();
        if (ref) el.focus();
        const parts = keys === "+" ? ["+"] : keys.endsWith("++") ? [...keys.slice(0, -2).split("+"), "+"] : keys.split("+");
        const last = parts.pop();
        const modifiers = {};
        for (const part of parts) {
          const name = MODIFIERS[part.trim().toLowerCase()];
          if (!name) throw new Error(`${part} isn't a modifier: use Control, Shift, Alt or Meta.`);
          modifiers[name] = true;
        }
        const key = last.length === 1 ? last : NAMES[last.toLowerCase()]
          || Object.keys(KEYS).find((name) => name.toLowerCase() === last.toLowerCase());
        if (!key) throw new Error(`There's no key ${last}. Use a character or one of ${Object.keys(KEYS).filter((k) => k !== " ").join(", ")}, Space.`);
        const where = describe(el);
        const proceed = sendKey(el, key, modifiers, () => defaultAction(el, key, modifiers));
        return `Pressed ${keys} in ${where}${proceed ? "" : ", which the page handled"}.`;
      };

      // Types at the cursor of what has the focus, a key at a time, so terminals and editors that read keys get it.
      const typeFocused = (text, submit) => {
        const where = describe(focused());
        let taken = false;
        for (const character of text.replace(/\r\n?/g, "\n")) {
          const el = focused();
          const key = character === "\n" ? "Enter" : character === "\t" ? "Tab" : character;
          const proceed = sendKey(el, key, {}, () => defaultAction(el, key, {}));
          taken = taken || !proceed || isEditable(el);
        }
        if (submit) press(null, "Enter");
        return `Typed into ${where}.` + (taken || !text ? "" : " It isn't a text field and the page didn't take the keys: click the field first.");
      };

      const type = (ref, text, submit) => {
        if (!ref) return typeFocused(text, submit);
        const el = element(ref);
        const doc = el.ownerDocument;
        const view = doc.defaultView;
        el.scrollIntoView({ block: "center" });
        el.focus();
        if (el.isContentEditable) {
          const range = doc.createRange();
          range.selectNodeContents(el);
          const selection = view.getSelection();
          selection.removeAllRanges();
          selection.addRange(range);
        } else if (typeof el.select === "function") {
          el.select();
        }
        // insertText goes through the page's input events like typing; the value setter is the fallback.
        const inserted = text === "" ? doc.execCommand("delete") : insert(el, text);
        if (!el.isContentEditable && (!inserted || el.value !== text)) {
          const proto = el.tagName === "TEXTAREA" ? view.HTMLTextAreaElement.prototype : view.HTMLInputElement.prototype;
          Object.getOwnPropertyDescriptor(proto, "value").set.call(el, text);
          el.dispatchEvent(new Event("input", { bubbles: true }));
        }
        el.dispatchEvent(new Event("change", { bubbles: true }));
        if (submit) sendKey(el, "Enter", {}, () => submitForm(el));
        return "";
      };

      // Gives a file input a file, as if it was picked. Pages often hide the input behind a button or a drop area, so
      // `ref` can be that; without one it's the page's only file input.
      const upload = (ref, name, type, base64) => {
        const isFile = (el) => el && el.tagName === "INPUT" && el.type === "file";
        let input = null;
        if (ref) {
          const el = element(ref);
          input = isFile(el) ? el : isFile(el.control) ? el.control : null;
          for (let around = el; !input && around; around = around.parentElement) {
            const inside = around.querySelectorAll("input[type=file]");
            if (inside.length > 1) throw new Error(`There are ${inside.length} file fields around [${ref}]: use the ref of the one to fill, or of its label.`);
            input = inside[0] || null;
          }
        } else {
          const all = documents().flatMap((doc) => Array.from(doc.querySelectorAll("input[type=file]")));
          if (all.length > 1) throw new Error(`The page has ${all.length} file fields: say which with ref, its own or its button's.`);
          input = all[0] || null;
        }
        if (!input) throw new Error("There's no file field here. It may appear only after the page's upload button is clicked.");
        if (input.disabled) throw new Error("The file field is disabled.");
        const view = input.ownerDocument.defaultView;
        const bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
        const transfer = new view.DataTransfer();
        transfer.items.add(new view.File([bytes], name, { type }));
        input.files = transfer.files;
        if (input.files.length !== 1) throw new Error("The page's file field didn't take the file.");
        input.dispatchEvent(new view.Event("input", { bubbles: true, composed: true }));
        input.dispatchEvent(new view.Event("change", { bubbles: true }));
        return `Gave the page ${name} (${bytes.length} bytes).`;
      };

      const select = (ref, option) => {
        const el = element(ref);
        if (el.tagName !== "SELECT") {
          throw new Error(`[${ref}] isn't a native dropdown: click it, then click the option in the new snapshot.`);
        }
        const options = Array.from(el.options);
        const wanted = option.toLowerCase();
        const match = options.find((o) => o.value === option || clean(o.textContent) === option)
          || options.find((o) => clean(o.textContent).toLowerCase().includes(wanted));
        if (!match) {
          throw new Error(`No option "${option}". The options are ${JSON.stringify(options.map((o) => clean(o.textContent, 40)))}.`);
        }
        el.value = match.value;
        el.dispatchEvent(new Event("input", { bubbles: true }));
        el.dispatchEvent(new Event("change", { bubbles: true }));
        return "";
      };

      // The address of the file a link or an image points to.
      const source = (ref) => {
        const el = element(ref);
        const link = el.closest("a[href], area[href]");
        const address = link ? link.href : el.currentSrc || el.src;
        if (!address) throw new Error(`[${ref}] doesn't point to a file. If it starts a download, click it.`);
        return address;
      };
      const scrollTo = (ref) => { element(ref).scrollIntoView({ block: "center" }); return ""; };
      const scroll = (direction) => {
        // Of the page and its frames, the largest that scrolls: app-like pages keep everything in a frame.
        const room = (view) => view.document.documentElement.scrollHeight - view.innerHeight;
        const view = documents().map((doc) => doc.defaultView).filter((view) => view && room(view) > 1)
          .sort((a, b) => b.innerWidth * b.innerHeight - a.innerWidth * a.innerHeight)[0] || window;
        view.scrollBy({ top: (direction === "up" ? -1 : 1) * view.innerHeight * 0.8 });
        return `Scrolled ${direction} to ${Math.round(view.scrollY)} of ${Math.max(0, room(view))}.`;
      };
      const hasText = (text) => documents().some((doc) => !!doc.body && doc.body.innerText.toLowerCase().includes(text.toLowerCase()));

      return { snapshot, click, type, press, upload, select, scroll, scrollTo, source, hasText };
    })();
    """#

    /// Wraps an `evaluate` script for the page's world: its value comes back as JSON text.
    public static func evaluation(_ script: String) -> String {
        """
        const __value = await (async () => {
        \(script)
        })();
        return __value === undefined ? "undefined" : JSON.stringify(__value);
        """
    }
}
