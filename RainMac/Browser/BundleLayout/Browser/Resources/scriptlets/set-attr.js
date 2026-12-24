// name: set-attr
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var selector = "{{1}}";
    var attr = "{{2}}";
    var raw = "{{3}}";
    if (!selector || rainUnreplaced(selector) || !attr || rainUnreplaced(attr)) return;
    if (rainUnreplaced(raw)) raw = '';
    attr = attr.trim();
    var localName = attr.slice(attr.lastIndexOf(':') + 1).toLowerCase();
    if (/^on/.test(localName)) return;
    var copyName = null;
    var literal = null;
    if (raw.charAt(0) === '[' && raw.charAt(raw.length - 1) === ']' && raw.length > 2) {
      // Ordinary copies must not promote inert attributes into active content.
      // Safe literals below remain valid for every non-event target.
      if (/^(srcdoc|src|srcset|href|action|formaction|data|style|poster|background|codebase|ping|manifest|content|http-equiv|is|nonce|integrity|target)$/.test(localName)) return;
      // Copy only inert attributes; this also excludes SVG CSS presentation sinks.
      if (attr.indexOf(':') !== -1 || !/^(title|alt|id|class|role|aria-[a-z0-9-]+|data-[a-z0-9-]+)$/i.test(attr)) return;
      copyName = raw.slice(1, -1);
    } else if (raw === '' || /^(true|false)$/i.test(raw)) {
      literal = raw;
    } else if (/^-?\d+$/.test(raw)) {
      var n = parseInt(raw, 10);
      if (n < -32767 || n > 32767) return;
      literal = raw;
    } else {
      return;
    }
    function refused(el) {
      var svg = el.namespaceURI === 'http://www.w3.org/2000/svg';
      var tag = String(el.localName || '').toLowerCase();
      var animation = svg && /^(animate.*|set)$/.test(tag);
      if (animation && /^(attributename|values|from|to|by)$/.test(localName)) return true;
      if (!copyName) return false;
      if (svg && /^(script|use|a|image|feimage|animate.*|set)$/.test(tag)) return true;
      // Reject existing namespaced targets and sources, even with a null namespace prefix.
      if (copyName.indexOf(':') !== -1) return true;
      if (typeof el.getAttributeNode === 'function') {
        var target = el.getAttributeNode(attr), source = el.getAttributeNode(copyName);
        if ((target && target.namespaceURI !== null) || (source && source.namespaceURI !== null)) return true;
      }
      return false;
    }
    function valueFor(el) {
      if (copyName) return el.getAttribute(copyName);
      return literal;
    }
    function apply() {
      var nodes = [];
      try { nodes = document.querySelectorAll(selector); } catch (e) { return; }
      for (var i = 0; i < nodes.length; i++) {
        if (refused(nodes[i])) continue;
        var next = valueFor(nodes[i]);
        if (next == null) continue;
        // Copies are checked too; URL parsers ignore ASCII whitespace/control bytes.
        if (/javascript:/i.test(String(next).replace(/[\x00-\x20\x7f]/g, ''))) continue;
        if (nodes[i].getAttribute(attr) === next) continue;
        nodes[i].setAttribute(attr, next);
      }
    }
    apply();
    var root = document.documentElement || document;
    try {
      new MutationObserver(apply).observe(root, { childList: true, subtree: true, attributes: true });
    } catch (e) {}
  } catch (e) {}
})();
