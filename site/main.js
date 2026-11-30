// Minerva's presence orb, drawn on a canvas: a dotted sphere, three orbits with comets, an amber
// worker ring, the spectrum HUD and the voice gauge's three arcs. A sketch of the app's shader, not
// the shader itself. Plus the hero's little conversation loop and reveal-on-scroll.
(() => {
  const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const TAU = Math.PI * 2;

  // Fibonacci sphere.
  const N = 380;
  const pts = [];
  for (let i = 0; i < N; i++) {
    const y = 1 - (i / (N - 1)) * 2;
    const r = Math.sqrt(1 - y * y);
    const a = i * Math.PI * (3 - Math.sqrt(5));
    pts.push([Math.cos(a) * r, y, Math.sin(a) * r]);
  }

  const rotY = (p, a) => [p[0] * Math.cos(a) + p[2] * Math.sin(a), p[1], -p[0] * Math.sin(a) + p[2] * Math.cos(a)];
  const rotX = (p, a) => [p[0], p[1] * Math.cos(a) - p[2] * Math.sin(a), p[1] * Math.sin(a) + p[2] * Math.cos(a)];
  const rotZ = (p, a) => [p[0] * Math.cos(a) - p[1] * Math.sin(a), p[0] * Math.sin(a) + p[1] * Math.cos(a), p[2]];

  const orbits = [
    { tiltX: 1.15, tiltZ: 0.35, speed: 0.55, color: [138, 180, 255] },
    { tiltX: 1.35, tiltZ: -0.9, speed: -0.42, color: [196, 155, 255] },
    { tiltX: 0.4, tiltZ: 1.2, speed: 0.33, color: [170, 200, 255] },
  ];
  const worker = { tiltX: 1.45, tiltZ: 0.15, speed: 0.25, color: [255, 179, 71] };

  // What the hero shows, in a loop: who speaks, what, whether the card is up, how loud.
  const script = [
    { who: 'minerva', said: '“Three things today. The first at half past nine.”', card: true, mode: 'speak', ms: 3800 },
    { who: 'you', said: '“Move the second one to two.”', card: true, mode: 'listen', ms: 2400 },
    { who: 'minerva', said: '“Done. Lunch with Ana is at two now.”', card: true, mode: 'speak', ms: 3000, edit: true },
    { who: 'minerva', said: '', card: false, mode: 'idle', ms: 2200 },
    { who: 'you', said: '“Minerva, what’s on today?”', card: false, mode: 'listen', ms: 2600 },
    { who: 'minerva', said: 'thinking…', card: false, mode: 'think', ms: 1200, reset: true },
  ];
  let step = 0, stepAt = performance.now();
  const caption = document.getElementById('caption');
  const said = document.getElementById('said');
  const who = caption && caption.querySelector('.who');
  const card = document.getElementById('card');
  const lunch = card && card.querySelector('.agenda li:nth-child(2) time');
  function applyStep() {
    const s = script[step];
    if (!caption) return;
    caption.style.opacity = 0;
    setTimeout(() => {
      who.textContent = s.who;
      said.textContent = s.said;
      caption.style.opacity = s.said ? 1 : 0;
    }, 180);
    card.classList.toggle('hidden', !s.card);
    if (s.reset) lunch.textContent = '13:00';
    if (s.edit) lunch.textContent = '14:00';
  }
  if (!reduce) applyStep();

  function level(t) {
    const mode = reduce ? 'idle' : script[step].mode;
    const n = 0.5 + 0.5 * Math.sin(t * 9.1) * Math.sin(t * 3.7 + 1) * Math.sin(t * 1.3);
    if (mode === 'speak') return 0.35 + 0.6 * Math.abs(n);
    if (mode === 'listen') return 0.2 + 0.45 * Math.abs(Math.sin(t * 6.3) * Math.sin(t * 2.1));
    if (mode === 'think') return 0.12;
    return 0.06;
  }

  function setup(canvas) {
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const css = canvas.getBoundingClientRect();
    const size = Math.max(css.width, 60);
    canvas.width = size * dpr;
    canvas.height = size * dpr;
    const ctx = canvas.getContext('2d');
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    return { canvas, ctx, size, lvl: 0, gauge: 0 };
  }

  function draw(o, t, compact) {
    const { ctx, size } = o;
    const c = size / 2;
    const R = size * (compact ? 0.3 : 0.2);
    ctx.clearRect(0, 0, size, size);
    o.lvl += (level(t) - o.lvl) * 0.12;
    const L = o.lvl;
    const mode = reduce ? 'idle' : script[step].mode;
    const spin = t * (mode === 'think' ? 0.9 : 0.35);

    // Glow.
    const g = ctx.createRadialGradient(c, c, R * 0.1, c, c, R * 1.9);
    g.addColorStop(0, `rgba(120,140,255,${0.22 + L * 0.25})`);
    g.addColorStop(0.5, 'rgba(110,90,220,0.08)');
    g.addColorStop(1, 'rgba(0,0,0,0)');
    ctx.fillStyle = g;
    ctx.fillRect(0, 0, size, size);

    const ring = (orb, radius, back) => {
      const steps = 120;
      const [r, gg, b] = orb.color;
      for (let i = 0; i < steps; i++) {
        const a0 = (i / steps) * TAU, a1 = ((i + 1) / steps) * TAU;
        const p0 = rotZ(rotX([Math.cos(a0) * radius, 0, Math.sin(a0) * radius], orb.tiltX), orb.tiltZ + spin * 0.15);
        const p1 = rotZ(rotX([Math.cos(a1) * radius, 0, Math.sin(a1) * radius], orb.tiltX), orb.tiltZ + spin * 0.15);
        if ((p0[2] < 0) !== back) continue;
        ctx.strokeStyle = `rgba(${r},${gg},${b},${back ? 0.12 : 0.38})`;
        ctx.lineWidth = compact ? 0.8 : 1.1;
        ctx.beginPath();
        ctx.moveTo(c + p0[0] * R, c + p0[1] * R);
        ctx.lineTo(c + p1[0] * R, c + p1[1] * R);
        ctx.stroke();
      }
      // Comet with a tail.
      const head = t * orb.speed * 2.2;
      for (let k = 0; k < 26; k++) {
        const a = head - k * 0.045 * Math.sign(orb.speed);
        const p = rotZ(rotX([Math.cos(a) * radius, 0, Math.sin(a) * radius], orb.tiltX), orb.tiltZ + spin * 0.15);
        if ((p[2] < 0) !== back) continue;
        const f = 1 - k / 26;
        ctx.fillStyle = `rgba(${Math.min(255, r + 60)},${Math.min(255, gg + 50)},${Math.min(255, b + 30)},${f * (back ? 0.3 : 0.9)})`;
        ctx.beginPath();
        ctx.arc(c + p[0] * R, c + p[1] * R, (compact ? 1.6 : 2.6) * f + 0.4, 0, TAU);
        ctx.fill();
      }
    };

    const all = compact ? orbits.slice(0, 2) : [...orbits, worker];
    const radii = compact ? [1.3, 1.22] : [1.32, 1.22, 1.42, 1.55];
    all.forEach((orb, i) => ring(orb, radii[i], true));

    // Sphere of dots, front ones brighter and larger.
    const proj = [];
    for (const p0 of pts) {
      let p = rotY(p0, spin);
      p = rotX(p, 0.35);
      proj.push(p);
    }
    proj.sort((a, b) => a[2] - b[2]);
    const breathe = 1 + L * 0.08;
    for (const p of proj) {
      const z = (p[2] + 1) / 2;
      const mix = (p[1] + 1) / 2;
      const r = 138 + (196 - 138) * mix, gg = 180 + (155 - 180) * mix, b = 255;
      ctx.fillStyle = `rgba(${r | 0},${gg | 0},${b},${0.12 + z * 0.75})`;
      ctx.beginPath();
      ctx.arc(c + p[0] * R * breathe, c + p[1] * R * breathe, (compact ? 0.5 : 0.7) + z * (compact ? 1.4 : 2.1), 0, TAU);
      ctx.fill();
    }
    all.forEach((orb, i) => ring(orb, radii[i], false));

    if (compact) return;

    // Spectrum HUD.
    const bars = 72, hudR = R * 1.78;
    for (let i = 0; i < bars; i++) {
      const a = (i / bars) * TAU - Math.PI / 2;
      const v = L * (0.35 + 0.65 * Math.abs(Math.sin(i * 1.7 + t * 5) * Math.cos(i * 0.6 - t * 3)));
      const len = 3 + v * R * 0.32;
      ctx.strokeStyle = `rgba(138,180,255,${0.18 + v * 0.7})`;
      ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.moveTo(c + Math.cos(a) * hudR, c + Math.sin(a) * hudR);
      ctx.lineTo(c + Math.cos(a) * (hudR + len), c + Math.sin(a) * (hudR + len));
      ctx.stroke();
    }

    // Voice gauge: after the owner speaks, the three bracket arcs fill (owner = all three, ice blue).
    const target = mode === 'listen' || script[step].reset || script[step].edit ? 1 : 0;
    o.gauge += (target - o.gauge) * 0.04;
    const gR = R * 2.08;
    const cols = ['255,138,76', '196,155,255', '138,180,255'];
    for (let k = 0; k < 3; k++) {
      const a0 = -Math.PI / 2 + k * (TAU / 3) + 0.14;
      const span = TAU / 3 - 0.28;
      ctx.lineCap = 'round';
      ctx.lineWidth = 3;
      ctx.strokeStyle = 'rgba(255,255,255,0.06)';
      ctx.beginPath(); ctx.arc(c, c, gR, a0, a0 + span); ctx.stroke();
      const fill = Math.max(0, Math.min(1, o.gauge * 3 - k));
      if (fill > 0) {
        ctx.strokeStyle = `rgba(${cols[2]},${0.85 * o.gauge})`;
        ctx.beginPath(); ctx.arc(c, c, gR, a0, a0 + span * fill); ctx.stroke();
      }
    }
  }

  const big = document.getElementById('orb');
  const mini = document.getElementById('orb-mini');
  const views = [];
  const init = () => {
    views.length = 0;
    if (big) views.push([setup(big), false]);
    if (mini && mini.offsetParent) views.push([setup(mini), true]);
  };
  init();
  addEventListener('resize', () => { clearTimeout(init.t); init.t = setTimeout(init, 150); });

  const t0 = performance.now();
  function frame(now) {
    if (!reduce && now - stepAt > script[step].ms) {
      step = (step + 1) % script.length;
      stepAt = now;
      applyStep();
    }
    const t = (now - t0) / 1000;
    for (const [v, compact] of views) draw(v, t, compact);
    if (!reduce) requestAnimationFrame(frame);
  }
  requestAnimationFrame(frame);

  // Reveal sections as they scroll in.
  const targets = document.querySelectorAll('.section, .strip');
  if ('IntersectionObserver' in window && !reduce) {
    const io = new IntersectionObserver((entries) => {
      for (const e of entries) if (e.isIntersecting) { e.target.classList.add('in'); io.unobserve(e.target); }
    }, { rootMargin: '0px 0px -8% 0px' });
    targets.forEach((el) => { el.classList.add('reveal'); io.observe(el); });
  }
})();
