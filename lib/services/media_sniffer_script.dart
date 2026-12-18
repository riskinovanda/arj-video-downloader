/// Multi-layer JavaScript media sniffer injected into WKWebView / WebView
/// at document start (both main frame and iframes).
///
/// Captures non-DRM video streams via 6 JS layers (paired with native
/// WebView onLoadResource + Dart HEAD/Range probe as Layer 7):
/// 1. window.fetch interception (URL, custom headers, Content-Type, Range size,
///    and lightweight manifest body peeking for extensionless HLS/DASH URLs)
/// 2. XMLHttpRequest interception (open, setRequestHeader, send, headers & text)
/// 3. HTMLMediaElement.prototype.src setter & setAttribute interception
/// 4. PerformanceObserver + existing performance resource entries
/// 5. Deep DOM + open Shadow DOM <video>/<source> scanner + MutationObserver
///    + play/playing/loadedmetadata/canplay/loadstart events
/// 6. On-demand window.__arjRescanMedia() trigger from Flutter UI
class MediaSnifferScript {
  static const String handlerName = 'onMediaDetected';
  static const String linkLongPressHandlerName = 'onLinkLongPress';

  static const String rescanCall =
      'if (window.__arjRescanMedia) { window.__arjRescanMedia(); }';

  static String buildSource({bool safeMode = false}) {
    return 'window.__arjSafeSnifferMode = ${safeMode ? 'true' : 'false'};\n$_coreSource';
  }

  static String get source => buildSource(safeMode: false);

  static const String _coreSource = r'''
(function() {
  if (window.__arjMediaSnifferInstalled) return;
  window.__arjMediaSnifferInstalled = true;

  var safeMode = !!window.__arjSafeSnifferMode;
  var reportedMap = {};
  var MEDIA_URL_REGEX = /\.(m3u8|mpd|mp4|m4v|webm|mov)(\?|#|$)/i;
  var IGNORE_URL_REGEX = /\.(ts|m4s|m4a|cmfv|cmfa|jpg|jpeg|png|gif|webp|svg|ico|css|js|woff|woff2|ttf|otf|vtt|srt)(\?|#|$)/i;
  var MEDIA_MIME_REGEX = /(video\/|application\/vnd\.apple\.mpegurl|application\/x-mpegurl|audio\/mpegurl|application\/dash\+xml)/i;
  var SKIP_PEEK_MIME_REGEX = /(image\/|font\/|text\/css|text\/html|text\/event-stream|application\/json|application\/ld\+json|javascript|video\/|audio\/)/i;
  var FORWARD_HEADER_REGEX = /^(authorization|referer|origin|cookie|x-.*)$/i;

  function maskAsNative(fn, name) {
    try {
      Object.defineProperty(fn, 'toString', {
        value: function() { return 'function ' + name + '() { [native code] }'; },
        configurable: true,
        writable: true
      });
    } catch (e) {}
    return fn;
  }

  function resolveUrl(rawUrl) {
    if (!rawUrl || typeof rawUrl !== 'string') return null;
    rawUrl = rawUrl.trim();
    if (!rawUrl ||
        rawUrl.indexOf('blob:') === 0 ||
        rawUrl.indexOf('data:') === 0 ||
        rawUrl.indexOf('about:') === 0 ||
        rawUrl.indexOf('javascript:') === 0) {
      return null;
    }
    try {
      return new URL(rawUrl, window.location.href).href;
    } catch (e) {
      return null;
    }
  }

  function parseTotalLength(contentLengthHeader, contentRangeHeader) {
    if (contentRangeHeader && typeof contentRangeHeader === 'string') {
      var slashIdx = contentRangeHeader.lastIndexOf('/');
      if (slashIdx !== -1) {
        var totalStr = contentRangeHeader.slice(slashIdx + 1).trim();
        var total = parseInt(totalStr, 10);
        if (!isNaN(total) && total > 0) return total;
      }
    }
    if (contentLengthHeader) {
      var len = parseInt(contentLengthHeader, 10);
      if (!isNaN(len) && len > 0) return len;
    }
    return null;
  }

  function extractHeaders(rawHeaders) {
    var result = {};
    if (!rawHeaders) return result;
    try {
      if (typeof Headers !== 'undefined' && rawHeaders instanceof Headers) {
        rawHeaders.forEach(function(value, key) {
          if (FORWARD_HEADER_REGEX.test(key) && value) {
            result[key] = String(value);
          }
        });
      } else if (Array.isArray(rawHeaders)) {
        for (var i = 0; i < rawHeaders.length; i++) {
          var pair = rawHeaders[i];
          if (pair && pair.length >= 2 && FORWARD_HEADER_REGEX.test(pair[0])) {
            result[pair[0]] = String(pair[1]);
          }
        }
      } else if (typeof rawHeaders === 'object') {
        var keys = Object.keys(rawHeaders);
        for (var j = 0; j < keys.length; j++) {
          var k = keys[j];
          if (FORWARD_HEADER_REGEX.test(k) && rawHeaders[k] != null) {
            result[k] = String(rawHeaders[k]);
          }
        }
      }
    } catch (e) {}
    return result;
  }

  function isCandidateMedia(url, mimeType, forceProbe) {
    if (!url) return false;
    if (IGNORE_URL_REGEX.test(url)) return false;
    if (mimeType && MEDIA_MIME_REGEX.test(mimeType)) return true;
    if (MEDIA_URL_REGEX.test(url)) return true;
    if (forceProbe) return true;
    return false;
  }

  function detectMimeFromManifestText(text) {
    if (!text || typeof text !== 'string') return '';
    var sample = text.replace(/^\uFEFF/, '').slice(0, 512).trim();
    if (sample.indexOf('#EXTM3U') === 0) {
      return 'application/vnd.apple.mpegurl';
    }
    if (sample.indexOf('<MPD') !== -1 || sample.indexOf('<mpd') !== -1) {
      return 'application/dash+xml';
    }
    return '';
  }

  function isManifestUrlOrMime(url, mimeType) {
    if (url && /\.(m3u8|mpd)(\?|#|$)/i.test(url)) return true;
    if (mimeType && /(mpegurl|vnd\.apple\.mpegurl|dash\+xml)/i.test(mimeType)) return true;
    return false;
  }

  function reportMedia(rawUrl, source, mimeType, contentLength, customHeaders, forceProbe, manifestBody) {
    var url = resolveUrl(rawUrl);
    if (!url) return;
    var hasBody = typeof manifestBody === 'string' && manifestBody.length > 0 && manifestBody.length <= 524288;
    if (!hasBody && !isCandidateMedia(url, mimeType, forceProbe)) return;

    var prev = reportedMap[url];
    var hasNewInfo = !prev ||
      (!prev.mimeType && mimeType) ||
      (!prev.contentLength && contentLength) ||
      (hasBody && !prev.hasBody) ||
      (customHeaders && Object.keys(customHeaders).length > 0 && !prev.hasHeaders);

    if (!hasNewInfo) return;

    reportedMap[url] = {
      mimeType: mimeType || (prev && prev.mimeType) || '',
      contentLength: contentLength || (prev && prev.contentLength) || null,
      hasBody: !!(prev && prev.hasBody) || hasBody,
      hasHeaders: !!(prev && prev.hasHeaders) || !!(customHeaders && Object.keys(customHeaders).length > 0)
    };

    try {
      if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
        window.flutter_inappwebview.callHandler('onMediaDetected', {
          url: url,
          source: source || 'unknown',
          mimeType: mimeType || '',
          contentLength: contentLength || null,
          manifestBody: hasBody ? manifestBody : null,
          pageTitle: document.title || '',
          pageUrl: window.location.href || '',
          origin: (window.location && window.location.origin && window.location.origin !== 'null') ? window.location.origin : '',
          userAgent: navigator.userAgent || '',
          headers: customHeaders || {},
          needsProbe: !!forceProbe && !mimeType && !MEDIA_URL_REGEX.test(url)
        });
      }
    } catch (e) {}
  }

  // Layer 1: Hook window.fetch (skipped in Safe Mode for zero-interference)
  if (!safeMode && typeof window.fetch === 'function') {
    var origFetch = window.fetch;
    window.fetch = maskAsNative(function(input, init) {
      var reqUrl = '';
      var reqHeaders = {};
      try {
        if (typeof input === 'string') {
          reqUrl = input;
        } else if (input && typeof input === 'object') {
          reqUrl = input.url || '';
          if (input.headers) reqHeaders = extractHeaders(input.headers);
        }
        if (init && init.headers) {
          var initHeaders = extractHeaders(init.headers);
          var hk = Object.keys(initHeaders);
          for (var i = 0; i < hk.length; i++) {
            reqHeaders[hk[i]] = initHeaders[hk[i]];
          }
        }
        if (reqUrl) {
          reportMedia(reqUrl, 'fetch', '', null, reqHeaders, false, null);
        }
      } catch (e) {}

      return origFetch.apply(this, arguments).then(function(response) {
        try {
          var resUrl = (response && response.url) || reqUrl;
          var resType = (response && response.type) || '';
          var canClone = !!(
            response &&
            response.ok &&
            resType !== 'opaque' &&
            resType !== 'opaqueredirect' &&
            typeof response.clone === 'function'
          );
          var ct = (response && response.headers) ? (response.headers.get('content-type') || '') : '';
          var cl = (response && response.headers)
            ? parseTotalLength(response.headers.get('content-length'), response.headers.get('content-range'))
            : null;
          var isManifest = isManifestUrlOrMime(resUrl, ct);

          if (isManifest && canClone && (cl === null || cl < 524288)) {
            response.clone().text().then(function(bodyText) {
              var sniffed = detectMimeFromManifestText(bodyText) || ct;
              reportMedia(resUrl, 'fetch-manifest', sniffed, cl, reqHeaders, false, bodyText);
            }).catch(function() {
              reportMedia(resUrl, 'fetch', ct, cl, reqHeaders, false, null);
            });
          } else if (ct && MEDIA_MIME_REGEX.test(ct)) {
            reportMedia(resUrl, 'fetch', ct, cl, reqHeaders, false, null);
          } else if (MEDIA_URL_REGEX.test(resUrl)) {
            reportMedia(resUrl, 'fetch', ct, cl, reqHeaders, false, null);
          } else if (
            canClone &&
            !SKIP_PEEK_MIME_REGEX.test(ct) &&
            (cl === null || cl < 524288)
          ) {
            // Peek small responses (even with disguised/missing extensions) for #EXTM3U or <MPD
            response.clone().text().then(function(bodyText) {
              var sniffedMime = detectMimeFromManifestText(bodyText);
              if (sniffedMime) {
                reportMedia(resUrl, 'fetch-manifest', sniffedMime, null, reqHeaders, false, bodyText);
              }
            }).catch(function() {});
          }
        } catch (e) {}
        return response;
      });
    }, 'fetch');
  }

  // Layer 2: Hook XMLHttpRequest (skipped in Safe Mode for zero-interference)
  if (!safeMode && typeof XMLHttpRequest !== 'undefined') {
    var origOpen = XMLHttpRequest.prototype.open;
    var origSetHeader = XMLHttpRequest.prototype.setRequestHeader;
    var origSend = XMLHttpRequest.prototype.send;

    XMLHttpRequest.prototype.open = maskAsNative(function(method, url) {
      this.__arjUrl = url;
      this.__arjHeaders = {};
      return origOpen.apply(this, arguments);
    }, 'open');

    XMLHttpRequest.prototype.setRequestHeader = maskAsNative(function(name, value) {
      try {
        if (this.__arjHeaders && FORWARD_HEADER_REGEX.test(name)) {
          this.__arjHeaders[name] = String(value);
        }
      } catch (e) {}
      return origSetHeader.apply(this, arguments);
    }, 'setRequestHeader');

    XMLHttpRequest.prototype.send = maskAsNative(function() {
      var xhr = this;
      try {
        if (xhr.__arjUrl) {
          reportMedia(xhr.__arjUrl, 'xhr', '', null, xhr.__arjHeaders || {}, false, null);
        }
      } catch (e) {}

      xhr.addEventListener('readystatechange', function() {
        if (xhr.readyState === 2 || xhr.readyState === 4) {
          try {
            var finalUrl = xhr.responseURL || xhr.__arjUrl;
            var ct = xhr.getResponseHeader('content-type') || '';
            var cl = parseTotalLength(
              xhr.getResponseHeader('content-length'),
              xhr.getResponseHeader('content-range')
            );
            var textBody = null;
            if (
              xhr.readyState === 4 &&
              (xhr.responseType === '' || xhr.responseType === 'text') &&
              xhr.responseText &&
              xhr.responseText.length > 0 &&
              xhr.responseText.length < 524288
            ) {
              textBody = xhr.responseText;
            }

            if (textBody) {
              var sniffedMime = detectMimeFromManifestText(textBody);
              if (sniffedMime) {
                reportMedia(finalUrl, 'xhr-manifest', sniffedMime, cl, xhr.__arjHeaders || {}, false, textBody);
                return;
              }
            }

            if (ct && MEDIA_MIME_REGEX.test(ct)) {
              reportMedia(finalUrl, 'xhr', ct, cl, xhr.__arjHeaders || {}, false, null);
            } else if (MEDIA_URL_REGEX.test(finalUrl)) {
              reportMedia(finalUrl, 'xhr', ct, cl, xhr.__arjHeaders || {}, false, null);
            }
          } catch (e) {}
        }
      });
      return origSend.apply(this, arguments);
    }, 'send');
  }

  // Layer 3: Hook HTMLMediaElement.prototype.src & setAttribute (skipped in Safe Mode)
  try {
    if (!safeMode && typeof HTMLMediaElement !== 'undefined') {
      var srcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
      if (srcDesc && srcDesc.set && srcDesc.configurable) {
        Object.defineProperty(HTMLMediaElement.prototype, 'src', {
          configurable: true,
          enumerable: true,
          get: srcDesc.get,
          set: function(val) {
            try {
              if (typeof val === 'string' && val.trim()) {
                reportMedia(val, 'dom-src-prop', '', null, {}, true);
              }
            } catch (e) {}
            return srcDesc.set.call(this, val);
          }
        });
      }

      var origSetAttr = Element.prototype.setAttribute;
      Element.prototype.setAttribute = function(name, value) {
        try {
          if (
            name &&
            String(name).toLowerCase() === 'src' &&
            (this.tagName === 'VIDEO' || this.tagName === 'SOURCE') &&
            typeof value === 'string' &&
            value.trim()
          ) {
            var typeAttr = this.getAttribute ? (this.getAttribute('type') || '') : '';
            reportMedia(value, 'dom-src-attr', typeAttr, null, {}, true);
          }
        } catch (e) {}
        return origSetAttr.apply(this, arguments);
      };
    }
  } catch (e) {}

  // Layer 4: PerformanceObserver + existing performance entries
  function scanPerformanceEntries() {
    try {
      if (typeof performance !== 'undefined' && performance.getEntriesByType) {
        var existing = performance.getEntriesByType('resource');
        for (var i = 0; i < existing.length; i++) {
          var entry = existing[i];
          if (entry && entry.name) {
            var isVideoInitiator = entry.initiatorType === 'video' || entry.initiatorType === 'audio';
            reportMedia(entry.name, 'performance', '', null, {}, isVideoInitiator);
          }
        }
      }
    } catch (e) {}
  }

  if (typeof PerformanceObserver !== 'undefined') {
    try {
      var perfObserver = new PerformanceObserver(function(list) {
        var entries = list.getEntries();
        for (var i = 0; i < entries.length; i++) {
          var entry = entries[i];
          if (entry && entry.name) {
            var isVideoInitiator = entry.initiatorType === 'video' || entry.initiatorType === 'audio';
            reportMedia(entry.name, 'performance', '', null, {}, isVideoInitiator);
          }
        }
      });
      perfObserver.observe({ entryTypes: ['resource'] });
    } catch (e) {}
  }

  // Layer 5: Deep DOM + Open Shadow DOM <video>/<source> scanner
  function scanVideoElement(video) {
    if (!video) return;
    try {
      if (video.currentSrc) reportMedia(video.currentSrc, 'dom-video', '', null, {}, true);
      if (video.src) reportMedia(video.src, 'dom-video', '', null, {}, true);
      var sources = video.querySelectorAll ? video.querySelectorAll('source') : [];
      for (var i = 0; i < sources.length; i++) {
        var s = sources[i];
        if (s.src) reportMedia(s.src, 'dom-source', s.type || '', null, {}, true);
      }
    } catch (e) {}
  }

  function scanRoot(root, depth) {
    if (!root || !root.querySelectorAll) return;
    depth = depth || 0;
    if (depth > 4) return;
    try {
      var videos = root.querySelectorAll('video');
      for (var i = 0; i < videos.length; i++) {
        scanVideoElement(videos[i]);
      }
      // Only check elements that can realistically host an open shadowRoot
      // (custom elements contain '-' in tagName, or common player containers)
      var allEls = root.querySelectorAll('*');
      var maxCheck = allEls.length < 600 ? allEls.length : 600;
      for (var j = 0; j < maxCheck; j++) {
        var el = allEls[j];
        if (el.shadowRoot) {
          scanRoot(el.shadowRoot, depth + 1);
        }
      }
    } catch (e) {}
  }

  function scanDocument() {
    scanRoot(document, 0);
    scanPerformanceEntries();
  }

  var mediaEvents = ['play', 'playing', 'loadedmetadata', 'canplay', 'loadstart'];
  for (var evIdx = 0; evIdx < mediaEvents.length; evIdx++) {
    document.addEventListener(mediaEvents[evIdx], function(e) {
      if (e.target && e.target.tagName === 'VIDEO') {
        scanVideoElement(e.target);
        scanPerformanceEntries();
      }
    }, true);
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', scanDocument);
  } else {
    scanDocument();
  }

  if (typeof MutationObserver !== 'undefined') {
    var pendingNodes = [];
    var domScanTimer = null;

    function flushPendingDomNodes() {
      domScanTimer = null;
      var batch = pendingNodes;
      pendingNodes = [];
      var limit = batch.length < 40 ? batch.length : 40;
      for (var i = 0; i < limit; i++) {
        var node = batch[i];
        if (!node || node.nodeType !== 1) continue;
        if (node.tagName === 'VIDEO') {
          scanVideoElement(node);
        } else {
          if (node.shadowRoot) scanRoot(node.shadowRoot, 1);
          if (node.querySelectorAll) {
            var nested = node.querySelectorAll('video');
            for (var k = 0; k < nested.length; k++) {
              scanVideoElement(nested[k]);
            }
          }
        }
      }
    }

    var domObserver = new MutationObserver(function(mutations) {
      for (var i = 0; i < mutations.length; i++) {
        var added = mutations[i].addedNodes;
        for (var j = 0; j < added.length; j++) {
          var node = added[j];
          if (node && node.nodeType === 1) {
            if (node.tagName === 'VIDEO') {
              scanVideoElement(node);
            } else if (pendingNodes.length < 40) {
              pendingNodes.push(node);
            }
          }
        }
      }
      if (pendingNodes.length > 0 && !domScanTimer) {
        domScanTimer = setTimeout(flushPendingDomNodes, 300);
      }
    });

    function startDomObserver() {
      var target = document.documentElement || document.body;
      if (target) {
        domObserver.observe(target, { childList: true, subtree: true });
      }
    }

    startDomObserver();
  }

  // Layer 6: Expose on-demand manual rescan hook
  window.__arjRescanMedia = function() {
    scanDocument();
  };

  // Layer 7 (UX): Link long-press / contextmenu detector for "Open in New Tab"
  (function() {
    var pressTimer = null;
    var startX = 0;
    var startY = 0;
    var suppressClickUntil = 0;

    function findAnchor(target) {
      var node = target;
      while (node) {
        if (node.tagName === 'A' && node.getAttribute && node.getAttribute('href')) {
          return node;
        }
        node = node.parentElement || (node.getRootNode && node.getRootNode().host) || null;
      }
      return null;
    }

    function getAbsoluteHref(anchor) {
      if (!anchor) return null;
      var raw = (anchor.getAttribute('href') || '').trim();
      if (!raw || raw === '#' || raw.indexOf('javascript:') === 0) return null;
      try {
        var resolved = new URL(raw, window.location.href).href;
        if (resolved.indexOf('http://') === 0 || resolved.indexOf('https://') === 0) {
          return resolved;
        }
      } catch (e) {}
      return null;
    }

    function notifyLinkLongPress(anchor) {
      var href = getAbsoluteHref(anchor);
      if (!href) return false;
      suppressClickUntil = Date.now() + 600;
      try {
        if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
          var text = (anchor.innerText || anchor.getAttribute('title') || '').trim();
          window.flutter_inappwebview.callHandler('onLinkLongPress', {
            url: href,
            text: text.slice(0, 120)
          });
          return true;
        }
      } catch (e) {}
      return false;
    }

    function cancelTimer() {
      if (pressTimer) {
        clearTimeout(pressTimer);
        pressTimer = null;
      }
    }

    document.addEventListener('touchstart', function(e) {
      cancelTimer();
      if (!e.touches || e.touches.length !== 1) return;
      var anchor = findAnchor(e.target);
      if (!anchor || !getAbsoluteHref(anchor)) return;
      startX = e.touches[0].clientX;
      startY = e.touches[0].clientY;
      pressTimer = setTimeout(function() {
        pressTimer = null;
        notifyLinkLongPress(anchor);
      }, 450);
    }, { passive: true, capture: true });

    document.addEventListener('touchmove', function(e) {
      if (!pressTimer || !e.touches || e.touches.length !== 1) return;
      var dx = Math.abs(e.touches[0].clientX - startX);
      var dy = Math.abs(e.touches[0].clientY - startY);
      if (dx > 12 || dy > 12) {
        cancelTimer();
      }
    }, { passive: true, capture: true });

    document.addEventListener('touchend', cancelTimer, { passive: true, capture: true });
    document.addEventListener('touchcancel', cancelTimer, { passive: true, capture: true });

    document.addEventListener('contextmenu', function(e) {
      var anchor = findAnchor(e.target);
      if (anchor && notifyLinkLongPress(anchor)) {
        e.preventDefault();
      }
    }, true);

    document.addEventListener('click', function(e) {
      if (Date.now() < suppressClickUntil) {
        e.preventDefault();
        e.stopPropagation();
      }
    }, true);
  })();
})();
''';
}
