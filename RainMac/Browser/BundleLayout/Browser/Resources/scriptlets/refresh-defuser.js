// name: refresh-defuser
// aliases: prevent-refresh
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var raw = "{{1}}";
    var fixed = null;
    if (raw && !rainUnreplaced(raw)) {
      var parsed = parseFloat(raw);
      if (!isNaN(parsed) && parsed >= 0) fixed = parsed;
    }
    var seen = [];
    function seconds(content) {
      var match = /^\s*(\d+(?:\.\d+)?)/.exec(String(content || ''));
      return match ? parseFloat(match[1]) : 0;
    }
    function disarm(node) {
      if (!node || seen.indexOf(node) !== -1) return;
      var equiv = (node.getAttribute('http-equiv') || '').toLowerCase();
      if (equiv !== 'refresh') return;
      seen.push(node);
      var delay = fixed != null ? fixed : seconds(node.getAttribute('content'));
      try { node.parentNode.removeChild(node); } catch (e) {}
      setTimeout(function() { try { window.stop(); } catch (e) {} }, delay * 1000);
    }
    function scan() {
      var nodes = [];
      try { nodes = document.querySelectorAll('meta[http-equiv]'); } catch (e) { return; }
      for (var i = 0; i < nodes.length; i++) disarm(nodes[i]);
    }
    scan();
    var root = document.documentElement || document;
    try { new MutationObserver(scan).observe(root, { childList: true, subtree: true }); } catch (e) {}
  } catch (e) {}
})();
