// name: href-sanitizer
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var sel = "{{1}}";
    var source = "{{2}}";
    if (!sel || sel.indexOf('{{') === 0) return;
    function urlFrom(el) {
      if (!source || source.indexOf('{{') === 0 || source === 'text') return (el.textContent || '').trim();
      if (source.charAt(0) === '?' ) {
        try { return new URL(el.href, location.href).searchParams.get(source.slice(1)) || ''; } catch (e) { return ''; }
      }
      if (source.charAt(0) === '[' && source.slice(-1) === ']') {
        return el.getAttribute(source.slice(1, -1)) || '';
      }
      return el.getAttribute(source) || '';
    }
    function safeURL(value) {
      // Require an absolute web URL in every source mode, including query extraction.
      if (!/^https?:\/\//i.test(value)) return '';
      try {
        var parsed = new URL(value, location.href);
        return parsed.protocol === 'http:' || parsed.protocol === 'https:' ? parsed.href : '';
      } catch (e) { return ''; }
    }
    function apply() {
      var nodes = [];
      try { nodes = document.querySelectorAll(sel); } catch (e) { return; }
      for (var i = 0; i < nodes.length; i++) {
        var el = nodes[i];
        if (el.namespaceURI !== 'http://www.w3.org/1999/xhtml' ||
            (el.localName !== 'a' && el.localName !== 'area')) continue;
        var u = safeURL(urlFrom(el));
        if (u) el.setAttribute('href', u);
      }
    }
    apply();
    new MutationObserver(apply).observe(document.documentElement, { childList: true, subtree: true });
  } catch (e) {}
})();
