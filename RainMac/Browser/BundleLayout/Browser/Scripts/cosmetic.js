// Copyright (c) 2024 The Brave Authors. All rights reserved.
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Ported from Brave iOS content_cosmetic_ios.js and procedural_filters.ts.

"use strict";

(function() {
  if (!window.__rain__) {
    return;
  }
  if (window.__rainCosmetic) {
    return;
  }
  Object.defineProperty(window, "__rainCosmetic", {
    enumerable: false,
    configurable: false,
    writable: false,
    value: true
  });

  var DEBUG = $<debug>;
  var BLOCK_EPOCH = $<block_epoch>;
  var embeddedPayload = $<payload>;

  // ---------------------------------------------------------------------------
  // Procedural filters (port of Brave procedural_filters.ts)
  // ---------------------------------------------------------------------------

  var W = window;

  function _asHTMLElement(node) {
    return node instanceof HTMLElement ? node : null;
  }

  function _compileRegEx(regexText) {
    var regexParts = regexText.split("/");
    return new W.RegExp(regexParts[1], regexParts[2]);
  }

  function _testMatches(test, value, exact) {
    if (test[0] === "/") {
      return value.match(_compileRegEx(test)) !== null;
    }
    if (test === "") {
      return value.trim() === "";
    }
    if (exact) {
      return value === test;
    }
    return value.indexOf(test) !== -1;
  }

  function _extractKeyFromStr(text) {
    var quotedTerminator = '"=';
    var unquotedTerminator = "=";
    var isQuotedCase = text[0] === '"';
    var terminator = isQuotedCase ? quotedTerminator : unquotedTerminator;
    var needlePosition = isQuotedCase ? 1 : 0;
    var indexOfTerminator = text.indexOf(terminator, needlePosition);
    if (indexOfTerminator === -1) {
      var key = text;
      if (isQuotedCase) {
        if (text[text.length - 1] !== '"') {
          throw new Error("Quoted value does not terminate with quote");
        }
        key = text.slice(1, text.length - 1);
      }
      return [key, undefined];
    }
    return [text.slice(needlePosition, indexOfTerminator), indexOfTerminator + terminator.length];
  }

  function _extractValueFromStr(text, uriEncode, needlePosition) {
    needlePosition = needlePosition || 0;
    var isQuotedCase = text[needlePosition] === '"';
    var endIndex;
    if (isQuotedCase) {
      needlePosition += 1;
      endIndex = text.length - 1;
    } else {
      endIndex = text.length;
    }
    var testCaseStr = text.slice(needlePosition, endIndex);
    if (uriEncode) {
      testCaseStr = testCaseStr.replace(/\P{ASCII}/gu, function(c) {
        return encodeURIComponent(c);
      });
    }
    return testCaseStr;
  }

  function _extractValueMatchRuleFromStr(text, uriEncode, needlePosition) {
    var testCaseStr = _extractValueFromStr(text, uriEncode, needlePosition);
    return function(value, exact) {
      return _testMatches(testCaseStr, value, exact);
    };
  }

  function _parseKeyValueMatchRules(arg) {
    var parsed = _extractKeyFromStr(arg);
    var key = parsed[0];
    var needlePos = parsed[1];
    var keyMatchRule = function(v) { return _testMatches(key, v, true); };
    var valueMatchRule;
    if (needlePos !== undefined) {
      var value = _extractValueFromStr(arg, false, needlePos);
      valueMatchRule = function(v) { return _testMatches(value, v, true); };
    }
    return [keyMatchRule, valueMatchRule];
  }

  function _parseCSSInstruction(arg) {
    var rs = arg.split(":");
    if (rs.length !== 2) {
      throw new Error("Unexpected format for a CSS rule: " + arg);
    }
    return [rs[0].trim(), rs[1].trim()];
  }

  function _allOtherSiblings(element) {
    if (!element.parentNode) {
      return [];
    }
    var siblings = Array.from(element.parentNode.children);
    var other = [];
    for (var i = 0; i < siblings.length; i++) {
      if (siblings[i] === element) continue;
      var el = _asHTMLElement(siblings[i]);
      if (el) other.push(el);
    }
    return other;
  }

  function _nextSiblingElement(element) {
    if (!element.parentNode) return null;
    var siblings = W.Array.from(element.parentNode.children);
    var indexOfElm = siblings.indexOf(element);
    return _asHTMLElement(siblings[indexOfElm + 1]);
  }

  function _allChildren(element) {
    return W.Array.from(element.children).map(_asHTMLElement).filter(function(e) { return e !== null; });
  }

  function _allChildrenRecursive(element) {
    return W.Array.from(element.querySelectorAll(":scope *")).map(_asHTMLElement).filter(function(e) { return e !== null; });
  }

  function _stripCssOperator(operator, selector) {
    if (selector[0] !== operator) {
      throw new Error("Expected to find " + operator + " in initial position of " + selector);
    }
    return selector.replace(operator, "").trimStart();
  }

  function operatorCssSelector(selector, element) {
    var trimmedSelector = selector.trimStart();
    if (trimmedSelector.charAt(0) === "+") {
      var subOperator = _stripCssOperator("+", trimmedSelector);
      var nextSibNode = _nextSiblingElement(element);
      if (nextSibNode === null) return [];
      return nextSibNode.matches(subOperator) ? [nextSibNode] : [];
    } else if (trimmedSelector.charAt(0) === "~") {
      var sub = _stripCssOperator("~", trimmedSelector);
      return _allOtherSiblings(element).filter(function(x) { return x.matches(sub); });
    } else if (trimmedSelector.charAt(0) === ">") {
      var childSel = _stripCssOperator(">", trimmedSelector);
      return _allChildren(element).filter(function(x) { return x.matches(childSel); });
    } else if (selector.charAt(0) === " ") {
      return Array.from(element.querySelectorAll(":scope " + trimmedSelector));
    }
    if (element.matches(selector)) {
      return [element];
    }
    return [];
  }

  function _hasPlainSelectorCase(selector, element) {
    return element.matches(selector) ? [element] : [];
  }

  function _hasProceduralSelectorCase(selector, element) {
    var shouldBeGreedy = selector[0] && selector[0].type !== "css-selector";
    var initElements = shouldBeGreedy ? _allChildrenRecursive(element) : [element];
    var matches = compileAndApplyProceduralSelector(selector, initElements);
    return matches.length === 0 ? [] : [element];
  }

  function operatorHas(instruction, element) {
    if (W.Array.isArray(instruction)) {
      return _hasProceduralSelectorCase(instruction, element);
    }
    return _hasPlainSelectorCase(instruction, element);
  }

  function operatorHasText(instruction, element) {
    var valueTest = _extractValueMatchRuleFromStr(instruction);
    return valueTest(element.innerText) ? [element] : [];
  }

  function operatorNot(instruction, element) {
    if (Array.isArray(instruction)) {
      var matches = compileAndApplyProceduralSelector(instruction, [element]);
      return matches.length === 0 ? [element] : [];
    }
    return element.matches(instruction) ? [] : [element];
  }

  function operatorMatchesProperty(instruction, element) {
    var rules = _parseKeyValueMatchRules(instruction);
    var keyTest = rules[0];
    var valueTest = rules[1];
    for (var propName in element) {
      if (!keyTest(propName)) continue;
      if (valueTest !== undefined && !valueTest(element[propName])) continue;
      return [element];
    }
    return [];
  }

  function operatorMinTextLength(instruction, element) {
    var minLength = +instruction;
    if (minLength !== minLength) {
      throw new Error("min-text-length: Invalid arg, " + instruction);
    }
    return element.innerText.trim().length >= minLength ? [element] : [];
  }

  function operatorMatchesAttr(instruction, element) {
    var rules = _parseKeyValueMatchRules(instruction);
    var keyTest = rules[0];
    var valueTest = rules[1];
    var names = element.getAttributeNames();
    for (var i = 0; i < names.length; i++) {
      var attrName = names[i];
      if (!keyTest(attrName)) continue;
      var attrValue = element.getAttribute(attrName);
      if (attrValue === null || (valueTest !== undefined && !valueTest(attrValue))) continue;
      return [element];
    }
    return [];
  }

  function operatorMatchesCSS(beforeOrAfter, cssInstruction, element) {
    var parsed = _parseCSSInstruction(cssInstruction);
    var cssKey = parsed[0];
    var expectedVal = parsed[1];
    var elmStyle = W.getComputedStyle(element, beforeOrAfter);
    var styleValue = elmStyle.getPropertyValue(cssKey);
    if (styleValue === undefined) return [];
    var matched;
    if (expectedVal.charAt(0) === "/" && expectedVal.charAt(expectedVal.length - 1) === "/") {
      matched = styleValue.match(_compileRegEx(expectedVal)) !== null;
    } else {
      matched = expectedVal === styleValue;
    }
    return matched ? [element] : [];
  }

  function operatorMatchesMedia(instruction, element) {
    return W.matchMedia(instruction).matches ? [element] : [];
  }

  function operatorMatchesPath(instruction, element) {
    var pathAndQuery = W.location.pathname + W.location.search;
    var matchRule = _extractValueMatchRuleFromStr(instruction, true);
    return matchRule(pathAndQuery) ? [element] : [];
  }

  function _upwardIntCase(intNeedle, element) {
    if (intNeedle < 1 || intNeedle >= 256) {
      throw new Error("upward: invalid arg, " + intNeedle);
    }
    var currentElement = element;
    while (currentElement !== null && intNeedle > 0) {
      currentElement = currentElement.parentNode;
      intNeedle -= 1;
    }
    if (currentElement === null) return [];
    var htmlElement = _asHTMLElement(currentElement);
    return htmlElement === null ? [] : [htmlElement];
  }

  function _upwardProceduralSelectorCase(selector, element) {
    var childFilter = compileProceduralSelector(selector);
    var needle = element;
    while (needle !== null) {
      var currentElement = _asHTMLElement(needle);
      if (currentElement === null) break;
      var matches = applyCompiledSelector(childFilter, [currentElement]);
      if (matches.length !== 0) return [currentElement];
      needle = currentElement.parentNode;
    }
    return [];
  }

  function _upwardPlainSelectorCase(selector, element) {
    var needle = element;
    while (needle !== null) {
      var currentElement = _asHTMLElement(needle);
      if (currentElement === null) break;
      if (currentElement.matches(selector)) return [currentElement];
      needle = currentElement.parentNode;
    }
    return [];
  }

  function operatorUpward(instruction, element) {
    if (W.Number.isInteger(+instruction)) {
      return _upwardIntCase(+instruction, element);
    }
    if (W.Array.isArray(instruction)) {
      return _upwardProceduralSelectorCase(instruction, element);
    }
    return _upwardPlainSelectorCase(instruction, element);
  }

  function operatorXPath(instruction, element) {
    var result = W.document.evaluate(
      instruction,
      element,
      null,
      W.XPathResult.UNORDERED_NODE_ITERATOR_TYPE,
      null
    );
    var matches = [];
    var currentNode;
    while ((currentNode = result.iterateNext())) {
      var currentElement = _asHTMLElement(currentNode);
      if (currentElement !== null) matches.push(currentElement);
    }
    return matches;
  }

  var ruleTypeToFuncMap = {
    "contains": operatorHasText,
    "css-selector": operatorCssSelector,
    "has": operatorHas,
    "has-text": operatorHasText,
    "matches-attr": operatorMatchesAttr,
    "matches-css": operatorMatchesCSS.bind(undefined, null),
    "matches-css-after": operatorMatchesCSS.bind(undefined, "::after"),
    "matches-css-before": operatorMatchesCSS.bind(undefined, "::before"),
    "matches-media": operatorMatchesMedia,
    "matches-path": operatorMatchesPath,
    "matches-property": operatorMatchesProperty,
    "min-text-length": operatorMinTextLength,
    "not": operatorNot,
    "upward": operatorUpward,
    "xpath": operatorXPath
  };

  function compileProceduralSelector(operators) {
    var outputOperatorList = [];
    for (var i = 0; i < operators.length; i++) {
      var operator = operators[i];
      var anOperatorFunc = ruleTypeToFuncMap[operator.type];
      var args = [operator.arg];
      if (anOperatorFunc === undefined) {
        throw new Error("Not sure what to do with operator of type " + operator.type);
      }
      outputOperatorList.push({
        type: operator.type,
        func: anOperatorFunc.bind(undefined, args[0]),
        args: args
      });
    }
    return outputOperatorList;
  }

  var fastPathOperatorTypes = ["matches-media", "matches-path"];

  function _determineInitNodesAndIndex(selector, initNodes) {
    var nodesToConsider = [];
    var index = 0;
    var firstOperator = selector[0];
    var firstOperatorType = firstOperator && firstOperator.type;
    var firstArg = firstOperator && firstOperator.args[0];
    if (initNodes !== undefined) {
      nodesToConsider = W.Array.from(initNodes);
    } else if (firstOperatorType === "css-selector") {
      nodesToConsider = W.Array.from(W.document.querySelectorAll(firstArg));
      index += 1;
    } else if (firstOperatorType === "xpath") {
      nodesToConsider = operatorXPath(firstArg, W.document.documentElement);
      index += 1;
    } else {
      nodesToConsider = W.Array.from(W.document.all).filter(_asHTMLElement);
    }
    return [index, nodesToConsider];
  }

  function applyCompiledSelector(selector, initNodes) {
    var initState = _determineInitNodesAndIndex(selector, initNodes);
    var index = initState[0];
    var nodesToConsider = initState[1];
    var numOperators = selector.length;
    for (; nodesToConsider.length > 0 && index < numOperators; ++index) {
      var operator = selector[index];
      var operatorFunc = operator.func;
      var operatorType = operator.type;
      if (fastPathOperatorTypes.indexOf(operatorType) !== -1) {
        if (operatorFunc(nodesToConsider[0]).length === 0) {
          nodesToConsider = [];
        }
        continue;
      }
      var newNodesToConsider = [];
      for (var i = 0; i < nodesToConsider.length; i++) {
        newNodesToConsider = newNodesToConsider.concat(operatorFunc(nodesToConsider[i]));
      }
      nodesToConsider = newNodesToConsider;
    }
    return nodesToConsider;
  }

  function compileAndApplyProceduralSelector(selector, initElements) {
    return applyCompiledSelector(compileProceduralSelector(selector), initElements);
  }

  // ---------------------------------------------------------------------------
  // Cosmetic engine (port of Brave content_cosmetic_ios.js)
  // ---------------------------------------------------------------------------

  function throttle(func, delay) {
    var timerId = null;
    return function() {
      if (timerId === null) {
        func.apply(null, arguments);
        timerId = setTimeout(function() {
          timerId = null;
        }, delay);
      }
    };
  }

  function generateRandomAttr() {
    var min = Number.parseInt("a000000000", 36);
    var max = Number.parseInt("zzzzzzzzzz", 36);
    return Math.floor(Math.random() * (max - min) + min).toString(36);
  }

  function startCosmeticEngine(args, proceduralFilters) {
    var timeInMSBeforeStart = 0;
    var minAdTextChars = 30;
    var minAdTextWords = 5;
    var returnToMutationObserverIntervalMs = 10000;
    var selectorsPollingIntervalMs = 500;
    var selectorsPollingIntervalId;
    var currentMutationScore = 0;
    var scoreCalcIntervalMs = 1000;
    var currentMutationStartTime = performance.now();
    var notYetQueriedElements = [];
    var classIdWithoutHtmlOrBody = "[id]:not(html):not(body),[class]:not(html):not(body)";
    var globalStyleAttr = generateRandomAttr();
    var styleAttrMap = new Map();

    var CC = {
      allSelectors: new Set(),
      pendingSelectors: { ids: new Set(), classes: new Set() },
      alwaysHiddenSelectors: new Set(),
      hiddenSelectors: new Set(),
      unhiddenSelectors: new Set(),
      allStyleRules: [],
      runQueues: [new Set(), new Set(), new Set()],
      pendingOrigins: new Set(),
      urlFirstParty: {},
      alreadyKnownFirstPartySubtrees: new WeakSet(),
      proceduralActionFilters: undefined,
      hasProceduralActions: false,
      styleElement: null,
      proceduralHits: 0,
      proceduralElements: new WeakSet(),
      countedProceduralFilters: new WeakSet(),
      countedElements: new WeakSet(),
      elementHits: 0,
      sentHits: 0,
      seenHideSelectors: new Set(),
      hideSelectorsToScan: [],
      hideScanCursor: 0,
      scannedHideSelectors: [],
      pendingHideRoots: [],
      hideCountScheduled: false,
      contentProbed: new Set(),
      didReadyHideScan: false,
      didSendMatched: false,
      hidePollCursor: 0
    };

    var HIDE_SELECTORS_PER_TICK = 100;
    var HIDE_ROOTS_PER_TICK = 4;
    var HIDE_MATCH_BUDGET = 80;
    var HIDE_PER_SELECTOR = 8;
    var HIDE_ROOT_CAP = 40;
    var HIDE_ADDED_CAP = 30;

    function sendSelectors(ids, classes) {
      return window.__rain__.postMessage("classIds", {
        ids: ids,
        classes: classes,
        url: location.href
      });
    }

    function isRelativeUrl(url) {
      return !url.startsWith("//") && !url.startsWith("http://") && !url.startsWith("https://");
    }

    function extractOriginFromURLString(urlString) {
      try {
        return new URL(urlString, window.location.toString()).origin;
      } catch (error) {
        return undefined;
      }
    }

    function isFirstPartyURL(urlString) {
      if (isRelativeUrl(urlString)) {
        return true;
      }
      var origin = extractOriginFromURLString(urlString);
      if (origin === undefined) {
        return false;
      }
      if (CC.urlFirstParty[origin] === undefined) {
        try {
          CC.urlFirstParty[origin] = origin === location.origin;
        } catch (e) {
          CC.urlFirstParty[origin] = false;
        }
      }
      return CC.urlFirstParty[origin];
    }

    function sendPendingOriginsIfNeeded() {
      return Promise.resolve(false);
    }

    function extractIDSelectorIfNeeded(element) {
      var id = element.getAttribute("id");
      if (!id || (typeof id !== "string" && !(id instanceof String))) {
        return false;
      }
      var selector = "#" + id;
      if (!CC.allSelectors.has(selector)) {
        CC.allSelectors.add(selector);
        CC.pendingSelectors.ids.add(id);
        return true;
      }
      return false;
    }

    function extractClassSelectorsIfNeeded(element) {
      var hasNewSelectors = false;
      var list = element.classList;
      if (!list) return false;
      for (var i = 0; i < list.length; i++) {
        var className = list[i];
        if (!className) continue;
        var selector = "." + className;
        if (!CC.allSelectors.has(selector)) {
          CC.pendingSelectors.classes.add(className);
          CC.allSelectors.add(selector);
          hasNewSelectors = true;
        }
      }
      return hasNewSelectors;
    }

    function extractNewSelectors(element) {
      if (element.hasAttribute === undefined) return false;
      var hasNewSelectors = false;
      if (element.hasAttribute("id")) {
        hasNewSelectors = extractIDSelectorIfNeeded(element);
      }
      if (extractClassSelectorsIfNeeded(element)) {
        hasNewSelectors = true;
      }
      return hasNewSelectors;
    }

    function extractOriginIfNeeded(element) {
      if (args.hideFirstPartyContent || element.hasAttribute === undefined || !element.hasAttribute("src")) {
        return false;
      }
      isFirstPartyURL(element.getAttribute("src"));
      return true;
    }

    function idleize(onIdle, timeout) {
      var idleId;
      return function() {
        if (idleId !== undefined) return;
        idleId = window.setTimeout(function() {
          idleId = undefined;
          onIdle();
        }, timeout);
      };
    }

    function isElement(node) {
      return node.nodeType === 1;
    }

    function isHTMLElement(node) {
      return "innerText" in node;
    }

    function sendPendingSelectorsIfNeeded() {
      for (var i = 0; i < notYetQueriedElements.length; i++) {
        var elements = notYetQueriedElements[i];
        for (var j = 0; j < elements.length; j++) {
          extractNewSelectors(elements[j]);
        }
      }
      notYetQueriedElements.length = 0;
      if (CC.pendingSelectors.ids.size === 0 && CC.pendingSelectors.classes.size === 0) {
        return Promise.resolve();
      }
      var ids = Array.from(CC.pendingSelectors.ids);
      var classes = Array.from(CC.pendingSelectors.classes);
      CC.pendingSelectors.ids = new Set();
      CC.pendingSelectors.classes = new Set();
      return sendSelectors(ids, classes).then(function(results) {
        if (!results) return;
        var hasChanges = false;
        if (results.standardSelectors && results.standardSelectors.length > 0) {
          if (processHideSelectors(results.standardSelectors, !args.hideFirstPartyContent)) {
            hasChanges = true;
          }
        }
        if (results.aggressiveSelectors && results.aggressiveSelectors.length > 0) {
          if (processHideSelectors(results.aggressiveSelectors, false)) {
            hasChanges = true;
          }
        }
        if (!hasChanges) return;
        setRulesOnStylesheetThrottled();
        if (!args.hideFirstPartyContent) {
          pumpCosmeticFilterQueuesOnIdle();
        }
      });
    }

    var sendPendingSelectorsThrottled = throttle(
      sendPendingSelectorsIfNeeded,
      args.fetchNewClassIdRulesThrottlingMs || 200
    );

    function queueSelectorsFromMutations(mutations) {
      var mutationScore = 0;
      for (var i = 0; i < mutations.length; i++) {
        var mutation = mutations[i];
        var changedElm = mutation.target;
        switch (mutation.type) {
          case "attributes":
            switch (mutation.attributeName) {
              case "class":
                mutationScore += changedElm.classList.length;
                extractClassSelectorsIfNeeded(changedElm);
                break;
              case "id":
                mutationScore++;
                extractIDSelectorIfNeeded(changedElm);
                break;
            }
            break;
          case "childList":
            for (var j = 0; j < mutation.addedNodes.length; j++) {
              var node = mutation.addedNodes[j];
              if (!isElement(node)) continue;
              notYetQueriedElements.push([node]);
              mutationScore += 1;
              if (node.firstElementChild !== null) {
                var nodeList = node.querySelectorAll(classIdWithoutHtmlOrBody);
                notYetQueriedElements.push(nodeList);
                mutationScore += nodeList.length;
              }
            }
        }
      }
      return mutationScore;
    }

    function onMutations(mutations, observer) {
      var mutationScore = queueSelectorsFromMutations(mutations);
      if (mutationScore > 0) {
        sendPendingSelectorsThrottled();
      }
      if (args.switchToSelectorsPollingThreshold !== undefined) {
        var now = performance.now();
        if (now > currentMutationStartTime + scoreCalcIntervalMs) {
          currentMutationStartTime = now;
          currentMutationScore = 0;
        }
        currentMutationScore += mutationScore;
        if (currentMutationScore > args.switchToSelectorsPollingThreshold) {
          usePolling(observer);
        }
      }
      if (CC.hasProceduralActions) {
        var addedElements = [];
        for (var i = 0; i < mutations.length; i++) {
          var added = mutations[i].addedNodes;
          for (var j = 0; j < added.length; j++) {
            var n = added[j];
            if (n.nodeType === Node.ELEMENT_NODE) {
              addedElements.push(n);
              var childNodes = n.querySelectorAll("*");
              for (var k = 0; k < childNodes.length; k++) {
                if (childNodes[k].nodeType === Node.ELEMENT_NODE) {
                  addedElements.push(childNodes[k]);
                }
              }
            }
          }
        }
        if (addedElements.length !== 0) {
          executeProceduralActions(addedElements);
        }
      }
      queueHideMutationNodes(mutations);
    }

    function useMutationObserver() {
      if (selectorsPollingIntervalId) {
        clearInterval(selectorsPollingIntervalId);
        selectorsPollingIntervalId = undefined;
      }
      var observer = new MutationObserver(onMutations);
      observer.observe(document.documentElement, {
        subtree: true,
        childList: true,
        attributeFilter: ["id", "class"]
      });
    }

    function usePolling(observer) {
      if (observer) {
        observer.disconnect();
        notYetQueriedElements.length = 0;
      }
      var futureTimeMs = window.Date.now() + returnToMutationObserverIntervalMs;
      selectorsPollingIntervalId = window.setInterval(function() {
        queryAttrsFromDocument(futureTimeMs, false);
        pollHideSelectors();
      }, selectorsPollingIntervalMs);
    }

    function stripChildTagsFromText(elm, tagName, text) {
      var childElms = Array.from(elm.getElementsByTagName(tagName));
      var localText = text;
      for (var i = 0; i < childElms.length; i++) {
        localText = localText.split(childElms[i].innerText).join("");
      }
      return localText;
    }

    function showsSignificantText(elm) {
      if (!isHTMLElement(elm)) return false;
      var currentText = elm.innerText;
      currentText = stripChildTagsFromText(elm, "script", currentText);
      currentText = stripChildTagsFromText(elm, "style", currentText);
      var trimmedText = currentText.trim();
      if (trimmedText.length < minAdTextChars) return false;
      var wordCount = 0;
      var words = trimmedText.split(" ");
      for (var i = 0; i < words.length; i++) {
        if (words[i].trim().length === 0) continue;
        wordCount += 1;
      }
      return wordCount >= minAdTextWords;
    }

    function subTreePartyInfo(elm, queryResult) {
      queryResult = queryResult || {
        foundFirstPartyResource: false,
        foundThirdPartyResource: false,
        foundKnownThirdPartyAd: false,
        pendingSrcAttributes: []
      };
      if (elm.getAttribute) {
        if (elm.hasAttribute("id")) {
          var elmId = elm.getAttribute("id");
          if (
            elmId.indexOf("google_ads_iframe_") === 0 ||
            elmId.indexOf("div-gpt-ad") === 0 ||
            elmId.indexOf("adfox_") === 0
          ) {
            queryResult.foundKnownThirdPartyAd = true;
            return queryResult;
          }
        }
        if (elm.hasAttribute("src")) {
          var elmSrc = elm.getAttribute("src");
          var elmSrcIsFirstParty = isFirstPartyURL(elmSrc);
          if (elmSrcIsFirstParty === undefined) {
            queryResult.pendingSrcAttributes.push(elmSrc);
          } else if (elmSrcIsFirstParty) {
            queryResult.foundFirstPartyResource = true;
            return queryResult;
          } else {
            queryResult.foundThirdPartyResource = true;
          }
        }
        if (elm.hasAttribute("style")) {
          var elmStyle = elm.getAttribute("style");
          if (elmStyle.indexOf("url(") !== -1 || elmStyle.indexOf("//") !== -1) {
            queryResult.foundThirdPartyResource = true;
          }
        }
        if (elm.hasAttribute("srcdoc")) {
          if (elm.getAttribute("srcdoc").trim() === "") {
            queryResult.foundThirdPartyResource = true;
          }
        }
      }
      var subElms = [];
      if (elm.firstChild) subElms.push(elm.firstChild);
      if (elm.nextSibling) subElms.push(elm.nextSibling);
      for (var i = 0; i < subElms.length; i++) {
        subTreePartyInfo(subElms[i], queryResult);
        if (queryResult.foundKnownThirdPartyAd || queryResult.foundFirstPartyResource) {
          return queryResult;
        }
      }
      return queryResult;
    }

    function shouldUnhideElement(element, pendingSrcAttributes) {
      var queryResults = subTreePartyInfo(element);
      if (queryResults.foundKnownThirdPartyAd) return false;
      if (queryResults.foundFirstPartyResource) return true;
      if (showsSignificantText(element)) return true;
      if (queryResults.foundThirdPartyResource || queryResults.pendingSrcAttributes.length > 0) {
        if (pendingSrcAttributes !== undefined) {
          for (var i = 0; i < queryResults.pendingSrcAttributes.length; i++) {
            pendingSrcAttributes.push(queryResults.pendingSrcAttributes[i]);
          }
        }
        return false;
      }
      return false;
    }

    function shouldUnhideElementAsync(element) {
      var pendingSrcAttributes = [];
      var shouldUnhide = shouldUnhideElement(element, pendingSrcAttributes);
      if (shouldUnhide) return Promise.resolve(true);
      if (pendingSrcAttributes.length > 0) {
        return sendPendingOriginsIfNeeded().then(function() {
          for (var i = 0; i < pendingSrcAttributes.length; i++) {
            if (isFirstPartyURL(pendingSrcAttributes[i])) return true;
          }
          return false;
        });
      }
      return Promise.resolve(false);
    }

    function unhideSelectors(selectors) {
      if (selectors.size === 0) return;
      Array.from(selectors).forEach(function(selector) {
        if (CC.unhiddenSelectors.has(selector)) return;
        CC.hiddenSelectors.delete(selector);
        CC.unhiddenSelectors.add(selector);
        for (var index = 0; index < CC.runQueues.length; index++) {
          CC.runQueues[index].delete(selector);
        }
      });
    }

    var pumpIntervalMinMs = 40;
    var pumpIntervalMaxMs = 100;
    var maxWorkSize = 60;
    var queueIsSleeping = false;

    var pumpCosmeticFilterQueuesOnIdle = idleize(function() {
      if (queueIsSleeping) return;
      var didPumpAnything = false;
      for (var index = 0; index < CC.runQueues.length; index += 1) {
        var currentQueue = CC.runQueues[index];
        var nextQueue = CC.runQueues[index + 1];
        if (currentQueue.size === 0) continue;
        var currentWorkLoad = Array.from(currentQueue.values()).slice(0, maxWorkSize);
        var comboSelector = currentWorkLoad.join(",");
        var matchingElms;
        try {
          matchingElms = document.querySelectorAll(comboSelector);
        } catch (e) {
          matchingElms = [];
        }
        var work = Promise.resolve();
        Array.from(matchingElms).forEach(function(aMatchingElm) {
          work = work.then(function() {
            if (CC.alreadyKnownFirstPartySubtrees.has(aMatchingElm)) return;
            return shouldUnhideElementAsync(aMatchingElm).then(function(shouldUnhide) {
              if (!shouldUnhide) return;
              for (var s = 0; s < currentWorkLoad.length; s++) {
                var selector = currentWorkLoad[s];
                try {
                  if (!aMatchingElm.matches(selector)) continue;
                } catch (err) {
                  continue;
                }
                if (CC.hiddenSelectors.has(selector) || !CC.unhiddenSelectors.has(selector)) {
                  CC.unhiddenSelectors.add(selector);
                  CC.hiddenSelectors.delete(selector);
                }
              }
              CC.alreadyKnownFirstPartySubtrees.add(aMatchingElm);
            });
          });
        });
        work.then(function() {
          for (var s = 0; s < currentWorkLoad.length; s++) {
            var selector = currentWorkLoad[s];
            currentQueue.delete(selector);
            if (nextQueue && !CC.unhiddenSelectors.has(selector)) {
              nextQueue.add(selector);
            } else if (!CC.unhiddenSelectors.has(selector)) {
              CC.seenHideSelectors.delete(selector);
              queueHideSelector(selector, true);
            }
          }
        });
        didPumpAnything = true;
        break;
      }
      if (!didPumpAnything) return;
      queueIsSleeping = true;
      sendPendingOriginsIfNeeded().then(function() {
        setRulesOnStylesheetThrottled();
        window.setTimeout(function() {
          queueIsSleeping = false;
          pumpCosmeticFilterQueuesOnIdle();
        }, pumpIntervalMinMs);
      });
    }, pumpIntervalMaxMs);

    function querySelectorsFromElement(element) {
      extractNewSelectors(element);
      var elmWithClassOrId = element.querySelectorAll(classIdWithoutHtmlOrBody);
      for (var i = 0; i < elmWithClassOrId.length; i++) {
        extractNewSelectors(elmWithClassOrId[i]);
      }
    }

    function queryAttrsFromDocument(switchToMutationObserverAtTime, sendSelectorsImmediately) {
      querySelectorsFromElement(document);
      var p = sendSelectorsImmediately ? sendPendingSelectorsIfNeeded() : (sendPendingSelectorsThrottled(), Promise.resolve());
      return Promise.resolve(p).then(function() {
        if (CC.hasProceduralActions) executeProceduralActions();
        if (switchToMutationObserverAtTime !== undefined && window.Date.now() >= switchToMutationObserverAtTime) {
          useMutationObserver();
        }
      });
    }

    function startPollingSelectors() {
      queryAttrsFromDocument(undefined, true).then(function() {
        useMutationObserver();
      });
    }

    function scheduleQueuePump(hide1pContent, genericHide) {
      if (!genericHide || CC.hasProceduralActions) {
        if (args.firstSelectorsPollingDelayMs === undefined) {
          startPollingSelectors();
        } else {
          window.setTimeout(startPollingSelectors, args.firstSelectorsPollingDelayMs);
        }
      }
      if (!hide1pContent) {
        pumpCosmeticFilterQueuesOnIdle();
      }
    }

    function hiddenSelectorsForElement(element) {
      if (element.hasAttribute === undefined) return [];
      return Array.from(CC.hiddenSelectors).filter(function(selector) {
        try {
          return element.matches(selector);
        } catch (error) {
          CC.hiddenSelectors.delete(selector);
          CC.unhiddenSelectors.add(selector);
          for (var index = 0; index < CC.runQueues.length; index += 1) {
            CC.runQueues[index].delete(selector);
          }
          return false;
        }
      });
    }

    function unhideSelectorsMatchingElementIf1P(element) {
      var selectors = hiddenSelectorsForElement(element);
      if (selectors.length === 0) return;
      if (!shouldUnhideElement(element)) return;
      unhideSelectors(new Set(selectors));
      return selectors;
    }

    function unhideSelectorsMatchingElementAndItsParents(node) {
      var unhiddenSelectors = unhideSelectorsMatchingElementIf1P(node) || [];
      if (node.parentElement && node.parentElement !== document.body) {
        var newSelectors = unhideSelectorsMatchingElementAndItsParents(node.parentElement);
        for (var i = 0; i < newSelectors.length; i++) {
          unhiddenSelectors.push(newSelectors[i]);
        }
      }
      return unhiddenSelectors;
    }

    function unhideSelectorsMatchingElementsAndTheirParents(nodes) {
      var selectorsUnHidden = new Set();
      for (var i = 0; i < nodes.length; i++) {
        var node = nodes[i].deref ? nodes[i].deref() : nodes[i];
        if (node === undefined) continue;
        var newSelectors = unhideSelectorsMatchingElementAndItsParents(node);
        for (var j = 0; j < newSelectors.length; j++) {
          selectorsUnHidden.add(newSelectors[j]);
        }
      }
      return selectorsUnHidden.size > 0;
    }

    function onURLMutations(mutations) {
      var elementsWithURLs = [];
      for (var i = 0; i < mutations.length; i++) {
        var mutation = mutations[i];
        if (mutation.type === "attributes") {
          if (mutation.attributeName === "src" && extractOriginIfNeeded(mutation.target)) {
            elementsWithURLs.push(mutation.target);
          }
        } else if (mutation.addedNodes.length > 0) {
          for (var j = 0; j < mutation.addedNodes.length; j++) {
            var node = mutation.addedNodes[j];
            if (!isElement(node)) continue;
            if (extractOriginIfNeeded(node)) elementsWithURLs.push(node);
          }
        }
      }
      sendPendingOriginsIfNeeded().then(function(changes) {
        if (!changes) return;
        for (var k = 0; k < elementsWithURLs.length; k++) {
          unhideSelectorsMatchingElementIf1P(elementsWithURLs[k]);
        }
        setRulesOnStylesheetThrottled();
      });
    }

    function startURLMutationObserver() {
      if (!document.documentElement) return;
      var observer = new MutationObserver(onURLMutations);
      observer.observe(document.documentElement, {
        subtree: true,
        childList: true,
        attributeFilter: ["src"]
      });
    }

    function queryURLOriginsInElement(element) {
      var possibleAdChildNodes = [];
      var elmWithSrc = element.querySelectorAll("[src]");
      for (var i = 0; i < elmWithSrc.length; i++) {
        if (extractOriginIfNeeded(elmWithSrc[i])) {
          possibleAdChildNodes.push(elmWithSrc[i]);
        }
      }
      return possibleAdChildNodes;
    }

    function extractProceduralSelector(sel) {
      var re = /:(has-text|matches-css-before|matches-css-after|matches-css|min-text-length|matches-attr|matches-path|matches-property|upward|xpath|contains)\(/;
      var m = re.exec(sel);
      if (!m) return null;
      var parts = [];
      var css = sel.slice(0, m.index);
      if (css) parts.push({ type: "css-selector", arg: css });
      var rest = sel.slice(m.index);
      while (rest) {
        var om = /^:([a-z-]+)\(/.exec(rest);
        if (!om) break;
        var type = om[1];
        var i = om[0].length;
        var depth = 1;
        var arg = "";
        for (; i < rest.length; i++) {
          var ch = rest.charAt(i);
          if (ch === "(") depth++;
          else if (ch === ")") {
            depth--;
            if (depth === 0) {
              i++;
              break;
            }
          }
          arg += ch;
        }
        parts.push({ type: type, arg: arg });
        rest = rest.slice(i);
      }
      return parts.length ? parts : null;
    }

    function queueHideSelector(selector, allowUnhidden) {
      if (!selector || CC.seenHideSelectors.has(selector)) return;
      if (!allowUnhidden && CC.unhiddenSelectors.has(selector)) return;
      CC.seenHideSelectors.add(selector);
      CC.hideSelectorsToScan.push(selector);
      scheduleHideCount();
    }

    function scheduleHideCount() {
      if (CC.hideCountScheduled) return;
      CC.hideCountScheduled = true;
      var delay = document.readyState === "loading" ? 60 : 80;
      window.setTimeout(runHideCountTick, delay);
    }

    function displayIsNone(el) {
      try {
        var style = window.getComputedStyle(el);
        return !!(style && style.display === "none");
      } catch (e) {
        return false;
      }
    }

    // Content-rule display:none stays after the 1p pump drops a generic selector
    // that matched significant text. Count each such element once, with our sheet lifted.
    function elementStaysHidden(el) {
      if (!el || el.nodeType !== 1) return false;
      if (displayIsNone(el)) return true;
      if (document.readyState !== "complete") return false;
      try {
        return el.offsetWidth === 0 && el.offsetHeight === 0 && el.getClientRects().length === 0;
      } catch (e2) {
        return false;
      }
    }

    function insideHiddenAncestor(el) {
      var parent = el && el.parentElement;
      var stop = document.documentElement;
      while (parent && parent !== stop) {
        if (CC.countedElements.has(parent) || displayIsNone(parent)) return true;
        parent = parent.parentElement;
      }
      return false;
    }

    function absorbHiddenElement(el) {
      if (!el || el.nodeType !== 1 || el === CC.styleElement) return false;
      var tag = el.tagName;
      if (
        tag === "HTML" || tag === "BODY" || tag === "HEAD" || tag === "SCRIPT" ||
        tag === "STYLE" || tag === "LINK" || tag === "META" || tag === "TITLE" ||
        tag === "NOSCRIPT" || tag === "TEMPLATE"
      ) return false;
      if (CC.countedElements.has(el) || CC.proceduralElements.has(el)) return false;
      if (insideHiddenAncestor(el)) return false;
      CC.countedElements.add(el);
      CC.elementHits += 1;
      return true;
    }

    function countSelectorGroup(root, selectors, budget, onlyDisplayNone, includeUnhidden) {
      var added = 0;
      var examined = 0;
      var live = [];
      var liveIndex = [];
      for (var i = 0; i < selectors.length; i++) {
        if (!selectors[i]) continue;
        if (!includeUnhidden && CC.unhiddenSelectors.has(selectors[i])) continue;
        live.push(selectors[i]);
        liveIndex.push(i);
      }
      if (budget <= 0) {
        return { added: 0, budget: budget, complete: false, finished: 0 };
      }
      if (!live.length || !root || !root.querySelectorAll) {
        return { added: 0, budget: budget, complete: true, finished: selectors.length };
      }
      var sawRoot = false;

      function consider(node) {
        if (examined >= budget) return;
        if (onlyDisplayNone && !elementStaysHidden(node)) return;
        examined += 1;
        if (absorbHiddenElement(node)) added += 1;
      }

      function consume(list, limit) {
        var n = list ? list.length : 0;
        var stop = n < limit ? n : limit;
        for (var c = 0; c < stop && examined < budget; c++) consider(list[c]);
      }

      function matchSelf(selector) {
        if (sawRoot || root.nodeType !== 1 || !root.matches) return;
        try {
          if (root.matches(selector)) {
            sawRoot = true;
            consider(root);
          }
        } catch (e) {}
      }

      var usedCombo = false;
      if (live.length > 1) {
        try {
          var nodes = root.querySelectorAll(live.join(","));
          if (nodes.length < budget) {
            for (var r = 0; r < live.length && examined < budget; r++) matchSelf(live[r]);
            if (nodes.length <= budget - examined) {
              consume(nodes, nodes.length);
              usedCombo = true;
            }
          }
        } catch (e) {}
      }
      var finishedLive = live.length;
      if (!usedCombo) {
        finishedLive = 0;
        for (var s = 0; s < live.length && examined < budget; s++) {
          finishedLive = s + 1;
          var startExamined = examined;
          matchSelf(live[s]);
          var room = HIDE_PER_SELECTOR - (examined - startExamined);
          if (room <= 0) continue;
          if (budget - examined < room) room = budget - examined;
          try {
            consume(root.querySelectorAll(live[s]), room);
          } catch (e) {}
        }
      }
      var complete = usedCombo || finishedLive === live.length;
      var finished = complete
        ? selectors.length
        : (finishedLive > 0 ? liveIndex[finishedLive - 1] + 1 : 0);
      return {
        added: added,
        budget: budget - examined,
        complete: complete,
        finished: finished
      };
    }

    // Detach our sheet while probing (sheet.disabled does not give WebKit's
    // content-rule hides a clean read), and put it back at the same position.
    // Same task, so nothing paints in between.
    function withCosmeticSheetRemoved(fn) {
      var sheet = CC.styleElement;
      var parent = sheet && sheet.parentNode;
      var next = sheet && sheet.nextSibling;
      if (parent) parent.removeChild(sheet);
      try {
        return fn();
      } finally {
        if (parent && sheet) {
          try {
            if (next && next.parentNode === parent) parent.insertBefore(sheet, next);
            else parent.appendChild(sheet);
          } catch (e) {}
        }
      }
    }

    function countContentRuleHides(root, selectors, budget) {
      return withCosmeticSheetRemoved(function() {
        return countSelectorGroup(root, selectors, budget, true, true);
      });
    }

    function selectorInRunQueue(selector) {
      for (var i = 0; i < CC.runQueues.length; i++) {
        if (CC.runQueues[i].has(selector)) return true;
      }
      return false;
    }

    function pushDeferred(list, seen, selector) {
      if (!selector || seen.has(selector)) return;
      seen.add(selector);
      list.push(selector);
    }

    function countSelectorsNow(root, selectors, budget, forceProbe) {
      var probe = [];
      var active = [];
      var deferred = [];
      var deferredSet = new Set();
      for (var i = 0; i < selectors.length; i++) {
        var selector = selectors[i];
        if (!selector) continue;
        var inQueue = selectorInRunQueue(selector);
        if (forceProbe || !CC.contentProbed.has(selector)) probe.push(selector);
        // Still in a 1p queue: the pump may unhide it. Probe content rules now,
        // and count a kept hide only after the selector leaves every queue.
        if (!CC.unhiddenSelectors.has(selector) && !inQueue) active.push(selector);
      }
      var added = 0;
      if (probe.length && budget > 0) {
        var probed = countContentRuleHides(root, probe, budget);
        added += probed.added;
        budget = probed.budget;
        var probeDone = probed.complete ? probe.length : probed.finished;
        if (probeDone > probe.length) probeDone = probe.length;
        if (probeDone < 0) probeDone = 0;
        if (!forceProbe) {
          for (var p = 0; p < probeDone; p++) CC.contentProbed.add(probe[p]);
          for (var u = probeDone; u < probe.length; u++) pushDeferred(deferred, deferredSet, probe[u]);
        }
      } else if (probe.length && !forceProbe) {
        for (var u2 = 0; u2 < probe.length; u2++) pushDeferred(deferred, deferredSet, probe[u2]);
      }
      if (active.length && budget > 0) {
        var kept = countSelectorGroup(root, active, budget, true, false);
        added += kept.added;
        budget = kept.budget;
        var activeDone = kept.complete ? active.length : kept.finished;
        if (activeDone > active.length) activeDone = active.length;
        if (activeDone < 0) activeDone = 0;
        for (var a = activeDone; a < active.length; a++) pushDeferred(deferred, deferredSet, active[a]);
      } else if (active.length) {
        for (var a2 = 0; a2 < active.length; a2++) pushDeferred(deferred, deferredSet, active[a2]);
      }
      return { added: added, budget: budget, deferred: deferred };
    }

    function requeueScannedHideSelectors() {
      var again = CC.scannedHideSelectors;
      CC.scannedHideSelectors = [];
      CC.pendingHideRoots = [];
      for (var i = 0; i < again.length; i++) {
        CC.seenHideSelectors.delete(again[i]);
        queueHideSelector(again[i], true);
      }
    }

    function pendingHideWork() {
      for (var i = 0; i < CC.pendingHideRoots.length; i++) {
        var root = CC.pendingHideRoots[i];
        if (!root || !root.el || !root.el.isConnected) continue;
        if (root.index < CC.scannedHideSelectors.length || CC.hideScanCursor < CC.hideSelectorsToScan.length) {
          return true;
        }
      }
      return false;
    }

    function runHideCountTick() {
      CC.hideCountScheduled = false;
      if (document.readyState === "loading") {
        scheduleHideCount();
        return;
      }
      var budget = HIDE_MATCH_BUDGET;
      var added = 0;
      try {
        var batch = [];
        while (CC.hideScanCursor < CC.hideSelectorsToScan.length && batch.length < HIDE_SELECTORS_PER_TICK) {
          var selector = CC.hideSelectorsToScan[CC.hideScanCursor];
          CC.hideScanCursor += 1;
          if (!selector) continue;
          batch.push(selector);
        }
        if (CC.hideScanCursor > 64 && CC.hideScanCursor * 2 > CC.hideSelectorsToScan.length) {
          CC.hideSelectorsToScan = CC.hideSelectorsToScan.slice(CC.hideScanCursor);
          CC.hideScanCursor = 0;
        }
        if (batch.length && budget > 0) {
          var scanned = countSelectorsNow(document, batch, budget, false);
          added += scanned.added;
          budget = scanned.budget;
          var deferred = scanned.deferred || [];
          var deferredSet = new Set(deferred);
          for (var b = 0; b < batch.length; b++) {
            if (!deferredSet.has(batch[b])) CC.scannedHideSelectors.push(batch[b]);
          }
          if (deferred.length) {
            var rest = CC.hideSelectorsToScan.slice(CC.hideScanCursor);
            CC.hideSelectorsToScan = rest.concat(deferred);
            CC.hideScanCursor = 0;
          }
        }
        var rootsDone = 0;
        while (rootsDone < HIDE_ROOTS_PER_TICK && CC.pendingHideRoots.length && budget > 0) {
          var root = CC.pendingHideRoots[0];
          if (!root || !root.el || !root.el.isConnected || root.el === CC.styleElement) {
            CC.pendingHideRoots.shift();
            continue;
          }
          if (root.index >= CC.scannedHideSelectors.length) {
            if (CC.hideScanCursor < CC.hideSelectorsToScan.length) break;
            CC.pendingHideRoots.shift();
            continue;
          }
          var slice = CC.scannedHideSelectors.slice(root.index, root.index + HIDE_SELECTORS_PER_TICK);
          var rooted = countSelectorsNow(root.el, slice, budget, true);
          added += rooted.added;
          budget = rooted.budget;
          root.index += slice.length;
          CC.pendingHideRoots.shift();
          var rootHasMore = root.index < CC.scannedHideSelectors.length || CC.hideScanCursor < CC.hideSelectorsToScan.length;
          if (rootHasMore && root.el.isConnected) CC.pendingHideRoots.push(root);
          rootsDone += 1;
        }
      } catch (e) {}
      if (added > 0) publishHideHits();
      if (CC.hideScanCursor < CC.hideSelectorsToScan.length || pendingHideWork()) scheduleHideCount();
    }

    function queueHideRoot(el) {
      if (!el || el.nodeType !== 1) return;
      var tag = el.tagName;
      if (tag === "HTML" || tag === "BODY") return;
      if (CC.pendingHideRoots.length >= HIDE_ROOT_CAP) {
        requeueScannedHideSelectors();
        return;
      }
      CC.pendingHideRoots.push({ el: el, index: 0 });
      scheduleHideCount();
    }

    function queueHideMutationNodes(mutations) {
      var queued = 0;
      for (var i = 0; i < mutations.length && queued < HIDE_ADDED_CAP; i++) {
        var addedNodes = mutations[i].addedNodes;
        if (!addedNodes) continue;
        for (var j = 0; j < addedNodes.length; j++) {
          if (queued >= HIDE_ADDED_CAP || CC.pendingHideRoots.length >= HIDE_ROOT_CAP) {
            requeueScannedHideSelectors();
            return;
          }
          var node = addedNodes[j];
          if (!node || node.nodeType !== 1 || node === CC.styleElement) continue;
          queueHideRoot(node);
          queued += 1;
        }
      }
    }

    function pollHideSelectors() {
      var list = CC.scannedHideSelectors;
      var total = list.length;
      if (!total || document.readyState === "loading") return;
      var start = CC.hidePollCursor % total;
      var n = HIDE_SELECTORS_PER_TICK < total ? HIDE_SELECTORS_PER_TICK : total;
      var batch = [];
      for (var i = 0; i < n; i++) {
        var selector = list[(start + i) % total];
        if (selector && !CC.unhiddenSelectors.has(selector) && !selectorInRunQueue(selector)) {
          batch.push(selector);
        }
      }
      CC.hidePollCursor = start + n;
      if (!batch.length) return;
      var result = countSelectorGroup(document, batch, 40, true, false);
      if (result.added > 0) publishHideHits();
    }

    function rescanHidesWhenReady() {
      if (CC.didReadyHideScan) return;
      CC.didReadyHideScan = true;
      CC.contentProbed = new Set();
      requeueScannedHideSelectors();
      scheduleHideCount();
    }

    function actionHides(action) {
      if (action == null) return true;
      if (action.type === "remove") return true;
      if (action.type === "style") {
        return String(action.arg || "").toLowerCase().replace(/\s/g, "").indexOf("display:none") !== -1;
      }
      return false;
    }

    function noteProceduralMatches(filter, elements, action) {
      var count = elements ? elements.length : 0;
      if (!count || !filter || CC.countedProceduralFilters.has(filter)) {
        if (filter && actionHides(action) && elements) {
          for (var marked = 0; marked < count; marked++) {
            var known = elements[marked];
            if (known && known.nodeType === 1) CC.proceduralElements.add(known);
          }
        }
        return;
      }
      var hides = actionHides(action);
      var saw = false;
      for (var i = 0; i < count; i++) {
        var el = elements[i];
        if (!el || el.nodeType !== 1) continue;
        saw = true;
        if (hides) CC.proceduralElements.add(el);
      }
      if (!saw) return;
      CC.countedProceduralFilters.add(filter);
      CC.proceduralHits += 1;
    }

    function publishHideHits() {
      var total = CC.proceduralHits + CC.elementHits;
      var delta = total - CC.sentHits;
      if (delta <= 0) return;
      CC.sentHits = total;
      var payload = { hits: delta, epoch: BLOCK_EPOCH };
      if (DEBUG && !CC.didSendMatched && CC.didReadyHideScan) {
        CC.didSendMatched = true;
        try {
          if (window.top === window) {
            var matched = [];
            function pushSet(set) {
              set.forEach(function(selector) {
                if (matched.length >= 60) return;
                try {
                  if (document.querySelector(selector)) matched.push(selector);
                } catch (e) {}
              });
            }
            pushSet(CC.alwaysHiddenSelectors);
            pushSet(CC.hiddenSelectors);
            if (CC.proceduralActionFilters) {
              for (var p = 0; p < CC.proceduralActionFilters.length && matched.length < 60; p++) {
                var procSel = proceduralSelectorText(CC.proceduralActionFilters[p]);
                if (!procSel || procSel === "*") continue;
                try {
                  if (document.querySelector(procSel)) matched.push(procSel);
                } catch (e) {}
              }
            }
            if (matched.length) {
              payload.matched = matched;
              try {
                var firstEl = document.querySelector(matched[0]);
                if (firstEl) payload.first = describeMatchedElement(firstEl);
              } catch (e) {}
            }
          }
        } catch (e) {}
      }
      try {
        window.__rain__.postMessage("stats", payload);
      } catch (e) {}
    }

    function processHideSelectors(selectors, canUnhide1PElements) {
      var hasChanges = false;
      for (var i = 0; i < selectors.length; i++) {
        var selector = selectors[i];
        if (typeof selector !== "string") continue;
        var proc = extractProceduralSelector(selector);
        if (proc) {
          if (!CC.proceduralActionFilters) CC.proceduralActionFilters = [];
          CC.proceduralActionFilters.push({ selector: proc });
          CC.hasProceduralActions = true;
          hasChanges = true;
          continue;
        }
        if (!CC.unhiddenSelectors.has(selector)) {
          if (canUnhide1PElements) {
            if (CC.hiddenSelectors.has(selector)) continue;
            CC.hiddenSelectors.add(selector);
            CC.runQueues[0].add(selector);
            queueHideSelector(selector);
            hasChanges = true;
          } else {
            if (CC.alwaysHiddenSelectors.has(selector)) continue;
            CC.alwaysHiddenSelectors.add(selector);
            queueHideSelector(selector);
            hasChanges = true;
          }
        }
      }
      return hasChanges;
    }

    function placeStyleElement(el) {
      if (!el) return;
      if (document.head) {
        if (el.parentNode !== document.head) document.head.appendChild(el);
      } else if (document.documentElement && el.parentNode !== document.documentElement) {
        document.documentElement.appendChild(el);
      }
    }

    function createStylesheet() {
      var styleEl = document.createElement("style");
      styleEl.setAttribute("data-rain-cf", "");
      CC.styleElement = styleEl;
      placeStyleElement(styleEl);
      if (!document.head && document.documentElement) {
        new MutationObserver(function(m, obs) {
          if (document.head) {
            placeStyleElement(styleEl);
            obs.disconnect();
          }
        }).observe(document.documentElement, { childList: true });
      }
      window.setInterval(function() {
        if (!CC.styleElement) return;
        if (!CC.styleElement.parentNode) placeStyleElement(CC.styleElement);
      }, 1000);
    }

    function setRulesOnStylesheet() {
      if (!CC.styleElement) return;
      var hideRules = Array.from(CC.hiddenSelectors).map(function(selector) {
        return selector + "{display:none !important;}";
      });
      var alwaysHideRules = Array.from(CC.alwaysHiddenSelectors).map(function(selector) {
        return selector + "{display:none !important;}";
      });
      var allRules = alwaysHideRules.concat(hideRules.concat(CC.allStyleRules));
      var ruleText = allRules.filter(function(rule) {
        return rule !== undefined && rule.charAt(0) !== ":";
      }).join("");
      CC.styleElement.textContent = ruleText;
    }

    var setRulesOnStylesheetThrottled = throttle(setRulesOnStylesheet, 200);

    function executeProceduralActions(added) {
      if (CC.proceduralActionFilters === undefined) return;
      function getStyleAttr(style) {
        var styleAttr = styleAttrMap.get(style);
        if (styleAttr === undefined) {
          styleAttr = generateRandomAttr();
          styleAttrMap.set(style, styleAttr);
          CC.allStyleRules.push("[" + globalStyleAttr + "][" + styleAttr + "]{" + style + "}");
        }
        return styleAttr;
      }
      function performAction(element, action) {
        if (action === undefined) {
          var attr = getStyleAttr("display: none !important");
          element.setAttribute(globalStyleAttr, "");
          element.setAttribute(attr, "");
        } else if (action.type === "style") {
          var styleAttr = getStyleAttr(action.arg);
          element.setAttribute(globalStyleAttr, "");
          element.setAttribute(styleAttr, "");
        } else if (action.type === "remove") {
          element.remove();
        } else if (action.type === "remove-attr") {
          element.removeAttribute(action.arg);
        } else if (action.type === "remove-class") {
          if (element.classList.contains(action.arg)) {
            element.classList.remove(action.arg);
          }
        }
      }
      for (var f = 0; f < CC.proceduralActionFilters.length; f++) {
        var filter = CC.proceduralActionFilters[f];
        var selector = filter.selector;
        var action = filter.action;
        try {
          var matchingElements = [];
          var startOperator = 0;
          if (selector[0] && selector[0].type === "css-selector" && added === undefined) {
            matchingElements = document.querySelectorAll(selector[0].arg);
            startOperator = 1;
          } else if (added === undefined) {
            matchingElements = document.querySelectorAll("*");
          } else {
            matchingElements = added;
          }
          if (startOperator === selector.length) {
            noteProceduralMatches(filter, matchingElements, action);
            for (var e = 0; e < matchingElements.length; e++) {
              performAction(matchingElements[e], action);
            }
          } else {
            var compiled = compileProceduralSelector(selector.slice(startOperator));
            var matched = applyCompiledSelector(compiled, Array.from(matchingElements));
            noteProceduralMatches(filter, matched, action);
            for (var m = 0; m < matched.length; m++) {
              performAction(matched[m], action);
            }
          }
        } catch (err) {}
      }
      setRulesOnStylesheetThrottled();
      publishHideHits();
    }

    function startPolling() {
      if (document.body && document.body.contentEditable === "true") {
        return;
      }
      if (!args.hideFirstPartyContent && document.body) {
        var nodesWithExtractedURLs = queryURLOriginsInElement(document.body);
        sendPendingOriginsIfNeeded().then(function() {
          unhideSelectorsMatchingElementsAndTheirParents(nodesWithExtractedURLs);
          setRulesOnStylesheet();
        });
      }
      if (CC.hasProceduralActions) {
        executeProceduralActions();
      }
      setRulesOnStylesheet();
      if (!args.hideFirstPartyContent) {
        startURLMutationObserver();
      }
      window.setTimeout(reportCosmeticStats, 500);
    }

    function proceduralSelectorText(filter) {
      if (!filter) return "";
      var selector = filter.selector;
      if (typeof selector === "string") return selector;
      if (!Array.isArray(selector)) return "";
      var css = "";
      var rest = "";
      for (var i = 0; i < selector.length; i++) {
        var part = selector[i];
        if (!part || !part.type) continue;
        if (part.type === "css-selector" || part.type === "css") {
          css += part.arg || "";
        } else {
          rest += ":" + part.type + "(" + (part.arg || "") + ")";
        }
      }
      return css || rest;
    }

    function describeMatchedElement(el) {
      var desc = String(el.tagName || "");
      if (el.id) desc += "#" + el.id;
      if (el.classList && el.classList.length) {
        desc += "." + Array.prototype.join.call(el.classList, ".");
      }
      if (desc.length > 120) desc = desc.slice(0, 120);
      return desc;
    }

    function reportCosmeticStats() {
      publishHideHits();
    }

    if (proceduralFilters && proceduralFilters.length > 0) {
      CC.proceduralActionFilters = proceduralFilters.slice();
      CC.hasProceduralActions = true;
    }
    if (args.standardSelectors) {
      processHideSelectors(args.standardSelectors, !args.hideFirstPartyContent);
    }
    if (args.aggressiveSelectors) {
      processHideSelectors(args.aggressiveSelectors, false);
    }

    createStylesheet();
    setRulesOnStylesheet();
    if (CC.hasProceduralActions) {
      executeProceduralActions();
    }
    scheduleQueuePump(args.hideFirstPartyContent, args.genericHide);
    window.setTimeout(function() {
      if (document.body) {
        startPolling();
      } else {
        var timerId = window.setInterval(function() {
          if (!document.body) return;
          window.clearInterval(timerId);
          startPolling();
        }, 50);
      }
    }, timeInMSBeforeStart);
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", rescanHidesWhenReady, { once: true });
    } else {
      rescanHidesWhenReady();
    }
    window.addEventListener("load", function() {
      CC.contentProbed = new Set();
      requeueScannedHideSelectors();
      scheduleHideCount();
    }, { once: true });
  }

  function applyPayload(payload) {
    if (!payload) {
      return;
    }
    var args = payload.args || {};
    if (!args.standardSelectors || args.standardSelectors.length === 0) {
      args.standardSelectors = payload.standardSelectors || payload.hideSelectors || [];
    }
    if (!args.aggressiveSelectors) {
      args.aggressiveSelectors = payload.aggressiveSelectors || [];
    }
    if (args.genericHide == null) args.genericHide = !!payload.genericHide;
    args.hideFirstPartyContent = !!args.hideFirstPartyContent;
    if (args.firstSelectorsPollingDelayMs == null) {
      args.firstSelectorsPollingDelayMs = undefined;
    }
    var proceduralFilters = [];
    var raw = payload.proceduralActions || [];
    for (var i = 0; i < raw.length; i++) {
      try {
        proceduralFilters.push(typeof raw[i] === "string" ? JSON.parse(raw[i]) : raw[i]);
      } catch (e) {}
    }
    var injectedBytes = payload.injectedBytes;
    var scriptletCount = payload.scriptletCount;
    var injectedError = null;
    try {
      injectedError = window.__rainScriptletError || null;
    } catch (e) {}
    if (payload.injectedScript) {
      try {
        (new Function(payload.injectedScript))();
      } catch (e) {
        injectedError = e && e.message ? String(e.message) : String(e);
        if (DEBUG) {
          console.error(e);
        }
      }
    }
    var topDoc = false;
    try {
      topDoc = window.top === window;
    } catch (e) {
      topDoc = false;
    }
    if (topDoc) {
      try {
        window.__rain__.postMessage("stats", {
          kind: "cosmetic",
          epoch: BLOCK_EPOCH,
          injectedBytes: injectedBytes,
          scriptlets: scriptletCount,
          error: injectedError
        });
      } catch (e) {}
    }
    try {
      startCosmeticEngine(args, proceduralFilters);
    } catch (e) {}
  }

  var isTop = false;
  try {
    isTop = window.top === window;
  } catch (e) {
    isTop = false;
  }

  if (isTop) {
    applyPayload(embeddedPayload);
  } else {
    var pending = window.__rain__.postMessage("cosmetic", {
      url: location.href,
      top: true
    });
    if (pending && typeof pending.then === "function") {
      pending.then(applyPayload).catch(function() {});
    }
  }
})();
