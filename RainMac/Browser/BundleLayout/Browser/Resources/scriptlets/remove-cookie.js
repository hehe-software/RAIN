// name: remove-cookie
// aliases: cookie-remover
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var needle = "{{1}}";
    function wipe() {
      var parts = (document.cookie || '').split(';');
      for (var i = 0; i < parts.length; i++) {
        var name = parts[i].split('=')[0].trim();
        if (!name) continue;
        var hit = !needle || needle.indexOf('{{') === 0 || name.indexOf(needle) !== -1;
        if (hit) {
          document.cookie = name + '=;expires=Thu, 01 Jan 1970 00:00:00 GMT;path=/';
        }
      }
    }
    wipe();
    setInterval(wipe, 1000);
  } catch (e) {}
})();
