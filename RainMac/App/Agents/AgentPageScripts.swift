// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// The page-reading helpers (roles, names, the secret-field test, which elements a picture
// must not show) are adapted from Search's `PageScripts` (`Sources/Search/PageHands.swift`,
// revision a504a1d): Search's licence follows.
//
// MIT License
//
// Copyright (c) 2026 Office Commun
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import WebKit

/// Scripts the agent bridge runs in its own content world: the page's DOM, none of its
/// globals, and nothing the page can reach. Every value goes in as an argument of
/// `callAsyncJavaScript`, never spliced into the script (mac-agent-bridge D9, D10).
enum AgentPageScripts {
    static let world = WKContentWorld.world(name: "rain.agent")

    private static let helpers = #"""
    var ROLES = {button:1, link:1, checkbox:1, radio:1, switch:1, tab:1, menuitem:1, menuitemcheckbox:1,
      menuitemradio:1, option:1, combobox:1, textbox:1, searchbox:1, slider:1, spinbutton:1, listbox:1,
      heading:1, dialog:1, alertdialog:1, alert:1, treeitem:1, gridcell:1, iframe:1};
    var SEL = 'a[href],area[href],button,input:not([type=hidden]),select,textarea,summary,[contenteditable],' +
      '[role],[tabindex],h1,h2,h3,h4,h5,h6,iframe';
    // A field once seen as secret stays secret: a "show password" button turning it into
    // a text field doesn't hand its value over.
    var SECRETS = globalThis.__rainAgentSecrets || (globalThis.__rainAgentSecrets = new WeakSet());
    function clean(s) {
      return String(s == null ? '' : s).replace(/[\u0000-\u0008\u000B-\u001F\u007F​-‏‪-‮⁠-⁩﻿]/g, '');
    }
    function squash(s) { return clean(s).replace(/\s+/g, ' ').trim().slice(0, 160); }
    function visible(el) {
      var r = el.getBoundingClientRect();
      if (r.width === 0 && r.height === 0) return false;
      if (el.checkVisibility && !el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) return false;
      return !el.closest('[aria-hidden=true],[inert]');
    }
    function role(el) {
      var r = (el.getAttribute('role') || '').trim().split(/\s+/)[0];
      if (r && r !== 'none' && r !== 'presentation') return r;
      var t = el.tagName.toLowerCase();
      if (t === 'a' || t === 'area') return el.hasAttribute('href') ? 'link' : 'generic';
      if (t === 'button' || t === 'summary') return 'button';
      if (t === 'select') return el.multiple || el.size > 1 ? 'listbox' : 'combobox';
      if (t === 'textarea') return 'textbox';
      if (/^h[1-6]$/.test(t)) return 'heading';
      if (t === 'iframe') return 'iframe';
      if (t === 'input') {
        return {checkbox: 'checkbox', radio: 'radio', range: 'slider', number: 'spinbutton', search: 'searchbox',
          submit: 'button', button: 'button', reset: 'button', image: 'button', file: 'button',
          color: 'button'}[(el.type || 'text').toLowerCase()] || 'textbox';
      }
      if (el.isContentEditable) return 'textbox';
      return 'generic';
    }
    function name(el) {
      var by = el.getAttribute('aria-labelledby'), t = el.tagName.toLowerCase(), s;
      if (by) {
        s = squash(by.split(/\s+/).map(function (id) {
          var n = document.getElementById(id); return n ? n.innerText || n.textContent : '';
        }).join(' '));
        if (s) return s;
      }
      if ((s = squash(el.getAttribute('aria-label')))) return s;
      if (/^(input|textarea|select)$/.test(t) && el.labels && el.labels.length &&
          (s = squash(Array.prototype.map.call(el.labels, function (l) { return l.innerText; }).join(' ')))) return s;
      if (t === 'input' && /^(submit|button|reset)$/i.test(el.type)) return squash(el.value || el.type);
      if (t === 'input' && /^image$/i.test(el.type)) return squash(el.alt || el.value);
      if (t === 'area') return squash(el.alt);
      if (t === 'iframe') return squash(el.title);
      if (!/^(input|textarea|select)$/.test(t)) {
        if ((s = squash(el.innerText))) return s;
        var img = el.querySelector('img[alt]');
        if (img && (s = squash(img.alt))) return s;
      }
      return squash(el.getAttribute('placeholder') || el.getAttribute('title'));
    }
    // A password, a card's number or code, a one-time code: by its type, its autocomplete,
    // or what its name and label say it is. Wrong the safe way.
    function secret(el) {
      if (el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA') return false;
      if (SECRETS.has(el)) return true;
      var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
      var said = [el.name, el.id, el.getAttribute('aria-label'), el.getAttribute('placeholder'),
        el.labels && el.labels.length ? el.labels[0].innerText : ''].join(' ');
      var yes = (el.type || '').toLowerCase() === 'password' ||
        /(^|\s)(cc-|one-time-code|current-password|new-password)/.test(ac) ||
        /pass|pwd|otp|one.?time|2fa|totp|verification.?code|security.?code|cvc|cvv|csc|card.?(number|num|no)|cc.?num|\bpin\b/i.test(said);
      if (yes) SECRETS.add(el);
      return yes;
    }
    function editable(el) {
      if (el.isContentEditable) return true;
      if (el.tagName === 'TEXTAREA') return true;
      return el.tagName === 'INPUT' &&
        !/^(checkbox|radio|submit|button|reset|image|file|range|color|hidden)$/i.test(el.type || 'text');
    }
    function described(el) {
      if (!el || !el.tagName) return 'nothing';
      var s = el.tagName.toLowerCase(), n = squash(el.getAttribute && (el.getAttribute('aria-label') || el.innerText || ''));
      return n ? s + ' "' + n.slice(0, 60) + '"' : s;
    }
    // Controls whose own UI is a native pop-up: never clicked, focused or keyed by an agent.
    function nativeControl(el) {
      if (!el || !el.tagName) return false;
      if (el.tagName === 'SELECT') return true;
      return el.tagName === 'INPUT' && /^(file|date|time|datetime-local|month|week|color)$/i.test(el.type || '') ||
        (el.tagName === 'INPUT' && !!el.getAttribute('list'));
    }
    function wanted(el) {
      var r = role(el);
      if (ROLES[r]) return r;
      var ti = el.getAttribute('tabindex');
      return ti !== null && +ti >= 0 ? r : null;
    }
    function toggle(el) { return el.tagName === 'INPUT' && /^(checkbox|radio)$/i.test(el.type || ''); }
    // Laid out on the page and takes clicks, though it may be transparent. A box pushed off
    // the page, as a bot trap's is, doesn't count.
    function boxed(el) {
      var r = el.getBoundingClientRect();
      if (r.width < 1 || r.height < 1) return false;
      if (r.right + scrollX <= 0 || r.bottom + scrollY <= 0) return false;
      if (el.checkVisibility && !el.checkVisibility({ checkVisibilityCSS: true })) return false;
      if (getComputedStyle(el).pointerEvents === 'none') return false;
      return !el.closest('[aria-hidden=true],[inert]');
    }
    function shownLabel(el) {
      var labels = el.labels || [];
      for (var i = 0; i < labels.length; i++) if (visible(labels[i])) return labels[i];
      return null;
    }
    // Where the owner sees a control: itself, or for a checkbox or radio the page draws
    // (its input transparent or hidden) its visible label or its named box. Not listed: a
    // hidden input that only mirrors another control (it has no label, or its label holds
    // the drawn one, a role checkbox, radio or switch), and a bare box with no name (a bot
    // trap's).
    function seen(el) {
      if (visible(el)) return el;
      if (!toggle(el) || el.closest('[aria-hidden=true],[inert]')) return null;
      var label = shownLabel(el);
      if (label) {
        var drawn = label.querySelectorAll('[role=checkbox],[role=radio],[role=switch]');
        for (var i = 0; i < drawn.length; i++) if (drawn[i] !== el && visible(drawn[i])) return null;
        return label;
      }
      return boxed(el) && name(el) ? el : null;
    }
    function candidates() {
      // The document's, then each open shadow root's: a closed one is the page's own business.
      var out = [], roots = [document];
      while (roots.length) {
        var root = roots.shift();
        Array.prototype.push.apply(out, root.querySelectorAll(SEL));
        var all = root.querySelectorAll('*');
        for (var i = 0; i < all.length; i++) if (all[i].shadowRoot) roots.push(all[i].shadowRoot);
      }
      return out;
    }
    // What a picture must not show: secret fields, frames and embeds (another site's pixels),
    // and empty elements that may host a closed shadow root.
    function masked() {
      var out = [], roots = [document];
      var hosts = /^(ARTICLE|ASIDE|BLOCKQUOTE|DIV|FOOTER|H[1-6]|HEADER|MAIN|NAV|P|SECTION|SPAN)$/;
      while (roots.length) {
        var root = roots.shift(), all = root.querySelectorAll('*');
        for (var i = 0; i < all.length; i++) {
          var el = all[i], t = el.tagName;
          if (el.shadowRoot) roots.push(el.shadowRoot);
          if (/^(IFRAME|FRAME|EMBED|OBJECT|PORTAL|FENCEDFRAME)$/.test(t)) { out.push(el); continue; }
          if ((t === 'INPUT' || t === 'TEXTAREA') && secret(el)) { out.push(el); continue; }
          if (el.shadowRoot || el.children.length || (el.textContent || '').trim()) continue;
          var r = el.getBoundingClientRect();
          if (!r.width || !r.height) continue;
          if (t.indexOf('-') > 0 || (hosts.test(t) && r.width <= 800 && r.height <= 300)) out.push(el);
        }
      }
      return out;
    }
    function boxes(els) {
      var out = [];
      els.forEach(function (el) {
        var r = el.getBoundingClientRect();
        if (r.width && r.height) out.push([r.left - 2, r.top - 2, r.width + 4, r.height + 4]);
      });
      return out;
    }

    """#

    /// The page's visible controls and headings, and its visible text. Secret fields come
    /// back as `redacted` and `filled`, never with a value. The elements are kept in this
    /// world under read `generation`, each by its index `e` (D14).
    static let read = helpers + #"""
    var found = candidates(), nodes = [], els = [], cut = false, vw = innerWidth, vh = innerHeight;
    for (var i = 0; i < found.length; i++) {
      var el = found[i], r0 = wanted(el), at = r0 ? seen(el) : null;
      if (!at) continue;
      if (nodes.length >= most) { cut = true; break; }
      var r = at.getBoundingClientRect(), n = { e: els.length, role: r0, name: name(el) };
      els.push(el);
      if (r0 === 'heading') n.level = +(el.getAttribute('aria-level') || el.tagName.slice(1)) || 2;
      if (/^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName) && !/^(submit|button|reset|image|checkbox|radio)$/i.test(el.type || '')) {
        if (secret(el)) { n.redacted = true; n.filled = !!el.value; } else n.value = clean(el.value).slice(0, 500);
      } else if (el.isContentEditable) n.value = clean(el.innerText).slice(0, 500);
      if (/^(checkbox|radio)$/i.test(el.type || '') && el.tagName === 'INPUT') n.checked = el.checked;
      ['checked', 'expanded', 'selected', 'pressed'].forEach(function (k) {
        var v = el.getAttribute('aria-' + k); if (v === 'true' || v === 'false') n[k] = v === 'true';
      });
      if (el.disabled || el.getAttribute('aria-disabled') === 'true') n.disabled = true;
      if (el.tagName === 'A' && el.href) n.href = String(el.href).slice(0, 500);
      n.inView = r.bottom > 0 && r.right > 0 && r.top < vh && r.left < vw;
      nodes.push(n);
    }
    globalThis.__rainAgentRead = { generation: generation, els: els };
    var out = { url: location.href, title: clean(document.title), nodes: nodes, nodesTruncated: cut,
      viewport: { width: vw, height: vh, scrollY: Math.round(scrollY),
        scrollHeight: document.documentElement ? document.documentElement.scrollHeight : 0 } };
    var text = document.body ? clean(document.body.innerText) : '';
    out.textTruncated = text.length > longest;
    out.text = text.slice(0, longest);
    return JSON.stringify(out);
    """#

    /// One element of the last read: `locate` (scrolled into view, uncovered, its centre),
    /// `focus` (optionally selecting what it holds), `value`, `select` or `reveal`.
    static let touch = helpers + #"""
    function no(code, message) { return JSON.stringify({ error: code, message: message }); }
    var el;
    if (typeof selector === 'string') {
      // A test tab's selector (D32), resolved in the call that acts: there is no handle to go
      // stale, and one match exactly unless the agent names which.
      var matched;
      try { matched = document.querySelectorAll(selector); } catch (e) { return no('bad_selector', 'That is not a CSS selector.'); }
      if (typeof nth === 'number') {
        if (nth >= matched.length) return no('no_match', matched.length + ' elements match, so there is no index ' + nth + '.');
        el = matched[nth];
      } else {
        if (!matched.length) return no('no_match', 'No element matches that selector.');
        if (matched.length > 1) return no('ambiguous_selector', matched.length + ' elements match; give index, or a narrower selector.');
        el = matched[0];
      }
    } else {
      var kept = globalThis.__rainAgentRead;
      if (!kept || kept.generation !== generation) return no('stale_element', 'That handle is from an earlier read or another page.');
      el = kept.els[index];
      if (!el || !el.isConnected) return no('stale_element', 'That element is gone from the page.');
    }
    var tag = el.tagName, kind = (el.type || '').toLowerCase();
    if (op === 'value') {
      if (secret(el)) return JSON.stringify({ secret: true });
      return JSON.stringify({ value: clean(el.isContentEditable ? el.innerText : el.value).slice(0, 20000) });
    }
    if (op === 'select') {
      if (tag !== 'SELECT') return no('not_a_select', 'That element is not a list of options.');
      var options = Array.prototype.slice.call(el.options), chosen = -1;
      if (typeof index2 === 'number') chosen = index2;
      else for (var k = 0; k < options.length; k++) {
        if ((value != null && options[k].value === value) || (label != null && squash(options[k].label || options[k].text) === squash(label))) { chosen = k; break; }
      }
      if (chosen < 0 || chosen >= options.length || options[chosen].disabled) return no('no_option', 'No such option.');
      el.selectedIndex = chosen;
      // Fired from a posted task, not inside this script: a handler that opens a dialog
      // must not hold the call (a MessageChannel, not a timer, which hidden pages throttle).
      var channel = new MessageChannel();
      channel.port1.onmessage = function () {
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      };
      channel.port2.postMessage(0);
      return JSON.stringify({ chosen: squash(options[chosen].label || options[chosen].text) });
    }
    if ((op === 'locate' || op === 'focus') && /^(IFRAME|FRAME|EMBED|OBJECT)$/.test(tag)) {
      return no('frame_not_supported', 'Clicking or typing inside an embedded frame is not supported yet.');
    }
    if (op === 'locate' && nativeControl(el)) return no('native_ui', 'That control opens a pop-up nobody would see.');
    if (op === 'focus' && nativeControl(el)) {
      // Dates, times, colours and suggestion fields take a value set directly, never their pop-up.
      if (tag === 'SELECT' || kind === 'file') return no('native_ui', 'That control opens a pop-up nobody would see.');
      return JSON.stringify({ native: true, editable: true, focused: true, secret: false });
    }
    if (op === 'setValue') {
      if (!nativeControl(el) || tag === 'SELECT' || kind === 'file') return no('not_settable', 'That field takes typing, not a set value.');
      el.value = value;
      if (el.value !== value) return no('bad_value', 'That field does not accept that value (dates are YYYY-MM-DD, times HH:MM, colours #rrggbb).');
      var posted = new MessageChannel();
      posted.port1.onmessage = function () {
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      };
      posted.port2.postMessage(0);
      return JSON.stringify({ value: el.value });
    }
    // What the owner would click: the element; for a checkbox or radio the page draws, its
    // transparent box when that takes the click, else its label; for another hidden field,
    // its label.
    var shown = shownLabel(el), drawn = !visible(el);
    var target = !drawn ? el : toggle(el) && boxed(el) ? el : shown;
    (target || el).scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    if (op === 'reveal') return JSON.stringify({ ok: true });
    if (!target || (target !== el && !visible(target))) return no('not_visible', 'That element is not visible.');
    function hit(x, y) {
      var node = document.elementFromPoint(x, y);
      while (node && node.shadowRoot) {
        var inner = node.shadowRoot.elementFromPoint(x, y);
        if (!inner || inner === node) break;
        node = inner;
      }
      return node;
    }
    function spot(x, y) {
      x = Math.min(Math.max(x, 1), innerWidth - 1); y = Math.min(Math.max(y, 1), innerHeight - 1);
      return { x: x, y: y, top: hit(x, y) };
    }
    var mine = function (node) { return node && (node === el || node === target || el.contains(node) || target.contains(node)); };
    var r = target.getBoundingClientRect(), at;
    if (target === el) {
      at = drawn ? spot(r.left + r.width / 2, r.top + r.height / 2) : spot(r.left + Math.min(r.width / 2, 40), r.top + r.height / 2);
      // A checkbox's box covered by its own picture, or clipped to a pixel: its label takes
      // the click instead.
      if (!mine(at.top) && toggle(el) && shown) { target = shown; r = target.getBoundingClientRect(); at = null; }
    }
    if (!at) {
      // A point on the label's own text: a link or button inside it would do something else.
      var lines = target.getClientRects();
      for (var li = 0; li < lines.length && !at; li++) {
        var b = lines[li], xs = [b.left + Math.min(b.width / 2, 40), b.left + 4, b.left + b.width / 2, b.right - 4];
        for (var xi = 0; xi < xs.length; xi++) {
          var s = spot(xs[xi], b.top + b.height / 2);
          if (!mine(s.top) || !s.top.closest) continue;
          // Anything clickable at the point, around the label or (anything with a role,
          // tab stop or handler) inside it, would take the click.
          var hot = s.top.closest('a[href],button,input,select,textarea,summary,[role=link],[role=button],[contenteditable]');
          var soft = s.top.closest('[role],[tabindex],[onclick]');
          if (hot && hot !== el) continue;
          if (soft && soft !== el && soft !== target && target.contains(soft)) continue;
          at = s; break;
        }
      }
      if (!at) {
        var c = spot(r.left + Math.min(r.width / 2, 40), r.top + r.height / 2);
        return no('obscured', mine(c.top) ? 'Its label holds only links or buttons.' : 'Covered by ' + described(c.top) + '.');
      }
    }
    var top = at.top, x = at.x, y = at.y;
    if (!mine(top)) return no('obscured', 'Covered by ' + described(top) + '.');
    // What the click would really hit: never a native control (inside a wrapper or behind
    // a label), never another site's frame.
    if (op === 'locate') {
      var label = top.closest ? top.closest('label') : null;
      if (nativeControl(top) || (label && label.control && nativeControl(label.control))) {
        return no('native_ui', 'That click would open a pop-up nobody would see.');
      }
      if (/^(IFRAME|FRAME|EMBED|OBJECT)$/.test(top.tagName)) {
        return no('frame_not_supported', 'Clicking inside an embedded frame is not supported yet.');
      }
    }
    if (op === 'focus') {
      el.focus();
      if (replace) {
        if ((tag === 'INPUT' || tag === 'TEXTAREA') && typeof el.select === 'function') el.select();
        else if (el.isContentEditable) {
          var range = document.createRange(); range.selectNodeContents(el);
          var selection = getSelection(); selection.removeAllRanges(); selection.addRange(range);
        }
      } else if (tag === 'INPUT' || tag === 'TEXTAREA') {
        try { el.setSelectionRange(el.value.length, el.value.length); } catch (e) {}
      }
      var active = document.activeElement;
      while (active && active.shadowRoot && active.shadowRoot.activeElement) active = active.shadowRoot.activeElement;
      return JSON.stringify({ focused: active === el, secret: secret(el), editable: editable(el) });
    }
    return JSON.stringify({ x: x, y: y, secret: secret(el), editable: editable(el) });
    """#

    /// A test tab's `wait_for(selector, state)` (D32): how many elements match and whether
    /// the first is visible. A bad selector answers `bad`.
    static let selectorState = helpers + #"""
    var matched;
    try { matched = document.querySelectorAll(selector); } catch (e) { return JSON.stringify({ bad: true }); }
    return JSON.stringify({ count: matched.length, visible: matched.length > 0 && visible(matched[0]) });
    """#

    /// An action in an owner's tab (mac-agent-bridge D25): `click` or `type` on an element of
    /// the last read, as script events from a task posted after this call returns. Rain's
    /// script calls run as a user gesture, the posted task doesn't, and the task also waits
    /// until the page shows no activation: so nothing a handler does can open a window or a
    /// system sheet. The owner's page is never scrolled or moved.
    static let ownerAct = helpers + #"""
    function no(code, message) { return JSON.stringify({ error: code, message: message }); }
    var kept = globalThis.__rainAgentRead;
    if (!kept || kept.generation !== generation) return no('stale_element', 'That handle is from an earlier read or another page.');
    var el = kept.els[index];
    if (!el || !el.isConnected) return no('stale_element', 'That element is gone from the page.');
    if (/^(IFRAME|FRAME|EMBED|OBJECT)$/.test(el.tagName)) return no('frame_not_supported', 'Clicking or typing inside an embedded frame is not supported yet.');
    var kind = (el.type || '').toLowerCase();
    if (op === 'click') {
      var label = el.closest ? el.closest('label') : null;
      if (nativeControl(el) || (label && label.control && nativeControl(label.control))) return no('native_ui', 'That control opens a pop-up nobody would see.');
      var shownAs = seen(el);
      if (!shownAs) return no('not_visible', 'That element is not visible.');
      // Something covering it where the page shows it (a dialog, an overlay): a person
      // couldn't click it, so neither does the agent. Off the visible part, nothing to test.
      var box = shownAs.getBoundingClientRect(), cx = box.left + box.width / 2, cy = box.top + box.height / 2;
      if (cx >= 0 && cy >= 0 && cx < innerWidth && cy < innerHeight) {
        var over = document.elementFromPoint(cx, cy);
        while (over && over.shadowRoot) { var deeper = over.shadowRoot.elementFromPoint(cx, cy); if (!deeper || deeper === over) break; over = deeper; }
        if (over && !(over === el || over === shownAs || el.contains(over) || shownAs.contains(over) || over.contains(el))) {
          return no('obscured', 'Covered by ' + described(over) + '.');
        }
      }
    } else {
      if (secret(el)) return no('secret_field', 'Rain never types into password, card or one-time-code fields in the owner\'s tabs.');
      if (el.tagName === 'SELECT' || kind === 'file') return no('native_ui', 'That control opens a pop-up nobody would see.');
      if (!editable(el)) return no('not_editable', 'That element doesn\'t take text.');
    }
    return await new Promise(function (resolve) {
      function act() {
        if (op === 'click') {
          var target = visible(el) ? el : (shownLabel(el) || el);
          var r = target.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2;
          var init = { bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y, button: 0 };
          if (window.PointerEvent) target.dispatchEvent(new PointerEvent('pointerdown', Object.assign({ pointerId: 1, isPrimary: true, pointerType: 'mouse', buttons: 1 }, init)));
          target.dispatchEvent(new MouseEvent('mousedown', Object.assign({ buttons: 1, detail: 1 }, init)));
          if (window.PointerEvent) target.dispatchEvent(new PointerEvent('pointerup', Object.assign({ pointerId: 1, isPrimary: true, pointerType: 'mouse' }, init)));
          target.dispatchEvent(new MouseEvent('mouseup', Object.assign({ detail: 1 }, init)));
          target.click();
          return { ok: true };
        }
        el.focus({ preventScroll: true });
        // Text only ever goes to the field asked for, never to wherever focus went.
        var active = document.activeElement;
        while (active && active.shadowRoot && active.shadowRoot.activeElement) active = active.shadowRoot.activeElement;
        if (active !== el) return { error: 'not_focused', message: 'That field wouldn\'t take focus.' };
        var before = el.isContentEditable ? el.innerText : el.value;
        if (nativeControl(el)) {
          el.value = text;
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
        } else {
          if (replace) {
            if (el.isContentEditable) {
              var range = document.createRange(); range.selectNodeContents(el);
              var selection = getSelection(); selection.removeAllRanges(); selection.addRange(range);
            } else if (typeof el.select === 'function') el.select();
          } else if (!el.isContentEditable) {
            try { el.setSelectionRange(el.value.length, el.value.length); } catch (e) {}
          }
          var inserted = false;
          try { inserted = document.execCommand('insertText', false, text); } catch (e) {}
          var now = el.isContentEditable ? el.innerText : el.value;
          if (!inserted || now === before && text) {
            // Some fields don't take editing commands: the native setter, which frameworks watch.
            var proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
            var setter = !el.isContentEditable && Object.getOwnPropertyDescriptor(proto, 'value');
            if (setter && setter.set) {
              setter.set.call(el, replace ? text : el.value + text);
              el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: text }));
              el.dispatchEvent(new Event('change', { bubbles: true }));
            }
          }
        }
        var submitted = false;
        if (submit && el.form) {
          if (typeof el.form.requestSubmit === 'function') el.form.requestSubmit(); else el.form.submit();
          submitted = true;
        }
        var value = el.isContentEditable ? el.innerText : el.value;
        var result = { ok: true, verified: replace ? clean(value) === clean(text) || clean(value).trim() === clean(text).trim() : clean(value).indexOf(clean(text)) >= 0 };
        if (submit) result.submitted = submitted;
        return result;
      }
      function attempt() {
        // Never act while the page holds a user gesture (the owner used it moments ago).
        // Rain waits and checks again from outside, where it sees Stop and the owner.
        if (navigator.userActivation && navigator.userActivation.isActive) return resolve(no('activation_held', 'The page holds a user gesture.'));
        var result;
        try {
          var done = act();
          result = done.error ? no(done.error, done.message) : JSON.stringify(done);
        } catch (e) { result = no('failed', 'The page threw while handling it.'); }
        resolve(result);
      }
      var channel = new MessageChannel();
      channel.port1.onmessage = attempt;
      channel.port2.postMessage(0);
    });
    """#

    /// Agent tabs only, in the page's world at document start in every frame: APIs that a
    /// real click unlocks and that would put system UI in front of the owner, or touch their
    /// clipboard, fail as if refused (D15). Best effort: a page can dig out the originals.
    static let guards = #"""
    (function () {
      var no = function (what) {
        return function () { return Promise.reject(new DOMException(what + ' is not available to agents in Rain.', 'NotAllowedError')); };
      };
      // Locked on the prototypes, so deleting an own property or calling the prototype's
      // method doesn't bring the original back.
      var lock = function (target, name, value) {
        if (!target) return;
        try { Object.defineProperty(target, name, { value: value, writable: false, configurable: false }); } catch (e) {}
      };
      var proto = function (name) { return window[name] && window[name].prototype; };
      lock(proto('CredentialsContainer'), 'get', no('Signing in with a passkey'));
      lock(proto('CredentialsContainer'), 'create', no('Creating a passkey'));
      lock(proto('Navigator'), 'share', no('Sharing'));
      lock(proto('Navigator'), 'canShare', function () { return false; });
      ['read', 'readText', 'write', 'writeText'].forEach(function (k) { lock(proto('Clipboard'), k, no('The clipboard')); });
      var exec = Document.prototype.execCommand;
      lock(Document.prototype, 'execCommand', function (command) {
        return /^(copy|cut|paste)$/i.test(String(command)) ? false : exec.apply(this, arguments);
      });
      var picker = function () { throw new DOMException('Pickers are not available to agents in Rain.', 'NotAllowedError'); };
      lock(proto('HTMLInputElement'), 'showPicker', picker);
      lock(proto('HTMLSelectElement'), 'showPicker', picker);
      var click = HTMLInputElement.prototype.click;
      lock(proto('HTMLInputElement'), 'click', function () {
        if (/^(color|date|time|datetime-local|month|week)$/i.test(this.type || '')) return;
        return click.apply(this, arguments);
      });
      lock(proto('HTMLVideoElement'), 'requestPictureInPicture', no('Picture in Picture'));
      lock(proto('HTMLVideoElement'), 'webkitSetPresentationMode', function () {});
      lock(proto('HTMLVideoElement'), 'webkitEnterFullscreen', function () {});
      lock(Element.prototype, 'requestFullscreen', no('Full screen'));
      lock(Element.prototype, 'webkitRequestFullscreen', function () {});
      lock(proto('PaymentRequest'), 'show', no('Payments'));
      lock(window, 'ApplePaySession', undefined);
      if (window.Notification) lock(window.Notification, 'requestPermission', function () { return Promise.resolve('denied'); });
      var deny = function (ok, fail) { if (fail) fail({ code: 1, message: 'Location is not available to agents in Rain.' }); return 0; };
      lock(proto('Geolocation'), 'getCurrentPosition', deny);
      lock(proto('Geolocation'), 'watchPosition', deny);
      lock(window, 'showOpenFilePicker', no('Choosing files'));
      lock(window, 'showSaveFilePicker', no('Saving files'));
      lock(window, 'showDirectoryPicker', no('Choosing folders'));
    })();
    """#

    /// Whether the focused element is a native control a key would open.
    static let focusedNative = helpers + #"""
    var active = document.activeElement;
    for (var depth = 0; active && depth < 16; depth++) {
      if (active.shadowRoot && active.shadowRoot.activeElement) { active = active.shadowRoot.activeElement; continue; }
      if (/^(IFRAME|FRAME)$/.test(active.tagName)) {
        var inner = null;
        try { inner = active.contentDocument; } catch (e) {}
        if (!inner) return 'frame';
        active = inner.activeElement;
        continue;
      }
      break;
    }
    return nativeControl(active) ? 'native' : 'ok';
    """#

    /// Scrolls the page by an amount or to its top or bottom.
    static let scroll = #"""
    if (to === 'top') scrollTo(scrollX, 0);
    else if (to === 'bottom') scrollTo(scrollX, document.documentElement ? document.documentElement.scrollHeight : 0);
    else scrollBy(dx || 0, dy || 0);
    return JSON.stringify({ scrollX: Math.round(scrollX), scrollY: Math.round(scrollY),
      scrollHeight: document.documentElement ? document.documentElement.scrollHeight : 0, height: innerHeight });
    """#

    /// Hides what a picture must not show (opacity, which nothing inside can undo) and
    /// returns where it was, in CSS pixels of the viewport. Pictures can overlap (one waiting
    /// on a page that went quiet, then another): each hide counts, an element is recorded
    /// once with its own opacity, and only the last show puts it back (D36).
    static let hide = helpers + #"""
    // Counted first, so the show Rain always sends after a hide balances it even if this throws.
    var held = globalThis.__rainAgentHidden || { depth: 0, kept: [] };
    held.depth += 1;
    globalThis.__rainAgentHidden = held;
    var els = masked();
    els.forEach(function (el) {
      if (!held.kept.some(function (k) { return k[0] === el; })) {
        held.kept.push([el, el.style.getPropertyValue('opacity'), el.style.getPropertyPriority('opacity')]);
      }
      el.style.setProperty('opacity', '0', 'important');
    });
    return JSON.stringify({ boxes: boxes(els), width: innerWidth, height: innerHeight });
    """#

    /// Where a picture must be painted over, without hiding anything: for a tab the owner
    /// is looking at.
    static let masks = helpers + #"""
    return JSON.stringify({ boxes: boxes(masked()), width: innerWidth, height: innerHeight, x: scrollX, y: scrollY });
    """#

    static let show = #"""
    var held = globalThis.__rainAgentHidden;
    if (!held) return 0;
    held.depth -= 1;
    if (held.depth > 0) return 0;
    held.kept.forEach(function (k) {
      if (k[1]) k[0].style.setProperty('opacity', k[1], k[2]); else k[0].style.removeProperty('opacity');
    });
    globalThis.__rainAgentHidden = null;
    return held.kept.length;
    """#

    /// Whether every condition given holds now: visible text, address or title contains
    /// the value, case-insensitively. A secret field's value is never part of the text.
    static let check = #"""
    function has(hay, needle) { return String(hay || '').toLowerCase().indexOf(String(needle).toLowerCase()) >= 0; }
    var ok = true;
    if (text != null) ok = ok && has(document.body ? document.body.innerText : '', text);
    if (url != null) ok = ok && has(location.href, url);
    if (title != null) ok = ok && has(document.title, title);
    return ok;
    """#
}
