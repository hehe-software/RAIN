// name: set-cookie
// uses: safe-item-value
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var name = "{{1}}";
    var val = "{{2}}";
    if (!name || name.indexOf('{{') === 0) return;
    if (rainUnreplaced(val)) return;
    var safe = rainSafeItemValue(val);
    if (!safe) return;
    // No Domain or caller-supplied attributes; the browser selects the current path.
    var cookie = encodeURIComponent(name) + '=' + encodeURIComponent(safe.remove ? '' : safe.value);
    if (safe.remove) cookie += '; Max-Age=0';
    document.cookie = cookie;
  } catch (e) {}
})();
