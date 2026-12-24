// name: popads.net
// aliases: popads
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    ['PopAds', 'popns'].forEach(function(name) {
      try {
        Object.defineProperty(window, name, {
          configurable: false,
          enumerable: false,
          get: function() { return undefined; },
          set: function() { throw new ReferenceError(name); }
        });
      } catch (e) {}
    });
  } catch (e) {}
})();
