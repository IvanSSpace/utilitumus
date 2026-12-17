(() => {
  // Waterline and silhouette in the original moon illustration.
  const scene = {
    horizon: 804,
    x: 1142,
    y: 888,
    spacing: 300,
    tilt: 0.092,
    silhouette:
      "M907 804 Q914 822 962 841 L961 885 Q1050 892 1132 885 L1134 862 H1150 L1155 884 Q1230 889 1318 881 L1327 836 Q1367 816 1374 804 Z",
  };
  const artwork = document.querySelector(".artwork img");
  const canvas = document.querySelector(".water");
  const ctx = canvas.getContext("2d");
  if (!ctx) return;
  const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");
  const fps = 12;
  let visible = false;
  let timer;
  let render;

  function prepareWater(image) {
    const w = image.naturalWidth;
    const h = image.naturalHeight - scene.horizon;
    canvas.height = Math.round((h * canvas.width) / w);
    canvas.style.height = (100 * h) / image.naturalHeight + "%";
    const { width, height } = canvas;
    const frame = ctx.createImageData(width, height);
    const rgba = frame.data;
    const phase = new Float32Array(width * height);
    const detail = new Float32Array(width * height);
    const glow = new Float32Array(width * height);
    const silhouette = new Path2D(scene.silhouette);
    const tau = Math.PI * 2;
    for (let row = 0; row < height; row++) {
      const y = scene.horizon + ((row + 0.5) * h) / height;
      const dy = y - scene.y;
      const fade = Math.min(1, (y - scene.horizon) / 40);
      for (let col = 0; col < width; col++) {
        const x = ((col + 0.5) * w) / width;
        if (x > 895 && x < 1380 && ctx.isPointInPath(silhouette, x, y)) continue;
        const i = row * width + col;
        // Project circular crests into shallow ellipses on the lake plane.
        const radius = Math.hypot(x - scene.x, dy / scene.tilt) / (1 + dy * 0.002);
        const chop = Math.sin(0.047 * x + 0.25 * y) + 0.55 * Math.sin(0.09 * x - 0.46 * y);
        phase[i] = (radius * tau) / scene.spacing + 0.16 * chop;
        detail[i] = 0.031 * x + 0.36 * y + 1.6 * chop;
        glow[i] = fade * Math.min(1, x / 660) * Math.min(1, radius / 70);
      }
    }

    return (seconds) => {
      // One expanding front per second, with smaller ripples between them.
      const t = (seconds * tau) / 3;
      for (let i = 0; i < phase.length; i++) {
        if (glow[i] === 0) continue;
        const shimmer = Math.sin(detail[i] + 2 * t);
        const angle = phase[i] - 3 * t + 0.14 * shimmer;
        const crest = Math.max(0, Math.cos(angle));
        const glint = crest ** 8 * (0.82 + 0.18 * shimmer);
        const light =
          glint + 0.26 * Math.sin(angle - 0.9) + 0.16 * Math.sin(2 * angle + shimmer) + 0.1 * shimmer;
        const p = i * 4;
        rgba[p] = light > 0 ? 220 : 22;
        rgba[p + 1] = light > 0 ? 244 : 56;
        rgba[p + 2] = light > 0 ? 255 : 115;
        rgba[p + 3] = glow[i] * Math.abs(light) * 192;
      }
      ctx.putImageData(frame, 0, 0);
    };
  }

  function updatePlayback() {
    clearInterval(timer);
    if (render && visible && !document.hidden && !reducedMotion.matches) {
      timer = setInterval(() => render(performance.now() / 1000), 1000 / fps);
    }
  }

  new IntersectionObserver(([entry]) => {
    visible = entry.isIntersecting;
    updatePlayback();
  }).observe(canvas);
  document.addEventListener("visibilitychange", updatePlayback);
  reducedMotion.addEventListener("change", updatePlayback);
  function start() {
    render = prepareWater(artwork);
    render(0);
    updatePlayback();
  }
  if (artwork.complete && artwork.naturalWidth) start();
  else artwork.addEventListener("load", start, { once: true });
})();
