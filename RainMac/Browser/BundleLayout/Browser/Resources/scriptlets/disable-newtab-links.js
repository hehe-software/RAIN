// name: disable-newtab-links
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    function disarm(node) {
      if (!node || !node.getAttribute) return;
      var target = (node.getAttribute('target') || '').toLowerCase();
      if (!target || target === '_self' || target === '_parent' || target === '_top') return;
      node.setAttribute('target', '_self');
    }
    function scan() {
      var nodes = [];
      try { nodes = document.querySelectorAll('[target]'); } catch (e) { return; }
      for (var i = 0; i < nodes.length; i++) disarm(nodes[i]);
    }
    scan();
    var root = document.documentElement || document;
    try {
      new MutationObserver(scan).observe(root, { childList: true, subtree: true, attributes: true, attributeFilter: ['target'] });
    } catch (e) {}
    document.addEventListener('click', function(ev) {
      var node = ev.target;
      if (!node || !node.closest) return;
      try { node = node.closest('a, area, form'); } catch (e) { return; }
      disarm(node);
    }, true);
  } catch (e) {}
})();
