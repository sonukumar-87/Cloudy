(() => {
  'use strict';
  const cover = document.querySelector('.cover');
  const comic = document.querySelector('#comic');
  const scenes = [...comic.querySelectorAll('.scene')];
  const bubble = comic.querySelector('.speech span');
  const confetti = comic.querySelector('.celebrate');
  const reader = document.querySelector('.reader');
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
  const updateButton = () => {
    play.querySelector('span').textContent = playing ? 'Stop comic' : finished ? 'Replay comic' : 'Play comic';
    play.querySelector('path').setAttribute('d', playing ? 'M9 9h6v6H9z' : 'M10 8l6 4-6 4z');
  };
  function stop() {
    clearTimeout(timeout);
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
    if (!next || paused || document.hidden) return;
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
      piece.style.setProperty('--x', spread + 'vw');
      piece.style.setProperty('--end', 1.5 * spread + 'vw');
      piece.style.setProperty('--y', -(5 + (i * 7 % 12)) + 'vh');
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
      return;
    }
    selected = index;
    playing = sequence;
    updateButton();
    scenes[index].setAttribute('aria-pressed', 'true');
    bubble.textContent = lines[index];
    reader.textContent = 'Panel ' + (index + 1) + ' of 3. ' + lines[index];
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
    if (playing) return stop();
    setPaused(false);
    if (comic.getBoundingClientRect().bottom > innerHeight + 24) {
      comic.scrollIntoView({block:'nearest',behavior:reduced.matches ? 'instant' : 'smooth'});
    }
    show(0, true);
  });
  scenes.forEach((button, index) => button.addEventListener('click', () => {
    if (selected === index) stop();
    else show(index, false);
  }));
  // Stop panel announcements when the reader moves to the Mac instructions.
  document.querySelector('.details-link').addEventListener('click', stop);
  motion.addEventListener('click', () => setPaused(!paused));
  document.addEventListener('keydown', event => { if (event.key === 'Escape') stop(); });
  document.addEventListener('visibilitychange', () => document.hidden ? suspendTimer() : resumeTimer());
  reduced.addEventListener('change', () => { stop(); setPaused(false); });
  [play, motion, ...scenes].forEach(element => {element.hidden = false;});
  stop();
})();
