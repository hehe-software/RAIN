// name: trusted-set-session-storage-item
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var key = "{{1}}";
    var val = "{{2}}";
    if (!key || key.indexOf('{{') === 0) return;
    if (val === '$remove$' || val === '$remove' || val === '$destroy') sessionStorage.removeItem(key);
    else sessionStorage.setItem(key, val.indexOf('{{') === 0 ? '' : val);
  } catch (e) {}
})();
