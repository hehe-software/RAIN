// name: trusted-set-cookie
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var name = "{{1}}", value = "{{2}}", expires = "{{3}}", path = "{{4}}";
    if (!name || rainUnreplaced(name)) return;
    if (rainUnreplaced(value)) value = '';
    if (value === '$now$') value = String(Date.now());
    if (value === '$currentDate$') value = new Date().toUTCString();
    var extra = rainExtraArgs(["{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}", "{{10}}"]);
    if (extra.dontOverwrite === '1' && document.cookie.split(/;\s*/).some(function(pair) {
      return pair.split('=')[0] === encodeURIComponent(name);
    })) return;
    var cookie = encodeURIComponent(name) + '=' + encodeURIComponent(value);
    if (!path || rainUnreplaced(path)) path = '/';
    if (path !== 'none') {
      if (path.charAt(0) !== '/' || /[;\r\n]/.test(path)) return;
      cookie += '; path=' + path;
    }
    if (expires && !rainUnreplaced(expires)) {
      var seconds = expires === '1day' ? 86400 : expires === '1year' ? 31536000 : Number(expires);
      if (!Number.isFinite(seconds)) return;
      cookie += '; expires=' + new Date(Date.now() + seconds * 1000).toUTCString();
    }
    if (extra.domain) {
      if (!/^\.?[a-z0-9.-]+$/i.test(extra.domain)) return;
      cookie += '; domain=' + extra.domain;
    }
    if (/^__(?:Host|Secure)-/.test(name)) cookie += '; Secure';
    document.cookie = cookie;
    if (extra.reload === '1' && document.cookie.split(/;\s*/).some(function(pair) {
      return pair === encodeURIComponent(name) + '=' + encodeURIComponent(value);
    })) window.location.reload();
  } catch (e) {}
})();
