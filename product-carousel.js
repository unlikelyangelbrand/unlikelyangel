(() => {
  const motion = window.matchMedia('(prefers-reduced-motion: reduce)');
  for (const root of document.querySelectorAll('[data-product-carousel]')) {
    const slides = Array.from(root.querySelectorAll('.ua-carousel-slide'));
    if (slides.length < 2) continue;
    const controls = root.querySelector('.ua-carousel-controls');
    const rotation = root.querySelector('.ua-carousel-rotation');
    const prev = root.querySelector('.ua-carousel-prev');
    const next = root.querySelector('.ua-carousel-next');
    const status = root.querySelector('.ua-carousel-status');
    const counter = root.querySelector('.ua-carousel-counter');
    const name = root.querySelector('.ua-carousel-sr');
    const viewport = root.querySelector('.ua-carousel-slides');
    let active = 0, running = !motion.matches, visible = !('IntersectionObserver' in window);
    let timer = null, touch = null, suppressClickUntil = 0, rotationPointerIntent = null, hovered = false;
    function render(index) {
      const focusedInOldSlide = slides[active].contains(document.activeElement);
      active = (index + slides.length) % slides.length;
      slides.forEach((slide, i) => { slide.hidden = i !== active; });
      counter.textContent = (active + 1) + ' / ' + slides.length;
      name.textContent = ': ' + slides[active].dataset.productName;
      if (focusedInOldSlide) next.focus({preventScroll:true});
    }
    function syncControls() {
      rotation.textContent = running ? 'Pause' : 'Play';
      rotation.setAttribute('aria-label', running ? 'Pause automatic product rotation' : 'Play automatic product rotation');
      status.setAttribute('aria-live', running ? 'off' : 'polite');
    }
    function schedule() {
      clearTimeout(timer);
      if (running && visible && !hovered && !document.hidden) timer = setTimeout(() => { render(active + 1); schedule(); }, 6500);
    }
    function stop() { running = false; syncControls(); schedule(); }
    function advance(step) { stop(); render(active + step); }
    root.dataset.enhanced = 'true';
    controls.hidden = false;
    render(0); syncControls();
    rotation.addEventListener('pointerdown', () => { rotationPointerIntent = running; });
    rotation.addEventListener('pointercancel', () => { rotationPointerIntent = null; });
    rotation.addEventListener('click', e => {
      running = e.detail > 0 && rotationPointerIntent !== null ? !rotationPointerIntent : !running;
      rotationPointerIntent = null;
      syncControls(); schedule();
    });
    prev.addEventListener('click', () => advance(-1));
    next.addEventListener('click', () => advance(1));
    // Never move a product away while someone is reading, touching or focusing it.
    root.addEventListener('focusin', stop);
    root.addEventListener('pointerenter', e => { if (e.pointerType === 'mouse') { hovered = true; schedule(); } });
    root.addEventListener('pointerleave', e => { if (e.pointerType === 'mouse') { hovered = false; schedule(); } });
    root.addEventListener('keydown', e => {
      if (e.key === 'ArrowLeft' || e.key === 'ArrowRight') {
        e.preventDefault(); advance(e.key === 'ArrowLeft' ? -1 : 1);
      }
    });
    viewport.addEventListener('pointerdown', e => {
      if (e.pointerType === 'touch' || e.pointerType === 'pen') {
        stop();
        touch = {x:e.clientX, y:e.clientY, id:e.pointerId};
      }
    });
    viewport.addEventListener('pointerup', e => {
      if (!touch || touch.id !== e.pointerId) return;
      const dx = e.clientX - touch.x, dy = e.clientY - touch.y;
      touch = null;
      if (Math.abs(dx) > 45 && Math.abs(dx) > Math.abs(dy)) {
        suppressClickUntil = Date.now() + 450;
        advance(dx < 0 ? 1 : -1);
      }
    });
    viewport.addEventListener('pointercancel', () => { touch = null; });
    viewport.addEventListener('click', e => {
      if (Date.now() < suppressClickUntil) { e.preventDefault(); e.stopPropagation(); }
    }, true);
    document.addEventListener('visibilitychange', schedule);
    if ('IntersectionObserver' in window) {
      new IntersectionObserver(entries => {
        visible = entries.some(entry => entry.isIntersecting);
        schedule();
      }, {threshold: .15}).observe(root);
    }
    const onMotionChange = e => { if (e.matches) stop(); };
    if (motion.addEventListener) motion.addEventListener('change', onMotionChange);
    else if (motion.addListener) motion.addListener(onMotionChange);
    schedule();
  }
})();
