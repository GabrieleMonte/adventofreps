// A short confetti burst on a full-screen canvas. No dependencies.

const COLOURS = ['#d4ff3a', '#d4ff3a', '#f3f1ea', '#a7abb3'];
const GRAVITY = 1500;       // px / s^2
const DRAG = 0.9;           // velocity kept per second, as a power
const LIFETIME = 2.6;       // s

export function confetti(canvas, pieces = 150) {
  if (matchMedia('(prefers-reduced-motion: reduce)').matches) {
    return;
  }

  const ratio = Math.min(devicePixelRatio || 1, 2);
  const width = canvas.clientWidth;
  const height = canvas.clientHeight;
  canvas.width = width * ratio;
  canvas.height = height * ratio;

  const ctx = canvas.getContext('2d');
  ctx.scale(ratio, ratio);

  // Two cannons, bottom left and bottom right, firing up and inwards.
  const parts = Array.from({ length: pieces }, (_, i) => {
    const fromLeft = i % 2 === 0;
    const angle = (fromLeft ? -Math.PI / 3 : (-2 * Math.PI) / 3) + (Math.random() - 0.5) * 0.9;
    const speed = 700 + Math.random() * 900;
    return {
      x: fromLeft ? 0 : width,
      y: height * 0.92,
      vx: Math.cos(angle) * speed,
      vy: Math.sin(angle) * speed,
      w: 5 + Math.random() * 7,
      h: 3 + Math.random() * 5,
      spin: Math.random() * Math.PI,
      spinRate: (Math.random() - 0.5) * 14,
      colour: COLOURS[i % COLOURS.length],
    };
  });

  const started = performance.now();
  let last = started;

  const frame = (now) => {
    const dt = Math.min(0.033, (now - last) / 1000);
    const age = (now - started) / 1000;
    last = now;

    ctx.clearRect(0, 0, width, height);
    ctx.globalAlpha = Math.max(0, Math.min(1, (LIFETIME - age) / 0.6));

    for (const p of parts) {
      p.vx *= DRAG ** dt;
      p.vy = p.vy * DRAG ** dt + GRAVITY * dt;
      p.x += p.vx * dt;
      p.y += p.vy * dt;
      p.spin += p.spinRate * dt;

      ctx.save();
      ctx.translate(p.x, p.y);
      ctx.rotate(p.spin);
      ctx.fillStyle = p.colour;
      ctx.fillRect(-p.w / 2, -p.h / 2, p.w, p.h * Math.abs(Math.cos(p.spin * 1.3)) + 1);
      ctx.restore();
    }

    if (age < LIFETIME) {
      requestAnimationFrame(frame);
    } else {
      ctx.clearRect(0, 0, width, height);
    }
  };
  requestAnimationFrame(frame);
}
