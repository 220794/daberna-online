/* Daberna Online multiplayer room client.
 * Uses authenticated Arianet RPCs; the database is authoritative for draws and wins.
 */
(() => {
  const el = id => document.getElementById(id);
  const state = { room: null, pollTimer: null, drawTimer: null, busy: false, lastCalled: 0, markedNumbers: new Set(), markTimers: new Map() };
  const token = () => sessionStorage.getItem('daberna_access_token') || '';
  const userId = () => sessionStorage.getItem('daberna_user_id') || '';
  const roomCode = () => sessionStorage.getItem('daberna_room_code') || '';

  async function rpc(name, args) {
    const response = await fetch(BAAS_URL + '/rest/v1/rpc/' + name, {
      method: 'POST',
      headers: {
        apikey: BAAS_ANON_KEY,
        Authorization: 'Bearer ' + token(),
        'Content-Type': 'application/json'
      },
      body: JSON.stringify(args)
    });
    const data = await response.json().catch(() => ({}));
    if (!response.ok) throw new Error(data.message || data.details || data.hint || 'ارتباط با سرور بازی ناموفق بود.');
    return data;
  }

  function cardsForPlayer() {
    return Array.from({ length: Number(el('cardCount').value || 1) }, () => makeCard());
  }

  function setBusy(busy, message) {
    ['createRoomBtn', 'joinRoomBtn'].forEach(id => { if (el(id)) el(id).disabled = busy; });
    if (message) el('status').textContent = message;
  }

  function showGame() {
    el('setup').classList.add('hidden');
    el('game').classList.remove('hidden');
    el('winner').classList.add('hidden');
  }

  function escapeHtml(value) {
    return String(value).replace(/[&<>"']/g, ch => ({ '&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;', "'":'&#39;' }[ch]));
  }

  function scheduleAutoMarks(called) {
    called.forEach(number => {
      if (state.markedNumbers.has(number) || state.markTimers.has(number)) return;
      const timer = setTimeout(() => {
        state.markTimers.delete(number);
        state.markedNumbers.add(number);
        if (state.room) renderRoom(state.room);
      }, 3000);
      state.markTimers.set(number, timer);
    });
  }

  function markNumber(number) {
    if (!state.room || !(state.room.called_numbers || []).includes(number)) return;
    const timer = state.markTimers.get(number);
    if (timer) clearTimeout(timer);
    state.markTimers.delete(number);
    state.markedNumbers.add(number);
    renderRoom(state.room);
  }

  function renderRoom(room) {
    state.room = room;
    const players = room.players || [];
    const called = room.called_numbers || [];
    scheduleAutoMarks(called);
    const winnerIds = Array.isArray(room.winner_user_ids) ? room.winner_user_ids : (room.winner_user_id ? [room.winner_user_id] : []);
    const mine = players.find(p => p.user_id === userId());
    const isHost = room.host_user_id === userId();
    const hostIsPresent = players.some(p => p.user_id === room.host_user_id);
    const canStart = room.status === 'waiting' && (isHost || !hostIsPresent);
    el('roomCodeValue').textContent = room.code;
    el('roundLabel').textContent = fa(players.length) + ' از ۱۰ بازیکن';
    el('numberBoard').innerHTML = Array.from({ length: 90 }, (_, i) => i + 1)
      .map(n => '<div class="board-cell ' + (called.includes(n) ? 'called' : '') + '">' + fa(n) + '</div>').join('');
    const recent = called.slice(-5).reverse();
    el('calledBalls').innerHTML = Array.from({ length: 5 }, (_, i) =>
      recent[i] === undefined ? '<span class="ball-placeholder"></span>' :
      '<span class="ball ' + (i === 0 ? 'latest' : '') + '">' + fa(recent[i]) + '</span>'
    ).join('');

    if (mine) {
      el('myCards').innerHTML = (mine.cards || []).map((card, i) =>
        '<div class="player-card"><div class="card-head"><span>کافه راشن · کارت ' + fa(i + 1) +
        '</span><span>۱۵ عدد</span></div><div class="card-grid">' +
        card.flat().map(n => n === null ? '<div class="cell empty"></div>' :
          '<div class="cell ' + (state.markedNumbers.has(n) ? 'marked' : (called.includes(n) ? 'called-pending' : '')) + '"' + (called.includes(n) ? ' data-number="' + n + '" role="button" tabindex="0" aria-label="علامت زدن عدد ' + fa(n) + '"' : '') + '>' + fa(n) + '</div>').join('') +
        '</div></div>'
      ).join('');
    }

    el('roomPlayers').innerHTML = players.map(p => {
      const isWinner = winnerIds.includes(p.user_id);
      const isMe = p.user_id === userId();
      return '<div class="player ' + (isWinner ? 'winner' : '') + '"><strong>' +
        escapeHtml(p.username) + (isMe ? ' (شما)' : '') + (isWinner ? ' 🏆' : '') +
        '</strong><small>' + (room.host_user_id === p.user_id ? 'میزبان' : 'بازیکن') +
        ' · ' + fa(Number(p.card_count || 0)) + ' کارت</small></div>';
    }).join('');

    el('hostStartBtn').classList.toggle('hidden', !canStart);
    el('hostStartBtn').disabled = players.length < 2;
    el('winner').classList.toggle('hidden', room.status !== 'finished');
    if (room.status === 'finished') {
      const winners = players.filter(p => winnerIds.includes(p.user_id));
      el('winner').textContent = winners.length
        ? '🏆 برندگان مسابقه: ' + winners.map(p => p.username).join('، ')
        : 'مسابقه پایان یافت.';
      el('status').textContent = 'مسابقه تمام شد؛ ' + fa(called.length) + ' عدد خوانده شد.';
    } else if (room.status === 'playing') {
      el('status').textContent = 'مسابقه زنده است؛ قرعه‌کشی خودکار و مستقل از سازنده اتاق ادامه دارد.';
    } else {
      el('status').textContent = !hostIsPresent
        ? (players.length < 2 ? 'سازنده اتاق خارج شده؛ برای شروع حداقل دو بازیکن لازم است.' : 'سازنده اتاق خارج شده؛ هر بازیکن می‌تواند مسابقه را شروع کند.')
        : (isHost
          ? (players.length < 2 ? 'کد اتاق را برای دوستانت بفرست؛ شروع از ۲ بازیکن.' : 'بازیکنان آماده‌اند؛ می‌توانی مسابقه را شروع کنی.')
          : 'به اتاق پیوستی؛ منتظر شروع سازنده اتاق بمان.');
    }

    if (called.length > state.lastCalled) {
      const latest = called[called.length - 1];
      if (latest) announceNumber(latest);
    }
    state.lastCalled = called.length;
    if (room.status === 'playing') startDrawLoop();
    else stopDrawLoop();
  }

  el('myCards').addEventListener('click', event => {
    const cell = event.target.closest('[data-number]');
    if (cell) markNumber(Number(cell.dataset.number));
  });
  el('myCards').addEventListener('keydown', event => {
    if (event.key !== 'Enter' && event.key !== ' ') return;
    const cell = event.target.closest('[data-number]');
    if (cell) { event.preventDefault(); markNumber(Number(cell.dataset.number)); }
  });

  function clearAutoMarks() {
    state.markTimers.forEach(timer => clearTimeout(timer));
    state.markTimers.clear();
    state.markedNumbers.clear();
  }

  function stopDrawLoop() {
    if (state.drawTimer) clearInterval(state.drawTimer);
    state.drawTimer = null;
  }

  function startDrawLoop() {
    if (state.drawTimer) return;
    state.drawTimer = setInterval(async () => {
      if (!state.room || state.room.status !== 'playing' || state.busy) return;
      try {
        state.busy = true;
        const next = await rpc('draw_daberna_number', { p_code: state.room.code });
        renderRoom(next);
      } catch (error) {
        // Every connected member may request a draw. The database serializes
        // requests and permits only one new number per four-second window.
        el('status').textContent = error.message;
      } finally {
        state.busy = false;
      }
    }, 4000);
  }

  async function refreshRoom() {
    if (!roomCode() || !token() || state.busy) return;
    try {
      const room = await rpc('get_daberna_room', { p_code: roomCode() });
      renderRoom(room);
    } catch (error) {
      el('status').textContent = error.message;
      stopPolling();
    }
  }

  function stopPolling() {
    if (state.pollTimer) clearInterval(state.pollTimer);
    state.pollTimer = null;
  }

  function startPolling() {
    stopPolling();
    state.pollTimer = setInterval(refreshRoom, 1800);
  }

  function enterRoom(room) {
    sessionStorage.setItem('daberna_room_code', room.code);
    state.lastCalled = 0;
    clearAutoMarks();
    showGame();
    renderRoom(room);
    startPolling();
    if (window.prepareNumberAudio) prepareNumberAudio();
    if (window.startMusic) startMusic();
  }

  el('createRoomBtn').addEventListener('click', async () => {
    if (!token()) { el('status').textContent = 'برای ساخت اتاق ابتدا وارد حساب شو.'; return; }
    setBusy(true, 'در حال ساخت اتاق آنلاین...');
    try {
      const room = await rpc('create_daberna_room', { p_cards: cardsForPlayer() });
      enterRoom(room);
    } catch (error) {
      el('status').textContent = error.message;
    } finally { setBusy(false); }
  });

  el('joinRoomBtn').addEventListener('click', async () => {
    if (!token()) { el('status').textContent = 'برای پیوستن به اتاق ابتدا وارد حساب شو.'; return; }
    const code = el('roomCodeInput').value.replace(/[^0-9۰-۹٠-٩]/g, '')
      .replace(/[۰-۹]/g, d => '۰۱۲۳۴۵۶۷۸۹'.indexOf(d))
      .replace(/[٠-٩]/g, d => '٠١٢٣٤٥٦٧٨٩'.indexOf(d));
    if (!/^\d{6}$/.test(code)) { el('status').textContent = 'کد اتاق باید ۶ رقم باشد.'; return; }
    setBusy(true, 'در حال پیوستن به اتاق...');
    try {
      const room = await rpc('join_daberna_room', { p_code: code, p_cards: cardsForPlayer() });
      enterRoom(room);
    } catch (error) {
      el('status').textContent = error.message;
    } finally { setBusy(false); }
  });

  el('hostStartBtn').addEventListener('click', async () => {
    if (!state.room) return;
    el('hostStartBtn').disabled = true;
    try {
      const room = await rpc('start_daberna_room', { p_code: state.room.code });
      renderRoom(room);
    } catch (error) {
      el('status').textContent = error.message;
      el('hostStartBtn').disabled = false;
    }
  });

  el('roomCodeCopyBtn').addEventListener('click', async () => {
    const code = el('roomCodeValue').textContent;
    try {
      await navigator.clipboard.writeText(code);
      el('status').textContent = 'کد اتاق کپی شد؛ برای دوستانت بفرست.';
    } catch (_) {
      el('status').textContent = 'کد اتاق را یادداشت کن: ' + code;
    }
  });

  el('restartBtn').addEventListener('click', async () => {
    const code = roomCode();
    // Stop local activity before leaving. Room ownership is never transferred.
    stopPolling();
    stopDrawLoop();
    if (code && token()) {
      try { await rpc('leave_daberna_room', { p_code: code }); }
      catch (error) { console.warn('Room leave failed:', error); }
    }
    state.room = null;
    state.lastCalled = 0;
    clearAutoMarks();
    sessionStorage.removeItem('daberna_room_code');
    el('roomCodeInput').value = '';
    el('status').textContent = 'برای شروع، اتاق بساز یا با کد وارد شو.';
  });

  window.dabernaResumeRoom = async () => {
    if (!roomCode() || !token()) return;
    showGame();
    el('status').textContent = 'در حال بازیابی اتاق قبلی...';
    await refreshRoom();
    if (state.room) startPolling();
  };

  if (roomCode() && token()) window.dabernaResumeRoom();
})();
