// name: trusted-create-html
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var selector = "{{1}}";
    var html = "{{2}}";
    var third = "{{3}}";
    var extra = rainExtraArgs([third, "{{4}}", "{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}"]);
    if (!selector || rainUnreplaced(selector) || !html || rainUnreplaced(html)) return;
    var duration = 0;
    if (third && !rainUnreplaced(third) && /^-?\d+$/.test(third)) {
      duration = parseInt(third, 10);
      if (isNaN(duration) || duration < 0) duration = 0;
    }
    var filled = typeof WeakSet === 'function' ? new WeakSet() : [];
    function marked(el) {
      if (filled.add) return filled.has(el);
      return filled.indexOf(el) !== -1;
    }
    function mark(el) {
      if (filled.add) filled.add(el);
      else filled.push(el);
    }
    function mount(parent) {
      if (marked(parent)) return;
      mark(parent);
      var doc;
      try { doc = new DOMParser().parseFromString(html, 'text/html'); } catch (e) { return; }
      var nodes = doc.body ? Array.prototype.slice.call(doc.body.childNodes) : [];
      var added = [];
      for (var i = 0; i < nodes.length; i++) {
        try {
          var node = document.importNode(nodes[i], true);
          parent.appendChild(node);
          added.push(node);
        } catch (e) {}
      }
      if (duration > 0) {
        setTimeout(function() {
          for (var j = 0; j < added.length; j++) {
            try { if (added[j].parentNode) added[j].parentNode.removeChild(added[j]); } catch (e) {}
          }
        }, duration);
      }
    }
    function scan() {
      var nodes = [];
      try { nodes = document.querySelectorAll(selector); } catch (e) { return; }
      for (var i = 0; i < nodes.length; i++) mount(nodes[i]);
    }
    function start() {
      scan();
      var root = document.documentElement || document;
      try { new MutationObserver(scan).observe(root, { childList: true, subtree: true }); } catch (e) {}
    }
    var when = extra.runAt || '';
    if (when === 'interactive' || when === 'end' || when === '2') {
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start);
      else start();
    } else if (when === 'complete' || when === 'idle' || when === '3') {
      if (document.readyState === 'complete') start();
      else window.addEventListener('load', start);
    } else {
      start();
    }
  } catch (e) {}
})();
