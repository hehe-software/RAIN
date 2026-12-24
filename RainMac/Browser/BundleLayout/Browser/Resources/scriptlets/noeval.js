// name: noeval
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    window.eval = rainWrap(function() { return undefined; }, window.eval);
  } catch (e) {}
})();
