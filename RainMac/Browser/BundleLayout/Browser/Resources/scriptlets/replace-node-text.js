// name: replace-node-text
// aliases: rpnt, trusted-rpnt, trusted-replace-node-text
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
(function() {
  try {
    var nodeName = "{{1}}";
    var pattern = "{{2}}";
    var repl = "{{3}}";
    var extra = rainExtraArgs(["{{4}}", "{{5}}", "{{6}}", "{{7}}", "{{8}}", "{{9}}"]);
    if (!nodeName || rainUnreplaced(nodeName)) return;
    if (!pattern || rainUnreplaced(pattern)) return;
    if (rainUnreplaced(repl)) repl = '';
    var includesPat = extra.includes || extra.condition;
    var excludesPat = extra.excludes;
    var sedLeft = extra.sedCount ? (parseInt(extra.sedCount, 10) || 0) : 0;
    var stay = extra.stay && !rainUnreplaced(extra.stay);
    var quitAfter = parseInt(extra.quitAfter, 10);
    var nodeNameLower = String(nodeName).toLowerCase();
    var stopped = false;
    var inApply = false;
    var ob = null;
    function nameOk(node) {
      if (!node || !node.nodeName) return false;
      if (nodeName.charAt(0) === '/') return rainValueTest(nodeName)(node.nodeName);
      return String(node.nodeName).toLowerCase() === nodeNameLower;
    }
    function apply(node) {
      if (stopped || !node) return;
      if (typeof document !== 'undefined' && node === document.currentScript) return;
      if (!nameOk(node)) return;
      var before;
      try { before = node.textContent; } catch (e) { return; }
      if (before == null) before = node.nodeValue;
      if (before == null) return;
      before = String(before);
      if (!rainIncludesOk(includesPat, before)) return;
      if (excludesPat && !rainUnreplaced(excludesPat) && rainValueTest(excludesPat)(before)) return;
      if (pattern !== '*' && !rainValueTest(pattern)(before)) return;
      var after = rainReplace(pattern, repl, before);
      if (after === before) return;
      inApply = true;
      try {
        rainSetNodeText(node, after);
      } catch (e2) {}
      inApply = false;
      if (sedLeft) {
        sedLeft -= 1;
        if (sedLeft === 0) stop();
      }
    }
    function visit(node) {
      if (stopped || !node) return;
      var kids = node.childNodes;
      var copy = [];
      if (kids) for (var i = 0; i < kids.length; i++) copy.push(kids[i]);
      var matched = nameOk(node);
      apply(node);
      if (stopped) return;
      if (matched && node.nodeType !== 3) return;
      for (var j = 0; j < copy.length; j++) visit(copy[j]);
    }
    function onMutations(muts) {
      if (inApply || stopped || !muts) return;
      for (var i = 0; i < muts.length; i++) {
        var m = muts[i];
        if (m.type === 'characterData' && m.target) {
          if (nameOk(m.target)) apply(m.target);
          else if (m.target.parentNode) apply(m.target.parentNode);
        }
        var added = m.addedNodes;
        if (!added) continue;
        for (var j = 0; j < added.length; j++) visit(added[j]);
      }
    }
    function stop() {
      if (stopped) return;
      stopped = true;
      if (ob) {
        try { onMutations(ob.takeRecords()); } catch (e) {}
        try { ob.disconnect(); } catch (e2) {}
        ob = null;
      }
    }
    var root = document.documentElement || document;
    if (typeof MutationObserver === 'function') {
      try {
        ob = new MutationObserver(onMutations);
        ob.observe(root, { childList: true, subtree: true, characterData: true });
      } catch (e3) {}
    }
    if (root) visit(root);
    if (!stay) {
      function go() {
        if (!isNaN(quitAfter) && quitAfter > 0) setTimeout(stop, quitAfter);
        else stop();
      }
      var rs = document.readyState;
      if (rs === 'interactive' || rs === 'complete') go();
      else if (document.addEventListener) document.addEventListener('DOMContentLoaded', go);
    }
  } catch (e) {}
})();
