// name: set-session-storage-item
// uses: safe-item-value
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var key = "{{1}}";
    var raw = "{{2}}";
    if (!key || rainUnreplaced(key)) return;
    if (rainUnreplaced(raw)) return;
    var safe = rainSafeItemValue(raw);
    if (!safe) return; // Disallowed ordinary values must have no effect.
    if (safe.remove) sessionStorage.removeItem(key);
    else sessionStorage.setItem(key, safe.value);
  } catch (e) {}
})();
