// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
    // JSONPath subset for the json-edit / edit-*-object scriptlets. Query grammar:
    //   segments: $  .name  ..name  .*  ..*  [n]  [-n]  [*]  [?filter]
    //   filter:   optional ! then a relative path, then optional op and operand
    //             ops: == != ^= $= *= < <= > >=  or  =/regex/flags
    //             operands: JSON literal, 'string', "string"
    //   action:   none = remove matched keys; =json assign; +=json merge; =repl({regex,flags,replacement})
    //   ${now} inside an assigned string is replaced by the current time in ms (uBO keeps the string type).
    // Non-trusted scriptlets pass allowAssign=false and only remove.
    function rainJPIsObj(v) { return v !== null && typeof v === 'object'; }
    function rainJPClone(v) { try { return JSON.parse(JSON.stringify(v)); } catch (e) { return v; } }
    function rainJPSkipWS(s, i) { while (i < s.length && /\s/.test(s.charAt(i))) i++; return i; }
    function rainJPReadName(s, i) {
      var j = i;
      while (j < s.length && '.[]=+<>!^$*'.indexOf(s.charAt(j)) === -1 && !/\s/.test(s.charAt(j))) j++;
      return { name: s.slice(i, j), next: j };
    }
    function rainJPMatchBracket(s, i) {
      // s[i] === '['; returns index of the matching ']' honouring strings and nesting.
      var depth = 0, quote = null, j = i;
      for (; j < s.length; j++) {
        var c = s.charAt(j);
        if (quote) {
          if (c === '\\') { j++; continue; }
          if (c === quote) quote = null;
          continue;
        }
        if (c === '"' || c === "'") { quote = c; continue; }
        if (c === '[' || c === '{' || c === '(') depth++;
        else if (c === ']' || c === '}' || c === ')') { depth--; if (depth === 0) return j; }
      }
      return -1;
    }
    function rainJPParseOperand(raw) {
      raw = raw.replace(/^\s+|\s+$/g, '');
      if (raw.charAt(0) === '/') {
        var k = raw.lastIndexOf('/');
        if (k > 0) {
          try { return { regex: new RegExp(raw.slice(1, k), raw.slice(k + 1)) }; } catch (e) { return null; }
        }
        return null;
      }
      if ((raw.charAt(0) === "'" && raw.charAt(raw.length - 1) === "'")) raw = '"' + raw.slice(1, -1).replace(/"/g, '\\"') + '"';
      try { return { value: JSON.parse(raw) }; } catch (e) { return { value: raw }; }
    }
    function rainJPParseFilter(inner) {
      // inner: text between [? and ]
      var neg = false, i = rainJPSkipWS(inner, 0);
      if (inner.charAt(i) === '!') { neg = true; i = rainJPSkipWS(inner, i + 1); }
      if (inner.charAt(i) === '(' && inner.charAt(inner.length - 1) === ')') { inner = inner.slice(i + 1, -1); i = 0; }
      // split path from operator: scan for an operator outside brackets/strings
      var depth = 0, quote = null, opAt = -1, op = null;
      var ops = ['==', '!=', '^=', '$=', '*=', '<=', '>=', '<', '>', '='];
      for (var j = i; j < inner.length; j++) {
        var c = inner.charAt(j);
        if (quote) { if (c === '\\') { j++; continue; } if (c === quote) quote = null; continue; }
        if (c === '"' || c === "'") { quote = c; continue; }
        if (c === '[') { depth++; continue; }
        if (c === ']') { depth--; continue; }
        if (depth) continue;
        for (var o = 0; o < ops.length; o++) {
          if (inner.substr(j, ops[o].length) === ops[o]) { opAt = j; op = ops[o]; break; }
        }
        if (opAt >= 0) break;
      }
      var pathText = opAt >= 0 ? inner.slice(i, opAt) : inner.slice(i);
      var path = rainJPParse(pathText.replace(/\s+$/, ''), true);
      if (!path) return null;
      var filter = { neg: neg, path: path.segments, op: null, operand: null };
      if (opAt >= 0) {
        var operandText = inner.slice(opAt + op.length);
        if (op === '=' && operandText.replace(/^\s+/, '').charAt(0) !== '/') return null;
        var operand = rainJPParseOperand(operandText);
        if (!operand) return null;
        filter.op = op === '=' ? 'regex' : op;
        filter.operand = operand;
      }
      return filter;
    }
    function rainJPParseAction(text) {
      text = text.replace(/^\s+|\s+$/g, '');
      if (!text) return { kind: 'remove' };
      var merge = text.indexOf('+=') === 0;
      var body = merge ? text.slice(2) : (text.charAt(0) === '=' ? text.slice(1) : null);
      if (body === null) return null;
      body = body.replace(/^\s+/, '');
      if (!merge && body.indexOf('repl(') === 0 && body.charAt(body.length - 1) === ')') {
        try {
          var spec = JSON.parse(body.slice(5, -1));
          if (!spec || typeof spec.regex !== 'string') return null;
          return { kind: 'repl', regex: new RegExp(spec.regex, typeof spec.flags === 'string' ? spec.flags : ''), replacement: typeof spec.replacement === 'string' ? spec.replacement : '' };
        } catch (e) { return null; }
      }
      if (body.indexOf('call(') === 0) return null;
      var value;
      try { value = JSON.parse(body); } catch (e) { return null; }
      return { kind: merge ? 'merge' : 'assign', value: value };
    }
    function rainJPParse(query, relative) {
      var s = String(query || ''), i = rainJPSkipWS(s, 0), segments = [], action = null;
      if (!relative && s.charAt(i) === '$') i++;
      while (i < s.length) {
        var c = s.charAt(i);
        if (c === '.') {
          if (s.charAt(i + 1) === '.') {
            var d = rainJPReadName(s, i + 2);
            if (!d.name && s.charAt(i + 2) !== '*') return null;
            if (s.charAt(i + 2) === '*') { segments.push({ type: 'descendant', name: '*' }); i += 3; }
            else { segments.push({ type: 'descendant', name: d.name }); i = d.next; }
            continue;
          }
          if (s.charAt(i + 1) === '*') { segments.push({ type: 'child', name: '*' }); i += 2; continue; }
          var n = rainJPReadName(s, i + 1);
          if (!n.name) return null;
          segments.push({ type: 'child', name: n.name });
          i = n.next;
          continue;
        }
        if (c === '[') {
          var end = rainJPMatchBracket(s, i);
          if (end < 0) return null;
          var inner = s.slice(i + 1, end);
          if (inner.charAt(0) === '?') {
            var f = rainJPParseFilter(inner.slice(1));
            if (!f) return null;
            segments.push({ type: 'filter', filter: f });
          } else if (inner === '*') {
            segments.push({ type: 'child', name: '*' });
          } else if (/^-?\d+$/.test(inner)) {
            segments.push({ type: 'index', index: parseInt(inner, 10) });
          } else {
            return null;
          }
          i = end + 1;
          continue;
        }
        if (relative) return null;
        action = rainJPParseAction(s.slice(i));
        if (!action) return null;
        break;
      }
      if (!relative && !action) action = { kind: 'remove' };
      return { segments: segments, action: action };
    }
    function rainJPDescend(node, name, out) {
      if (!rainJPIsObj(node)) return;
      var keys = Object.keys(node);
      for (var k = 0; k < keys.length; k++) {
        var key = keys[k];
        if (name === '*' || key === name) out.push({ parent: node, key: key, value: node[key] });
        rainJPDescend(node[key], name, out);
      }
    }
    function rainJPStep(matches, seg) {
      var out = [];
      for (var m = 0; m < matches.length; m++) {
        var cur = matches[m], v = cur.value;
        if (seg.type === 'child') {
          if (!rainJPIsObj(v)) continue;
          if (seg.name === '*') {
            var ks = Object.keys(v);
            for (var a = 0; a < ks.length; a++) out.push({ parent: v, key: ks[a], value: v[ks[a]] });
          } else if (rainOwn(v, seg.name)) {
            out.push({ parent: v, key: seg.name, value: v[seg.name] });
          }
        } else if (seg.type === 'descendant') {
          rainJPDescend(v, seg.name, out);
        } else if (seg.type === 'index') {
          if (!Array.isArray(v)) continue;
          var idx = seg.index < 0 ? v.length + seg.index : seg.index;
          if (idx >= 0 && idx < v.length) out.push({ parent: v, key: idx, value: v[idx] });
        } else if (seg.type === 'filter') {
          if (rainJPTest(v, seg.filter)) out.push(cur);
        }
      }
      return out;
    }
    function rainJPCompare(actual, f) {
      var op = f.op;
      if (op === 'regex') return typeof actual === 'string' && f.operand.regex.test(actual);
      var expected = f.operand.value;
      if (op === '==') return actual === expected;
      if (op === '!=') return actual !== expected;
      if (typeof actual === 'string' && typeof expected === 'string') {
        if (op === '^=') return actual.indexOf(expected) === 0;
        if (op === '$=') return actual.length >= expected.length && actual.lastIndexOf(expected) === actual.length - expected.length;
        if (op === '*=') return actual.indexOf(expected) !== -1;
      }
      if (typeof actual === 'number' && typeof expected === 'number') {
        if (op === '<') return actual < expected;
        if (op === '<=') return actual <= expected;
        if (op === '>') return actual > expected;
        if (op === '>=') return actual >= expected;
      }
      return false;
    }
    function rainJPTest(value, f) {
      var found = [{ parent: null, key: null, value: value }];
      for (var s = 0; s < f.path.length && found.length; s++) found = rainJPStep(found, f.path[s]);
      var ok = false;
      for (var r = 0; r < found.length; r++) {
        if (found[r].value === undefined) continue;
        if (!f.op || rainJPCompare(found[r].value, f)) { ok = true; break; }
      }
      return f.neg ? !ok : ok;
    }
    // Applies a parsed query to root. Returns the number of edits.
    function rainJPApply(root, parsed, allowAssign) {
      if (!parsed || !rainJPIsObj(root)) return 0;
      var action = parsed.action;
      if (action.kind !== 'remove' && !allowAssign) return 0;
      var found = [{ parent: null, key: null, value: root }];
      for (var s = 0; s < parsed.segments.length && found.length; s++) found = rainJPStep(found, parsed.segments[s]);
      var edits = 0;
      if (action.kind === 'remove') {
        var byArray = [];
        for (var r = found.length - 1; r >= 0; r--) {
          var m = found[r];
          if (!m.parent) continue;
          if (Array.isArray(m.parent)) { byArray.push(m); continue; }
          if (rainOwn(m.parent, m.key)) { delete m.parent[m.key]; edits++; }
        }
        byArray.sort(function(a, b) { return b.key - a.key; });
        for (var x = 0; x < byArray.length; x++) {
          var am = byArray[x];
          if (am.key < am.parent.length) { am.parent.splice(am.key, 1); edits++; }
        }
        return edits;
      }
      for (var q = 0; q < found.length; q++) {
        var t = found[q];
        if (action.kind === 'assign') {
          if (!t.parent) continue;
          var assigned = rainJPClone(action.value);
          if (typeof assigned === 'string' && assigned.indexOf('${now}') !== -1) assigned = assigned.replace('${now}', String(Date.now()));
          t.parent[t.key] = assigned;
          edits++;
        } else if (action.kind === 'merge') {
          var target = t.value;
          if (Array.isArray(target) && Array.isArray(action.value)) { for (var y = 0; y < action.value.length; y++) target.push(rainJPClone(action.value[y])); edits++; }
          else if (rainJPIsObj(target) && rainJPIsObj(action.value) && !Array.isArray(action.value)) {
            var mk = Object.keys(action.value);
            for (var z = 0; z < mk.length; z++) target[mk[z]] = rainJPClone(action.value[mk[z]]);
            edits++;
          }
        } else if (action.kind === 'repl') {
          if (!t.parent || typeof t.value !== 'string') continue;
          var replaced = t.value.replace(action.regex, action.replacement);
          if (replaced !== t.value) { t.parent[t.key] = replaced; edits++; }
        }
      }
      return edits;
    }
    function rainJPResolveChain(chain) {
      var parts = String(chain).split('.'), owner = window;
      for (var i = 0; i < parts.length - 1; i++) {
        if (owner == null) return null;
        owner = owner[parts[i]];
      }
      if (owner == null) return null;
      var method = parts[parts.length - 1];
      if (typeof owner[method] !== 'function') return null;
      return { owner: owner, method: method };
    }
