/* Keeps plan logos on the phone so they show at once next time.
   It touches ONLY logo pictures. Pages, scripts, sign-in and payments are never intercepted.
   Every logo upload has a new file name, so a saved copy can never be out of date. */
const BOX = 'splitsub-logos-v1';
const LOGO = '/storage/v1/object/public/promo-banners/logos/';

self.addEventListener('fetch', event => {
  const req = event.request;
  if (req.method !== 'GET' || !req.url.includes(LOGO)) return;   // everything else: normal browser loading
  event.respondWith((async () => {
    try {
      const box = await caches.open(BOX);
      const saved = await box.match(req.url);
      if (saved) return saved;
      const res = await fetch(req.url, {mode: 'cors', credentials: 'omit'});
      if (res.ok) event.waitUntil(box.put(req.url, res.clone()).catch(() => {}));
      return res;
    } catch (e) {
      return fetch(req);
    }
  })());
});
