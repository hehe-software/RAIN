// name: trusted-set-attr
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var selector = "{{1}}";
    var attr = "{{2}}";
    var value = "{{3}}";
    if (!selector || rainUnreplaced(selector) || !attr || rainUnreplaced(attr)) return;
    if (rainUnreplaced(value)) value = '';
    function apply() {
      var nodes = [];
      try { nodes = document.querySelectorAll(selector); } catch (e) { return; }
      for (var i = 0; i < nodes.length; i++) {
        if (nodes[i].getAttribute(attr) === value) continue;
        nodes[i].setAttribute(attr, value);
      }
    }
    apply();
    var root = document.documentElement || document;
    try {
      new MutationObserver(apply).observe(root, { childList: true, subtree: true, attributes: true });
    } catch (e) {}
  } catch (e) {}
})();
