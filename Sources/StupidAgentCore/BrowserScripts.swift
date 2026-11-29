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
      const SKIP = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "HEAD", "svg", "SVG", "CANVAS", "IFRAME"]);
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
          const text = clean(by.split(/\s+/).map((id) => document.getElementById(id)?.textContent || "").join(" "));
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
        if (!el || !el.isConnected) {
          throw new Error(`Ref ${ref} isn't on the page anymore; use the refs from the latest snapshot.`);
        }
        return el;
      };

      const click = (ref) => {
        const el = element(ref);
        el.scrollIntoView({ block: "center", inline: "center" });
        const rect = el.getBoundingClientRect();
        const x = rect.left + rect.width / 2;
        const y = rect.top + rect.height / 2;
        const hit = document.elementFromPoint(x, y);
        const options = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view: window,
          pointerId: 1, pointerType: "touch", isPrimary: true };
        el.dispatchEvent(new PointerEvent("pointerdown", options));
        el.dispatchEvent(new MouseEvent("mousedown", options));
        if (el.focus) el.focus({ preventScroll: true });
        el.dispatchEvent(new PointerEvent("pointerup", options));
        el.dispatchEvent(new MouseEvent("mouseup", options));
        el.click();
        if (hit && hit !== el && !el.contains(hit) && !hit.contains(el)) {
          return `Clicked, but [${ref}] was covered by ${hit.tagName.toLowerCase()} "${clean(hit.innerText, 40)}", which may have kept the click.`;
        }
        return "";
      };

      const type = (ref, text, submit) => {
        const el = element(ref);
        el.scrollIntoView({ block: "center" });
        el.focus();
        if (el.isContentEditable) {
          const range = document.createRange();
          range.selectNodeContents(el);
          const selection = getSelection();
          selection.removeAllRanges();
          selection.addRange(range);
        } else if (typeof el.select === "function") {
          el.select();
        }
        // insertText goes through the page's input events like typing; the value setter is the fallback.
        const inserted = text === "" ? document.execCommand("delete") : document.execCommand("insertText", false, text);
        if (!el.isContentEditable && (!inserted || el.value !== text)) {
          const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
          Object.getOwnPropertyDescriptor(proto, "value").set.call(el, text);
          el.dispatchEvent(new Event("input", { bubbles: true }));
        }
        el.dispatchEvent(new Event("change", { bubbles: true }));
        if (submit) {
          const key = { key: "Enter", code: "Enter", keyCode: 13, which: 13, bubbles: true, cancelable: true };
          const proceed = el.dispatchEvent(new KeyboardEvent("keydown", key));
          el.dispatchEvent(new KeyboardEvent("keypress", key));
          el.dispatchEvent(new KeyboardEvent("keyup", key));
          if (proceed && el.form) {
            if (el.form.requestSubmit) el.form.requestSubmit(); else el.form.submit();
          }
        }
        return "";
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

      const scrollTo = (ref) => { element(ref).scrollIntoView({ block: "center" }); return ""; };
      const scroll = (direction) => {
        window.scrollBy({ top: (direction === "up" ? -1 : 1) * window.innerHeight * 0.8 });
        return `Scrolled ${direction} to ${Math.round(window.scrollY)} of ${Math.max(0, document.documentElement.scrollHeight - window.innerHeight)}.`;
      };
      const hasText = (text) => !!document.body && document.body.innerText.toLowerCase().includes(text.toLowerCase());

      return { snapshot, click, type, select, scroll, scrollTo, hasText };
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
