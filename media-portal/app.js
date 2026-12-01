/* Home Media Center — demo interface. No network, no storage, no tracking. */
(function () {
  'use strict';
  var items = [
    { title: 'Neon Harbor', kind: 'Movie', year: '2026', poster: 'assets/poster-neon.svg', progress: 0, tag: 'Recently Added' },
    { title: 'Quiet Mountains', kind: 'Movie', year: '2025', poster: 'assets/poster-mountain.svg', progress: 0, tag: 'Recently Added' },
    { title: 'Orbit Nine', kind: 'Series', year: '2026', poster: 'assets/poster-orbit.svg', progress: 64, tag: 'Series' },
    { title: 'The Last Signal', kind: 'Movie', year: '2024', poster: 'assets/poster-signal.svg', progress: 31, tag: 'Movies' },
    { title: 'Greenhouse', kind: 'Series', year: '2025', poster: 'assets/poster-green.svg', progress: 0, tag: 'Series' },
    { title: 'Midnight Drive', kind: 'Movie', year: '2025', poster: 'assets/poster-drive.svg', progress: 78, tag: 'Movies' }
  ];
  var grid = document.getElementById('grid');
  var continueGrid = document.getElementById('continueGrid');
  var title = document.querySelector('[data-title]');
  var modal = document.getElementById('loginModal');
  var search = document.getElementById('search');
  var view = 'home';

  function card(item, compact) {
    var el = document.createElement(compact ? 'div' : 'button');
    el.className = compact ? 'row' : 'card';
    el.type = compact ? undefined : 'button';
    el.innerHTML = compact
      ? '<span class="poster" style="background:' + itemColor(item) + '"><img src="' + item.poster + '" alt=""></span>' +
        '<span class="meta"><strong>' + item.title + '</strong><br><small>' + item.kind + ' · ' + item.year + '</small>' +
        '<span class="progress"><i style="width:' + item.progress + '%"></i></span></span>'
      : '<span class="poster" style="background:' + itemColor(item) + '"><img src="' + item.poster + '" alt="">' +
        '<span class="play">▶</span></span><span class="card-body"><strong>' + item.title + '</strong>' +
        '<small>' + item.kind + ' · ' + item.year + '</small></span>';
    el.addEventListener('click', function () { toast('Demo only: “' + item.title + '” is a placeholder.'); });
    return el;
  }
  function itemColor(item) {
    var colors = { 'Neon Harbor': '#2a1d5c', 'Quiet Mountains': '#173b46', 'Orbit Nine': '#3b1d54',
      'The Last Signal': '#4a2230', 'Greenhouse': '#1b442f', 'Midnight Drive': '#262a55' };
    return colors[item.title] || '#252e42';
  }
  function render() {
    var q = (search.value || '').toLowerCase();
    var list = items.filter(function (x) {
      var match = !q || x.title.toLowerCase().indexOf(q) >= 0;
      if (view === 'movies') return match && x.kind === 'Movie';
      if (view === 'series') return match && x.kind === 'Series';
      if (view === 'recent') return match && x.tag === 'Recently Added';
      if (view === 'continue') return match && x.progress > 0;
      return match;
    });
    title.textContent = view === 'home' ? 'Recently Added' :
      ({ movies: 'Movies', series: 'Series', recent: 'Recently Added', continue: 'Continue Watching' }[view] || 'Library');
    grid.innerHTML = '';
    list.forEach(function (x) { grid.appendChild(card(x, false)); });
    if (!list.length) grid.innerHTML = '<p class="muted">Nothing here in this demo library.</p>';
    var ongoing = items.filter(function (x) { return x.progress > 0; });
    continueGrid.innerHTML = '';
    ongoing.forEach(function (x) { continueGrid.appendChild(card(x, true)); });
  }
  function toast(message) {
    var old = document.querySelector('.toast');
    if (old) old.remove();
    var t = document.createElement('div');
    t.className = 'toast';
    t.textContent = message;
    document.body.appendChild(t);
    window.setTimeout(function () { t.remove(); }, 2800);
  }
  function openModal() { modal.classList.add('open'); }
  function closeModal() { modal.classList.remove('open'); }

  document.querySelectorAll('[data-view]').forEach(function (b) {
    b.addEventListener('click', function () {
      view = b.getAttribute('data-view');
      document.querySelectorAll('.nav-item').forEach(function (n) { n.classList.remove('active'); });
      var nav = document.querySelector('.nav-item[data-view="' + view + '"]');
      if (nav) nav.classList.add('active');
      document.querySelector('.sidebar').classList.remove('open');
      render();
    });
  });
  document.querySelectorAll('[data-play]').forEach(function (b) {
    b.addEventListener('click', function () { toast('Demo only: playback is not connected.'); });
  });
  document.getElementById('menuToggle').addEventListener('click', function () {
    document.querySelector('.sidebar').classList.toggle('open');
  });
  ['profileBtn', 'userChip'].forEach(function (id) {
    document.getElementById(id).addEventListener('click', openModal);
  });
  modal.addEventListener('click', function (e) { if (e.target === modal) closeModal(); });
  document.getElementById('forgot').addEventListener('click', function (e) {
    e.preventDefault();
    toast('Demo only: no password recovery is implemented.');
  });
  document.getElementById('loginForm').addEventListener('submit', function (e) {
    e.preventDefault();
    var user = document.getElementById('username').value;
    closeModal();
    document.querySelector('.user-chip span:last-child').textContent = user || 'Guest';
    toast('Demo sign-in only. Nothing was sent or saved.');
  });
  search.addEventListener('input', render);
  render();
})();
