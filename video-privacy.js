(() => {
  for (const root of document.querySelectorAll('[data-ua-video-id]')) {
    const button = root.querySelector('.ua-video-load');
    const placeholder = root.querySelector('.ua-video-placeholder');
    const id = root.dataset.uaVideoId;
    const title = root.dataset.uaVideoTitle;
    if (!button || !placeholder || !/^[\w-]{11}$/.test(id) || !title) continue;
    button.hidden = false;
    button.addEventListener('click', () => {
      const player = document.createElement('iframe');
      player.src = 'https://www.youtube-nocookie.com/embed/' + id;
      player.title = title;
      player.allow = 'encrypted-media; picture-in-picture';
      player.allowFullscreen = true;
      player.style.border = '0';
      root.appendChild(player);
      placeholder.hidden = true;
      player.focus({preventScroll:true});
    }, {once:true});
  }
})();
