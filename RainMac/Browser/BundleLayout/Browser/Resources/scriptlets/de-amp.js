// name: de-amp
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Brave's lists still inject de-amp. Brave's body only acted when a page-level
// deAmpEnabled global was set, which Rain never sets, and it derived from GPL
// code, so Rain ships this no-op under the same name.
(function() {})();
