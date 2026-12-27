function labels(names) {
  names = names.map(name => name.replace(/^.*?_Ani_(?=.)/i, ''));
  let prefix = names.length > 1 ? names[0] : '';
  for (const name of names) {
    let n = 0;
    while (n < prefix.length && name[n] === prefix[n]) n++;
    prefix = prefix.slice(0, n);
  }
  // Only remove a shared namespace, never part of an action name.
  const cut = prefix.search(/[^\s_./\\:|-]*$/);
  return names.map((name, i) => {
    const title = (name.slice(cut) || name).replace(/[_\s]+/g, ' ').trim();
    return title ? `${i + 1}. ${title.slice(0, 128)}` : `动作 ${i + 1}`;
  });
}

function stamp(seconds) {
  const ticks = Math.round(seconds * 100);
  const pad = value => String(value).padStart(2, '0');
  return Math.floor(ticks / 6000) + ':' + pad(Math.floor(ticks / 100) % 60) + '.' + pad(ticks % 100);
}

// Each loaded GLB owns its own listeners, request and frame clock. A paused or
// hidden preview never queues animation frames or accrues time in the background.
export function attachPlayback(model, draw, notify) {
  const el = id => document.getElementById(id);
  const bar = el('playback'), menu = el('clip'), play = el('play');
  const seek = el('seek'), clock = el('time'), status = el('motion-status');
  const motion = model.motion;
  if (!motion?.names.length) {
    bar.hidden = true;
    notify('finished');
    return () => {};
  }
  const names = motion.names.map(name => String(name ?? '').slice(0, 512));
  const list = document.createDocumentFragment();
  list.append(new Option('初始姿态', '-1'));
  labels(names).forEach((title, index) => {
    const option = new Option(title, String(index));
    option.title = names[index] || title;
    list.append(option);
  });
  menu.replaceChildren(list);
  bar.hidden = false;

  const events = new AbortController();
  const options = { signal: events.signal };
  let request, clip, playing = false, dragging = false;
  let seconds = 0, frame = 0, last = 0;

  function controls(message = '') {
    play.disabled = seek.disabled = !clip?.duration;
    play.dataset.playing = String(playing);
    play.title = playing ? '暂停动画' : '播放动画';
    play.setAttribute('aria-label', play.title);
    status.title = status.textContent = message;
    status.hidden = !message;
    seek.hidden = clock.hidden = !!message;
  }

  function schedule() {
    if (frame) cancelAnimationFrame(frame);
    last = performance.now();
    frame = playing && !document.hidden && !dragging ? requestAnimationFrame(tick) : 0;
  }

  function pose(time) {
    seconds = time;
    clip.apply(time);
    draw();
    seek.valueAsNumber = time;
    clock.textContent = stamp(time) + ' / ' + stamp(clip.duration);
  }

  function tick(now) {
    frame = 0;
    if (!playing || document.hidden || dragging) return;
    const delta = now - last;
    if (delta >= 1000 / 30 - 0.5) {
      last = now;
      try { pose((seconds + delta / 1000) % clip.duration); }
      catch { failed(); return; }
    }
    frame = requestAnimationFrame(tick);
  }

  function stop() {
    request?.abort();
    request = null;
    playing = dragging = false;
    schedule();
    clip?.dispose();
    clip = null;
    seconds = 0;
    seek.value = '0';
    clock.textContent = '0:00.00 / 0:00.00';
  }

  function failed() {
    stop();
    controls('动作无法播放，请选择其他片段');
    notify('animation-error');
    draw();
  }

  async function select(index) {
    stop();
    menu.value = String(index);
    menu.title = menu.selectedOptions[0].title || '初始姿态';
    controls(index < 0 ? '' : '正在读取动作…');
    draw();
    if (index < 0) return;
    request = new AbortController();
    const { signal } = request;
    try {
      const loaded = await motion.load(index, signal);
      if (signal.aborted) { loaded.dispose(); return; }
      clip = loaded;
      if (!Number.isFinite(clip.duration) || clip.duration < 0) throw new Error('无效的动作时长');
      seek.max = String(clip.duration || 1);
      playing = clip.duration > 0;
      controls();
      pose(0);
      notify('animated');
      schedule();
    } catch {
      if (!signal.aborted) failed();
    }
  }

  menu.addEventListener('change', () => select(Number(menu.value)), options);
  play.addEventListener('click', () => {
    playing = !playing;
    controls();
    schedule();
  }, options);
  seek.addEventListener('pointerdown', event => {
    if (seek.disabled) return;
    dragging = true;
    seek.setPointerCapture(event.pointerId);
    schedule();
  }, options);
  seek.addEventListener('lostpointercapture', () => {
    dragging = false;
    schedule();
  }, options);
  seek.addEventListener('input', () => {
    if (!clip) return;
    try { pose(seek.valueAsNumber); } catch { failed(); }
  }, options);
  document.addEventListener('visibilitychange', schedule, options);

  const loop = names.findIndex(name => /idle_loop$/i.test(name));
  select(loop >= 0 ? loop : Math.max(0, names.findIndex(name => /idle/i.test(name))));
  return () => {
    events.abort();
    stop();
    menu.replaceChildren();
    bar.hidden = true;
  };
}
