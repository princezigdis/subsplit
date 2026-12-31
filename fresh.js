/* Loads a new version of SplitSub by itself, and tells the pages when the person is busy
   so nothing is redrawn under their finger. */
(function(){
  let touched = Date.now(), checked = 0, running = false;
  ['pointerdown','pointerup','touchstart','touchmove','touchend','keydown','scroll','input'].forEach(e =>
    window.addEventListener(e, () => { touched = Date.now(); }, {passive:true, capture:true}));
  window.ssIdle = ms => Date.now() - touched > (ms || 6000);

  const loaded = Date.parse(document.lastModified);   // when the copy on this phone was published
  const sheetOpen = () => { const s = document.getElementById('sheet'); return !!s && !s.hidden; };
  const typing = () => { const a = document.activeElement; return !!a && /^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName); };
  const paying = () => /reference=|trxref=/.test(location.search) || /access_token=/.test(location.hash);

  async function check(back){
    if (running || document.hidden || Date.now() - checked < (back ? 20000 : 120000)) return;
    running = true; checked = Date.now();
    try {
      const r = await fetch(location.pathname + '?fresh=' + Date.now(), {method:'HEAD', cache:'no-store'});
      const live = Date.parse(r.headers.get('last-modified') || '');
      if (!r.ok || !live || !loaded || live - loaded < 2000) return;
      if (sheetOpen() || typing() || paying() || (!back && !window.ssIdle(8000))){ checked = 0; return; }
      if (sessionStorage.getItem('ss-fresh') === String(live)) return;   // tried once for this version
      await fetch(location.href, {cache:'reload'});                      // replace the old saved copy
      if (sheetOpen() || typing()){ checked = 0; return; }
      sessionStorage.setItem('ss-fresh', String(live));
      const tab = typeof UI !== 'undefined' ? UI.tab : typeof page !== 'undefined' ? page : '';
      sessionStorage.setItem('ss-reopen', tab);
      location.reload();
    } catch(e){} finally { running = false; }
  }
  setInterval(() => check(false), 30000);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) check(true); });
  window.addEventListener('pageshow', e => { if (e.persisted) check(true); });
})();
