// name: m3u-prune
// uses: response-text
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var needle = "{{1}}";
    var urlNeedle = "{{2}}";
    if (!needle || rainUnreplaced(needle)) return;
    if (rainUnreplaced(urlNeedle)) urlNeedle = '';
    // Build fresh matchers so /g and /y patterns cannot carry lastIndex from
    // one response or segment into the next.
    function matchesLine(text) { return rainValueTest(needle)(text); }
    function matchesURL(url) { return rainValueTest(urlNeedle)(url); }
    rainTransformResponses(matchesURL, function(text) {
      if (!/^#EXTM3U(?:\s|$)/.test(text)) return text;
      var newline = text.indexOf('\r\n') >= 0 ? '\r\n' : '\n';
      var lines = text.split(/\r?\n/);
      var removed = new Set();
      // Only remove media segment records. Never strip playlist headers or
      // master-playlist variant declarations on an incidental pattern match.
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].indexOf('#EXTINF:') !== 0) continue;
        var end = i + 1;
        while (end < lines.length && lines[end].charAt(0) === '#') end++;
        if (end >= lines.length || !lines[end]) continue;
        if (!matchesLine(lines.slice(i, end + 1).join('\n'))) continue;
        for (var j = i; j <= end; j++) removed.add(j);
        if (lines[end + 1] === '#EXT-X-DISCONTINUITY') removed.add(end + 1);
        i = end;
      }
      if (!removed.size) return text;
      return lines.filter(function(_, index) { return !removed.has(index); }).join(newline);
    });
  } catch (e) {}
})();
