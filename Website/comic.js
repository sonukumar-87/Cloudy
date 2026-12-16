(() => {
  'use strict';
  const cover = document.querySelector('.cover');
  const comic = document.querySelector('#comic');
  const scenes = [...comic.querySelectorAll('.scene')];
  const bubble = comic.querySelector('.speech span');
  const confetti = comic.querySelector('.celebrate');
  const reader = document.querySelector('.intro .reader');
  const play = document.querySelector('#play');
  const motion = document.querySelector('.motion-key');
  const reduced = matchMedia('(prefers-reduced-motion: reduce)');
  const lines = ['“Cloudy, plan my trip!”', 'Four windows. On it!', 'All set!'];
  let next = null;
  let timeout = 0;
  let deadline = 0;
  let remaining = 0;
  let paused = false;
  let playing = false;
  let finished = false;
  let selected = -1;
  let auto = !reduced.matches;
  let inView = true;
  // A complete loop is nine seconds of art and one second of breathing room.
  function arm(delay=1000) {
    if (!auto || reduced.matches || next || playing || selected !== -1) return;
    remaining=delay;
    next=()=>show(0,true);
    resumeTimer();
  }
  function manualStop() {auto=false;stop();}
  const updateButton = () => {
    play.querySelector('span').textContent = playing ? 'Stop comic' : finished ? 'Replay comic' : 'Play comic';
    play.querySelector('path').setAttribute('d', playing ? 'M9 9h6v6H9z' : 'M10 8l6 4-6 4z');
  };
  function stop() {
    clearTimeout(timeout);
    timeout = 0;
    next = null;
    playing = false;
    selected = -1;
    delete comic.dataset.scene;
    reader.textContent = '';
    confetti.replaceChildren();
    scenes.forEach(button => button.setAttribute('aria-pressed', 'false'));
    updateButton();
  }
  function resumeTimer() {
    if (!next || timeout || paused || document.hidden || !inView) return;
    deadline = performance.now() + remaining;
    timeout = setTimeout(() => { timeout = 0; next?.(); }, remaining);
  }
  function suspendTimer() {
    if (!timeout) return;
    clearTimeout(timeout);
    timeout = 0;
    remaining = Math.max(0, deadline - performance.now());
  }
  function setPaused(value) {
    paused = value;
    cover.classList.toggle('paused', value);
    motion.setAttribute('aria-label', value ? 'Resume animations' : 'Pause animations');
    motion.querySelector('path').setAttribute('d', value ? 'M7 4l13 8-13 8z' : 'M6 5h4v14H6zM14 5h4v14h-4z');
    if (value) suspendTimer();
    else resumeTimer();
  }
  function celebrate() {
    if (reduced.matches || paused) return;
    for (let i = 0; i < 23; i++) {
      const piece = document.createElement('i');
      const spread = (i - 11) * 3.7;
      piece.style.setProperty('--x', spread + 'cqw');
      piece.style.setProperty('--end', 1.5 * spread + 'cqw');
      piece.style.setProperty('--y', -(5 + (i * 7 % 12)) + 'cqh');
      piece.style.setProperty('--delay', ((i * 67) % 240) + 'ms');
      piece.style.setProperty('--duration', (1200 + (i * 59) % 750) + 'ms');
      piece.style.setProperty('--color', ['#ff719c', '#91dcff', '#ffe575', '#e5b7ff'][i % 4]);
      confetti.append(piece);
    }
  }
  function show(index, sequence) {
    stop();
    if (index === scenes.length) {
      finished = true;
      updateButton();
      arm();
      return;
    }
    selected = index;
    playing = sequence;
    updateButton();
    scenes[index].setAttribute('aria-pressed', 'true');
    bubble.textContent = lines[index];
    if (!auto) reader.textContent = 'Panel ' + (index + 1) + ' of 3. ' + lines[index];
    cover.classList.add('no-intro');
    comic.dataset.scene = index;
    if (!reduced.matches && !paused) {
      comic.querySelector('.speech').getAnimations().forEach(animation => { animation.currentTime = 0; });
    }
    if (index === 2) celebrate();
    if (!sequence && (paused || reduced.matches)) return;
    next = sequence ? () => show(index + 1, true) : stop;
    remaining = sequence ? 3000 : 3600;
    resumeTimer();
  }
  play.addEventListener('click', () => {
    auto=false;
    if (playing) return stop();
    setPaused(false);
    const bounds = comic.getBoundingClientRect();
    if (bounds.top < -24 || bounds.bottom > innerHeight + 24) {
      comic.scrollIntoView({block:'nearest',behavior:reduced.matches ? 'instant' : 'smooth'});
    }
    show(0, true);
  });
  scenes.forEach((button, index) => button.addEventListener('click', () => {
    auto=false;
    if (selected === index) stop();
    else show(index, false);
  }));
  // Stop panel announcements when the reader moves to the Mac instructions.
  document.querySelector('.details-link').addEventListener('click', manualStop);
  document.querySelector('.primary').addEventListener('click', manualStop);
  document.querySelector('#knight-shift video')?.addEventListener('play', manualStop);
  motion.addEventListener('click', () => setPaused(!paused));
  document.addEventListener('keydown', event => { if (event.key === 'Escape') manualStop(); });
  document.addEventListener('visibilitychange', () => document.hidden ? suspendTimer() : resumeTimer());
  reduced.addEventListener('change', () => { stop(); setPaused(false); if (!reduced.matches) arm(); });
  [play, motion, ...scenes].forEach(element => {element.hidden = false;});
  stop();
  if ('IntersectionObserver' in window) {
    new IntersectionObserver(entries=>{
      const entry = entries[entries.length - 1];
      inView=entry.isIntersecting && entry.intersectionRatio>=0.15;
      if (inView) resumeTimer(); else suspendTimer();
    },{threshold:[0,.15]}).observe(comic);
  }
  arm(1250);
})();

// Local file previews cannot fetch a neighbouring text track in every browser.
// Keep the standard track when served, and load the same cues offline by URL.
(() => {
  const film = document.querySelector('#knight-shift video');
  if (!film) return;
  const track = film.querySelector('track');
  const watch = document.querySelector('.watch-film');
  function restorePoster() {
    const focused = document.activeElement === film;
    film.hidden = true;
    watch.hidden = false;
    if (focused) watch.focus({preventScroll:true});
  }
  restorePoster();
  watch.addEventListener('click', () => {
    watch.hidden = true;
    film.hidden = false;
    film.focus({preventScroll:true});
    film.play().catch(() => { /* Browser controls remain available. */ });
  });
  film.addEventListener('ended', restorePoster);
  if (location.protocol === 'file:') {
    track.src = 'data:text/vtt;charset=utf-8;base64,V0VCVlRUCgowMDowMDowMC4wMDAgLS0+IDAwOjAwOjAxLjAyMApbTXVzaWMgcmlzZXMgYXMgdGhlIGN1cnNvciB0YWtlcyBmbGlnaHQuXQoKMDA6MDA6MDEuMDcwIC0tPiAwMDowMDowMy4xMDUKV2hhdCBpZiB5b3VyIE1hYyBoYWQgYSBzZWNvbmQgY3Vyc29yPwoKMDA6MDA6MDQuMzEwIC0tPiAwMDowMDowNS44MTQKT25lIHlvdSBjb3VsZCB0YWxrIHRvLgoKMDA6MDA6MDcuNTQwIC0tPiAwMDowMDowOC45OTUKSGkhIEnigJltIENsb3VkeS4KCjAwOjAwOjA5Ljk1MCAtLT4gMDA6MDA6MTIuMzM1ClVzZSB5b3VyIENoYXRHUFQgcGxhbiwgb3IgZ28gbG9jYWwuCgowMDowMDoxMi4zNzAgLS0+IDAwOjAwOjEzLjkzMApJIGNhbiBwb2ludC4gWW91IGNsaWNrLgoKMDA6MDA6MTQuMTAwIC0tPiAwMDowMDoxNi4wNTkKT3IgSSBjYW4gd29yayBpbiB0aGUgYmFja2dyb3VuZC4KCjAwOjAwOjE2LjkzMCAtLT4gMDA6MDA6MTguNTA1ClBsYXkgY2hlc3Mgd2hpbGUgSSB3b3JrLgoKMDA6MDA6MjAuNDYwIC0tPiAwMDowMDoyMy4yODAKSeKAmWxsIGZpbmlzaCB0aGUgcG9zdGVyLiBDbG91ZHnigJlzIHBsYXlpbmcgd2hpdGUuCgowMDowMDoyNS4yNDAgLS0+IDAwOjAwOjI3LjM2MwpXYWl0LiBEaWQgeW91IGp1c3QgZ2l2ZSB1cCBteSBxdWVlbj8KCjAwOjAwOjI4Ljk2MCAtLT4gMDA6MDA6MzAuMzkwCk9oLCBJIHNlZSBpdCEKCjAwOjAwOjMxLjgyMCAtLT4gMDA6MDA6MzMuMjUwClNob3cgbWUgdGhlIG1hdGUuCgowMDowMDozMy45NTAgLS0+IDAwOjAwOjM1LjM4MApUaGUga25pZ2h0IGdpdmVzIGNoZWNrLgoKMDA6MDA6MzUuOTQwIC0tPiAwMDowMDozNy45MDAKQW5kIGhpcyBvd24gcGllY2VzIHRyYXAgdGhlIGtpbmcuCgowMDowMDozOS4yNDAgLS0+IDAwOjAwOjQwLjk4MApDaGVja21hdGUuIFBvc3RlciBkb25lLgoKMDA6MDA6NDIuMDAwIC0tPiAwMDowMDo0Ni45MDAKW0EgcnVzaCBvZiBhaXIsIHRoZW4gYSBicmlnaHQgY2hpbWUuXQoKMDA6MDA6NDcuMjEwIC0tPiAwMDowMDo0OS4wMDcKQ2xvdWR5LiBUaGluayBvdXQgbG91ZC4K';
  }

  document.querySelector('.footnote a[href="#cover"]').addEventListener('click', () => film.pause());
})();

// Every command is present as plain selectable text even without JavaScript.
// Copying only writes the snippet from the chosen panel. It never runs it.
(() => {
  const snippets = document.querySelectorAll('.setup .snippet');
  snippets.forEach(box => {
    const code = box.querySelector('code');
    const button = document.createElement('button');
    button.type = 'button';
    const label = box.closest('details').querySelector('summary').lastChild.textContent.trim();
    button.setAttribute('aria-label', 'Copy commands for ' + label);
    button.innerHTML = '<svg viewBox="0 0 20 20" stroke="currentColor" stroke-width="2" stroke-linejoin="round" aria-hidden="true"><rect x="7" y="7" width="11" height="11" rx="2"/><path d="M4 13H2V2h11v2"/></svg><span>Copy</span>';
    const notice = document.createElement('span');
    notice.setAttribute('role', 'status');
    notice.className = 'reader';
    let timer = 0;
    button.addEventListener('click', async () => {
      clearTimeout(timer);
      notice.textContent = '';
      delete button.dataset.done;
      const caption = button.querySelector('span');
      try {
        await navigator.clipboard.writeText(code.textContent);
        notice.className = 'reader';
        notice.textContent = 'Commands copied.';
        button.dataset.done = 'true';
        caption.textContent = 'Copied';
      } catch {
        const selection = window.getSelection();
        const range = document.createRange();
        range.selectNodeContents(code);
        selection.removeAllRanges();
        selection.addRange(range);
        notice.className = 'copy-help';
        notice.textContent = 'Text selected. Press ⌘C or use Copy on your device.';
        caption.textContent = 'Selected';
      }
      timer = setTimeout(() => {
        caption.textContent = 'Copy';
        delete button.dataset.done;
        notice.className = 'reader';
        notice.textContent = '';
      }, 4000);
    });
    box.append(button, notice);
  });
})();
