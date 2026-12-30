(function () {
  var items = __ITEMS__;
  var BATCH = 1;
  __JUDGE__
  function pageFacts(html) {
    try {
      var doc = new DOMParser().parseFromString(html, 'text/html');
      var main = doc.querySelector('[role="main"]') || doc.querySelector('#region-main') || doc.body;
      if (!main) { return null; }
      return { done: judgeCompletion(doc, main) };
    } catch (e) { return null; }
  }
  var out = {};
  var restricted = 0;
  function runBatch(batch) {
    if (restricted) return;
    return Promise.all(batch.map(function (it) {
      var ctrl = new AbortController(), timer = setTimeout(function(){ctrl.abort();}, 10000);
      return fetch(it.url, { credentials: 'same-origin', mode: 'same-origin', signal: ctrl.signal })
        .then(function (r) {
          if (r.status === 403 || r.status === 429) restricted = r.status;
          var expected = new URL(it.url, location.origin), actual = new URL(r.url || it.url, location.origin);
          if (!r.ok || actual.origin !== expected.origin || actual.pathname !== expected.pathname ||
              actual.searchParams.get('id') !== expected.searchParams.get('id') ||
              !/^text\/html(?:;|$)/i.test(r.headers.get('content-type') || '')) {
            if (r.body) r.body.cancel();
            throw new Error('unavailable');
          }
          return r.text();
        })
        .then(function (h) { out[it.id] = pageFacts(h); })
        .catch(function () { out[it.id] = null; })
        .finally(function () { clearTimeout(timer); });
    }));
  }
  var chain = Promise.resolve();
  for (var i = 0; i < items.length; i += BATCH) {
    (function (b) { chain = chain.then(function () { return runBatch(b); }); })(items.slice(i, i + BATCH));
  }
  return chain.then(function () { return JSON.stringify(restricted ? {restricted:restricted} : out); });
})()
