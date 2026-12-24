// name: trusted-click-element
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var selectorsRaw = "{{1}}";
    var extraMatch = "{{2}}";
    var delayRaw = "{{3}}";
    if (!selectorsRaw || rainUnreplaced(selectorsRaw)) return;
    if (rainUnreplaced(extraMatch)) extraMatch = '';
    var selectors = selectorsRaw.split(/\s*,\s*/).filter(Boolean);
    if (!selectors.length) return;
    var delay = 0;
    if (delayRaw && !rainUnreplaced(delayRaw)) {
      delay = parseInt(delayRaw, 10);
      if (isNaN(delay) || delay < 0) delay = 0;
    }
    var doneSel = 0;
    var seen = [];
    var observer = null;
    var poll = null;
    var deadline = 0;
    function stop() {
      if (observer) {
        try { observer.disconnect(); } catch (e) {}
        observer = null;
      }
      if (poll) {
        clearInterval(poll);
        poll = null;
      }
    }
    function tick() {
      if (Date.now() > deadline) {
        stop();
        return;
      }
      while (doneSel < selectors.length) {
        var nodes;
        try { nodes = document.querySelectorAll(selectors[doneSel]); } catch (e) {
          doneSel += 1;
          continue;
        }
        if (!nodes.length) break;
        for (var i = 0; i < nodes.length; i++) {
          var el = nodes[i];
          if (seen.indexOf(el) !== -1) continue;
          seen.push(el);
          try { el.click(); } catch (e) {}
        }
        doneSel += 1;
      }
      if (doneSel >= selectors.length) stop();
    }
    function start() {
      deadline = Date.now() + 10000;
      try {
        observer = new MutationObserver(tick);
        var root = document.documentElement || document;
        observer.observe(root, { subtree: true, childList: true, attributes: true });
      } catch (e) {}
      poll = setInterval(tick, 250);
      tick();
    }
    if (delay) setTimeout(start, delay);
    else start();
  } catch (e) {}
})();
