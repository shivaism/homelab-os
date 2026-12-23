(() => {
  const $ = (id) => document.getElementById(id);
  let items = [];
  let lastListJson = '';
  let lastListingJson = '';
  let current = null;
  let saving = false;
  const checked = new Set();
  let marker = null;

  // Remembered settings. Storage can be unavailable, so every access is guarded.
  const store = {
    get(key) { try { return localStorage.getItem(key); } catch { return null; } },
    set(key, value) { try { localStorage.setItem(key, value); } catch { /* ignore */ } },
  };

  // Map: one shared map for whichever file is selected. If Leaflet fails to load,
  // the rest of the page must still work: only the map is lost.
  let map = null;
  try {
    map = new L.Map('map').setView([0, 0], 2);
    new L.TileLayer('https://tile.openstreetmap.org/{z}/{x}/{y}.png', {
      maxZoom: 19,
      // OpenStreetMap blocks tile requests with no referrer. The page's own policy is
      // same-origin, so the tiles need this one to send the page's origin.
      referrerPolicy: 'strict-origin-when-cross-origin',
      attribution: '&copy; OpenStreetMap contributors',
    }).addTo(map);
    map.on('click', (e) => setLocation(e.latlng.lat, e.latlng.lng));
  } catch {
    // No Leaflet: the map stays dark and setLocation is a no-op below.
  }

  function setLocation(lat, lon) {
    $('lat').value = lat.toFixed(6);
    $('lon').value = lon.toFixed(6);
    if (!map) return;
    if (marker) marker.setLatLng([lat, lon]);
    else marker = new L.Marker([lat, lon]).addTo(map);
  }

  function clearLocation() {
    $('lat').value = '';
    $('lon').value = '';
    if (marker) { map.removeLayer(marker); marker = null; }
  }

  // Default to the last offset used, or this browser's time zone.
  function defaultOffset() {
    const saved = store.get('offset');
    if (saved && /^[+-]\d{2}:\d{2}$/.test(saved)) return saved;
    const mins = -new Date().getTimezoneOffset();
    const sign = mins >= 0 ? '+' : '-';
    const abs = Math.abs(mins);
    return `${sign}${String(Math.floor(abs / 60)).padStart(2, '0')}:${String(abs % 60).padStart(2, '0')}`;
  }

  function setStatus(text, kind) {
    const s = $('status');
    s.textContent = text;
    s.className = kind || '';
  }

  function formatSize(bytes) {
    if (bytes > 1e6) return (bytes / 1e6).toFixed(1) + ' MB';
    return Math.max(1, Math.round(bytes / 1e3)) + ' KB';
  }

  // Files the Save button will apply to: the ticked ones, or the open one.
  function targets() {
    const names = items.map((i) => i.name).filter((n) => checked.has(n));
    if (names.length) return names;
    return current ? [current.name] : [];
  }

  function updateSaveLabel() {
    const n = targets().length;
    $('save').textContent = n > 1 ? `Save date to ${n} files` : 'Save date';
  }

  function placeholder(item) {
    const div = document.createElement('div');
    div.className = 'thumb';
    div.textContent = item.kind === 'video' ? 'video' : 'no preview';
    return div;
  }

  function render() {
    const list = $('list');
    list.innerHTML = '';
    $('empty').hidden = items.length > 0;
    for (const item of items) {
      const card = document.createElement('div');
      card.dataset.name = item.name;
      card.className = 'card';
      if (current && current.name === item.name) card.classList.add('selected');

      const box = document.createElement('input');
      box.type = 'checkbox';
      box.checked = checked.has(item.name);
      box.title = 'Include in batch save';
      box.addEventListener('click', (e) => {
        e.stopPropagation();
        if (box.checked) checked.add(item.name); else checked.delete(item.name);
        updateSaveLabel();
      });

      const thumb = document.createElement('img');
      thumb.className = 'thumb';
      thumb.alt = '';
      thumb.loading = 'lazy';
      thumb.src = item.thumb;
      thumb.addEventListener('error', () => thumb.replaceWith(placeholder(item)));

      const meta = document.createElement('div');
      meta.className = 'meta';
      const strong = document.createElement('strong');
      strong.textContent = item.name;
      meta.append(strong);
      for (const line of [formatSize(item.size), item.hint, item.has_gps ? 'has location' : null]) {
        if (!line) continue;
        meta.append(document.createElement('br'), document.createTextNode(line));
      }

      card.append(box, thumb, meta);
      card.addEventListener('click', () => select(item));
      list.append(card);
    }
    updateSaveLabel();
  }

  // The card for a file name, to move the selection without rebuilding the list:
  // render() would recreate every card and re-request every thumbnail on each click.
  function cardFor(name) {
    for (const card of $('list').children) {
      if (card.dataset.name === name) return card;
    }
    return null;
  }

  function select(item) {
    if (current) {
      const previous = cardFor(current.name);
      if (previous) previous.classList.remove('selected');
    }
    current = item;
    const wasHidden = $('editor').hidden;
    $('editor').hidden = false;
    if (wasHidden && map) map.invalidateSize();
    const preview = $('preview');
    preview.hidden = false;
    preview.onerror = () => { preview.hidden = true; };
    preview.src = item.thumb;
    $('file').textContent = item.name;
    // Keep the date, time and offset from the last file in this session: batches
    // usually share them. The offset alone comes back across sessions, since a time
    // zone rarely changes; a saved date from a previous sitting would silently
    // stamp a new batch with a week-old date.
    if (!$('offset').value) $('offset').value = defaultOffset();
    if ($('status').className !== 'warn' && $('status').className !== 'error') {
      setStatus('');
    }
    // Stays disabled while a batch save is in flight: re-enabling here would let a
    // second save loop run over the files the first one is still working through.
    $('save').disabled = saving;
    const card = cardFor(item.name);
    if (card) card.classList.add('selected');
  }

  async function loadPending() {
    const res = await fetch('/api/pending');
    if (!res.ok) return;  // a transient error keeps the last good list on screen
    const text = await res.text();
    let list;
    try {
      list = JSON.parse(text);
    } catch {
      return;  // a body that isn't the list must not evict the good one
    }
    if (text === lastListJson) return;  // unchanged: keep the list, and its thumbnails, as is
    lastListJson = text;
    items = list;
    const names = new Set(items.map((i) => i.name));
    for (const n of [...checked]) if (!names.has(n)) checked.delete(n);
    if (current && !names.has(current.name)) {
      current = null;
      $('editor').hidden = true;
    }
    render();
  }

  async function saveOne(name, body) {
    const res = await fetch('/api/save', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ ...body, name }),
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(`${name}: ${data.error || 'save failed'}`);
    return { warning: data.warning ? `${name}: ${data.warning}` : null, duplicate: !!data.duplicate };
  }

  $('save').addEventListener('click', async () => {
    const names = targets();
    if (!names.length) return;
    const date = $('date').value;
    let time = $('time').value;
    const offset = $('offset').value.trim();
    if (!date) return setStatus('Choose a date.', 'error');
    if (!/^[+-]\d{2}:\d{2}$/.test(offset)) return setStatus('Time zone must look like +07:00.', 'error');
    if (!time) {
      if (!confirm('No time is set. Save as midnight (00:00)?')) return;
      time = '00:00';
    }

    const body = { date, time, offset };
    const latText = $('lat').value.trim();
    const lonText = $('lon').value.trim();
    if (latText !== '' || lonText !== '') {
      // Both or neither: a lone coordinate would silently save the other as 0.
      // And a value like "37,5668" parses as NaN, which JSON.stringify turns into
      // null — the location would be dropped with a green "Saved", so refuse here.
      if (latText === '' || lonText === '') return setStatus('Set both latitude and longitude, or neither.', 'error');
      const lat = Number(latText), lon = Number(lonText);
      if (!Number.isFinite(lat) || !Number.isFinite(lon)) {
        return setStatus('Latitude and longitude must be numbers, like 37.5668.', 'error');
      }
      body.lat = lat;
      body.lon = lon;
    }
    store.set('offset', offset);

    saving = true;
    $('save').disabled = true;
    const warnings = [];
    const errors = [];
    let done = 0;
    let dupes = 0;
    for (const name of names) {
      setStatus(`Saving ${done + 1} of ${names.length}…`);
      try {
        const result = await saveOne(name, body);
        if (result.warning) warnings.push(result.warning);
        if (result.duplicate) dupes += 1;
        checked.delete(name);
        done += 1;
      } catch (err) {
        errors.push(err.message);
      }
    }
    // Each save files the file at once; a duplicate of an archived photo is removed instead.
    const dupeNote = dupes ? ` ${dupes} already in the archive, so removed from the inbox.` : '';
    if (errors.length) setStatus(`Saved ${done} of ${names.length}.${dupeNote} ${errors.join(' ')}`, 'error');
    else if (warnings.length) setStatus(`Saved and filed ${done}.${dupeNote} ${warnings.join(' ')}`, 'warn');
    else setStatus(`Saved and filed ${done}.${dupeNote}`, 'ok');
    // The location belongs to the batch that just saved. It's cleared once every
    // file saved, so a failed one can be retried with the same coordinates; a
    // leftover location would otherwise stamp the next, unrelated batch.
    if (!errors.length) clearLocation();
    saving = false;
    $('save').disabled = false;
    lastListJson = '';
    await loadPending();
  });

  function setAllChecked(value) {
    if (value) items.forEach((i) => checked.add(i.name));
    else checked.clear();
    for (const box of $('list').querySelectorAll('input[type="checkbox"]')) {
      box.checked = value;
    }
    updateSaveLabel();
  }
  $('select-all').addEventListener('click', () => setAllChecked(true));
  $('select-none').addEventListener('click', () => setAllChecked(false));
  $('clear-loc').addEventListener('click', clearLocation);
  $('lat').addEventListener('change', syncMarkerFromInputs);
  $('lon').addEventListener('change', syncMarkerFromInputs);
  function syncMarkerFromInputs() {
    const latText = $('lat').value.trim(), lonText = $('lon').value.trim();
    const lat = Number(latText), lon = Number(lonText);
    if (latText && lonText && Number.isFinite(lat) && Number.isFinite(lon)) {
      setLocation(lat, lon);
      if (map) map.setView([lat, lon], 13);
    }
  }

  // Folder listings: Inbox and Outbox, as the server sees them.
  async function loadListings() {
    const res = await fetch('/api/listing');
    if (!res.ok) return;  // keep the last listing on screen
    const text = await res.text();
    let data;
    try {
      data = JSON.parse(text);
    } catch {
      return;
    }
    if (text === lastListingJson) return;
    lastListingJson = text;
    for (const key of ['inbox', 'outbox']) {
      const { files, total } = data[key];
      $(`${key}-count`).textContent = `(${total})`;
      $(`${key}-files`).replaceChildren(...files.map((f) => {
        const li = document.createElement('li');
        li.textContent = `${f.name} · ${formatSize(f.size)} · ${f.modified.replace('T', ' ')}`;
        return li;
      }));
      $(`${key}-more`).hidden = total <= files.length;
      $(`${key}-more`).textContent = `Showing ${files.length} of ${total}.`;
    }
  }

  // The page asks the server for a run, and a systemd unit does the work. The page then
  // polls the state until the run is over. busyIngest remembers the last state seen, so
  // the lists refresh once a run ends.
  let busyIngest = false;
  const when = (iso) => (iso || '').replace('T', ' ');
  function showIngest(state) {
    const running = state.state === 'running';
    const queued = Boolean(state.queued);
    if (!running && !queued && !state.state) return;  // no run has happened yet
    $('ingest-panel').hidden = false;
    $('ingest').disabled = running || queued;
    const msg = $('ingest-msg');
    if (running) {
      msg.textContent = `Ingest running, started ${when(state.started)}…`;
      msg.className = '';
    } else if (queued) {
      msg.textContent = 'Ingest requested; it starts in a moment.';
      msg.className = '';
    } else {
      msg.textContent = state.ok
        ? `Ingest succeeded at ${when(state.finished)}.`
        : `Ingest failed at ${when(state.finished)}. See the output below.`;
      msg.className = state.ok ? 'ok' : 'error';
    }
    $('ingest-out').textContent = state.output || '';
    $('ingest-out').hidden = !state.output;
  }

  async function pollIngest() {
    const res = await fetch('/api/ingest').catch(() => null);
    if (!res || !res.ok) return;
    const state = await res.json().catch(() => null);
    if (!state) return;
    const wasBusy = busyIngest;
    busyIngest = Boolean(state.queued) || state.state === 'running';
    showIngest(state);
    if (busyIngest) setTimeout(pollIngest, 2000);
    if (wasBusy && !busyIngest) {
      loadPending();
      loadListings();
    }
  }

  $('ingest').addEventListener('click', async () => {
    $('ingest').disabled = true;
    try {
      const res = await fetch('/api/ingest', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: '{}',
      });
      if (res.status === 409) return pollIngest();  // a run is already going: show it
      if (!res.ok) {
        const data = await res.json().catch(() => ({}));
        $('ingest-panel').hidden = false;
        $('ingest-msg').textContent = data.error || 'Could not start the ingest.';
        $('ingest-msg').className = 'error';
        $('ingest').disabled = false;
        return;
      }
    } catch {
      $('ingest-panel').hidden = false;
      $('ingest-msg').textContent = 'Could not reach the server to start the ingest.';
      $('ingest-msg').className = 'error';
      $('ingest').disabled = false;
      return;
    }
    busyIngest = true;
    pollIngest();
  });

  async function refreshLoop() {
    await Promise.allSettled([loadPending(), loadListings()]);
    setTimeout(refreshLoop, 30000);
  }

  $('offset').value = defaultOffset();
  pollIngest();
  refreshLoop();
})();
