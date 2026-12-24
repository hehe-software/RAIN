// name: remove-attr
// aliases: ra
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var attrs = "{{1}}";
    var sel = "{{2}}";
    if (!attrs || attrs.indexOf('{{') === 0) return;
    if (!sel || sel.indexOf('{{') === 0) sel = '*';
    var names = attrs.split(/\s+/).filter(Boolean);
    function apply() {
      var nodes = [];
      try { nodes = document.querySelectorAll(sel); } catch (e) { return; }
      for (var i = 0; i < nodes.length; i++) {
        for (var j = 0; j < names.length; j++) nodes[i].removeAttribute(names[j]);
      }
    }
    apply();
    new MutationObserver(apply).observe(document.documentElement, { childList: true, subtree: true });
  } catch (e) {}
})();
