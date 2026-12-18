/// Multi-layer JavaScript media sniffer injected into WKWebView / WebView
/// at document start (both main frame and iframes).
///
/// Captures non-DRM video streams via:
/// 1. window.fetch interception (URL + response Content-Type)
/// 2. XMLHttpRequest.prototype.open/send interception
/// 3. PerformanceObserver resource timing entries
/// 4. DOM <video> / <source> scanner + MutationObserver + media play events
class MediaSnifferScript {
  static const String handlerName = 'onMediaDetected';

  static const String source = r'''
(function() {
  if (window.__arjMediaSnifferInstalled) return;
  window.__arjMediaSnifferInstalled = true;

  var seenUrls = new Set();

  var MEDIA_URL_REGEX = /\.(m3u8|mpd|mp4|m4v|webm|mov)(\?|#|$)/i;
  var IGNORE_URL_REGEX = /\.(ts|m4s|jpg|jpeg|png|gif|webp|svg|ico|css|js|woff|woff2|ttf|vtt|srt)(\?|#|$)/i;
  var MEDIA_MIME_REGEX = /(video\/|application\/vnd\.apple\.mpegurl|application\/x-mpegurl|audio\/mpegurl|application\/dash\+xml)/i;

  function resolveUrl(rawUrl) {
    if (!rawUrl || typeof rawUrl !== 'string') return null;
    rawUrl = rawUrl.trim();
    if (!rawUrl || rawUrl.indexOf('blob:') === 0 || rawUrl.indexOf('data:') === 0) {
      return null;
    }
    try {
      return new URL(rawUrl, window.location.href).href;
    } catch (e) {
      return null;
    }
  }

  function isCandidateMedia(url, mimeType) {
    if (!url) return false;
    if (mimeType && MEDIA_MIME_REGEX.test(mimeType)) {
      return !IGNORE_URL_REGEX.test(url);
    }
    if (MEDIA_URL_REGEX.test(url)) {
      return true;
    }
    return false;
  }

  function reportMedia(rawUrl, source, mimeType, contentLength) {
    var url = resolveUrl(rawUrl);
    if (!url) return;
    if (!isCandidateMedia(url, mimeType)) return;
    if (seenUrls.has(url)) return;
    seenUrls.add(url);

    try {
      if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
        window.flutter_inappwebview.callHandler('onMediaDetected', {
          url: url,
          source: source || 'unknown',
          mimeType: mimeType || '',
          contentLength: contentLength || null,
          pageTitle: document.title || '',
          pageUrl: window.location.href || '',
          userAgent: navigator.userAgent || ''
        });
      }
    } catch (e) {
      // Ignore bridge errors when frame is detaching
    }
  }

  // Layer 1: Hook window.fetch
  if (typeof window.fetch === 'function') {
    var origFetch = window.fetch;
    window.fetch = function(input, init) {
      var reqUrl = typeof input === 'string' ? input : (input && input.url ? input.url : '');
      if (reqUrl) {
        reportMedia(reqUrl, 'fetch', '', null);
      }
      return origFetch.apply(this, arguments).then(function(response) {
        try {
          var resUrl = response.url || reqUrl;
          var ct = response.headers ? (response.headers.get('content-type') || '') : '';
          var cl = response.headers ? parseInt(response.headers.get('content-length') || '', 10) : null;
          reportMedia(resUrl, 'fetch', ct, isNaN(cl) ? null : cl);
        } catch (e) {}
        return response;
      });
    };
  }

  // Layer 2: Hook XMLHttpRequest
  if (typeof XMLHttpRequest !== 'undefined') {
    var origOpen = XMLHttpRequest.prototype.open;
    var origSend = XMLHttpRequest.prototype.send;

    XMLHttpRequest.prototype.open = function(method, url) {
      this.__arjUrl = url;
      return origOpen.apply(this, arguments);
    };

    XMLHttpRequest.prototype.send = function() {
      var xhr = this;
      if (xhr.__arjUrl) {
        reportMedia(xhr.__arjUrl, 'xhr', '', null);
      }
      xhr.addEventListener('readystatechange', function() {
        if (xhr.readyState === 2 || xhr.readyState === 4) {
          try {
            var finalUrl = xhr.responseURL || xhr.__arjUrl;
            var ct = xhr.getResponseHeader('content-type') || '';
            var cl = parseInt(xhr.getResponseHeader('content-length') || '', 10);
            reportMedia(finalUrl, 'xhr', ct, isNaN(cl) ? null : cl);
          } catch (e) {}
        }
      });
      return origSend.apply(this, arguments);
    };
  }

  // Layer 3: PerformanceObserver for resource loading
  if (typeof PerformanceObserver !== 'undefined') {
    try {
      var perfObserver = new PerformanceObserver(function(list) {
        var entries = list.getEntries();
        for (var i = 0; i < entries.length; i++) {
          var entry = entries[i];
          if (entry && entry.name) {
            reportMedia(entry.name, 'performance', '', null);
          }
        }
      });
      perfObserver.observe({ entryTypes: ['resource'] });
    } catch (e) {}
  }

  // Layer 4: DOM <video> / <source> scanner & play events
  function scanVideoElement(video) {
    if (!video) return;
    if (video.currentSrc) reportMedia(video.currentSrc, 'dom-video', '', null);
    if (video.src) reportMedia(video.src, 'dom-video', '', null);
    var sources = video.querySelectorAll ? video.querySelectorAll('source') : [];
    for (var i = 0; i < sources.length; i++) {
      var s = sources[i];
      if (s.src) reportMedia(s.src, 'dom-source', s.type || '', null);
    }
  }

  function scanDocument() {
    var videos = document.querySelectorAll ? document.querySelectorAll('video') : [];
    for (var i = 0; i < videos.length; i++) {
      scanVideoElement(videos[i]);
    }
  }

  document.addEventListener('play', function(e) {
    if (e.target && e.target.tagName === 'VIDEO') {
      scanVideoElement(e.target);
    }
  }, true);

  document.addEventListener('loadedmetadata', function(e) {
    if (e.target && e.target.tagName === 'VIDEO') {
      scanVideoElement(e.target);
    }
  }, true);

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', scanDocument);
  } else {
    scanDocument();
  }

  if (typeof MutationObserver !== 'undefined') {
    var domObserver = new MutationObserver(function(mutations) {
      for (var i = 0; i < mutations.length; i++) {
        var added = mutations[i].addedNodes;
        for (var j = 0; j < added.length; j++) {
          var node = added[j];
          if (!node || node.nodeType !== 1) continue;
          if (node.tagName === 'VIDEO') {
            scanVideoElement(node);
          } else if (node.querySelectorAll) {
            var nested = node.querySelectorAll('video');
            for (var k = 0; k < nested.length; k++) {
              scanVideoElement(nested[k]);
            }
          }
        }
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
})();
''';
}
